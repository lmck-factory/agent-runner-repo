#!/usr/bin/env bash
# Run one factory stage with OpenCode: timeout-guarded, stall-guarded, and
# resumable across attempts and across workflow runs.
#
# Env:
#   STAGE            stage id (requirements|design|backend|web)
#   AGENT_DIR        cloned agent workspace dir (contains .opencode/)
#   TARGET           target repo (owner/repo) — used to build the prompt
#   CONCEPT_FOLDER   concept folder (default docs/concept; requirements stage)
#   REQ_FOLDER       requirements folder (default docs/requirements)
#   DESIGN_FOLDER    design folder (default docs/solution-design)
#   MODEL            model reference for `opencode run -m` (e.g. openrouter/...)
#   MODEL_KEY        API key for the model's provider
#   MODEL_ENVVAR     provider key env var name (default OPENROUTER_API_KEY)
#   WEBSEARCH_KEY    API key for the web search provider — required: without a
#                    pre-selected provider AND its key, the agent's websearch
#                    tool raises an interactive provider-chooser form, which
#                    non-interactive `opencode run` cancels fatally (exit 1)
#   WEBSEARCH_PROVIDER  web search provider id (default exa) — exported under
#                    the env var that provider expects. Must match the
#                    `websearch.provider` value in the workspace's
#                    .opencode/opencode.json (config wins over this variable)
#   TIMEOUT_MIN      total internal budget in minutes (default 330; shared by
#                    all attempts — the job's own timeout-minutes must be
#                    larger so the timeout error prints)
#   STALL_MIN        abort with exit 137 when an attempt produces no output for
#                    this many minutes (default 40) — a hung subagent or
#                    provider stream would otherwise burn the whole budget
#                    silently
#   RESUME_ROOT      checkpoint dir shared with resume-state.sh (default
#                    .factory/resume/<stage>-<target-slug>). The OpenCode data
#                    directory lives under it ($RESUME_ROOT/xdg/opencode), so a
#                    checkpoint restored by resume-state.sh restore puts the
#                    previous run's session history exactly where this script
#                    looks for it: when present, the run continues that session
#                    with `opencode run --continue` instead of starting cold.
#   CREDIT_RETRY_MAX in-job retries after model-credit exhaustion (default 2)
#   CREDIT_BACKOFF_MIN  first backoff in minutes, doubled per retry (default 10)
#
# Exit codes: 0 delivered-or-finished, 124 internal timeout, 137 stall,
#   75 (EX_TEMPFAIL) model credit exhausted after all retries — resume state is
#   checkpointed by the workflow either way, so a re-run continues this run's
#   work instead of starting over.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

require_env STAGE AGENT_DIR TARGET MODEL MODEL_KEY WEBSEARCH_KEY
CONCEPT_FOLDER="${CONCEPT_FOLDER:-docs/concept}"
REQ_FOLDER="${REQ_FOLDER:-docs/requirements}"
DESIGN_FOLDER="${DESIGN_FOLDER:-docs/solution-design}"
MODEL_ENVVAR="${MODEL_ENVVAR:-OPENROUTER_API_KEY}"
TIMEOUT_MIN="${TIMEOUT_MIN:-330}"
STALL_MIN="${STALL_MIN:-40}"
CREDIT_RETRY_MAX="${CREDIT_RETRY_MAX:-2}"
CREDIT_BACKOFF_MIN="${CREDIT_BACKOFF_MIN:-10}"
case "$STALL_MIN" in
  ''|*[!0-9]*)
    echo "::error::STALL_MIN must be a whole number of minutes (got '$STALL_MIN')" >&2
    exit 2 ;;
esac

# Checkpoint layout — must match resume-state.sh exactly: the session this run
# uses is the session the previous run checkpointed.
RESUME_ROOT="${RESUME_ROOT:-.factory/resume/${STAGE}-$(target_slug "$TARGET")}"
mkdir -p "$RESUME_ROOT"
RESUME_ROOT="$(cd "$RESUME_ROOT" && pwd)"
export XDG_DATA_HOME="$RESUME_ROOT/xdg"
OPENCODE_DATA="$XDG_DATA_HOME/opencode"

# Build the stage prompt with explicit named flags — the workspace commands
# parse these, so folders can never land in the wrong positional slot (the
# requirements command's $2 is the *concept* folder, not the requirements one).
prompt_for_stage() {
  local cmd repo
  cmd="$(command_for_stage "$1")"
  repo="https://github.com/${TARGET}"
  case "$1" in
    requirements) echo "${cmd} --repo ${repo} --concept ${CONCEPT_FOLDER} --requirements ${REQ_FOLDER} --design ${DESIGN_FOLDER}" ;;
    *)            echo "${cmd} --repo ${repo} --requirements ${REQ_FOLDER} --design ${DESIGN_FOLDER}" ;;
  esac
}

# Export the provider key under the env var the selected provider expects.
export "${MODEL_ENVVAR}=${MODEL_KEY}"

# Same for the web search provider. The env var name must match the provider:
# opencode reads `websearch.provider` from the workspace config and looks the
# key up under that provider's own env var.
WEBSEARCH_PROVIDER="${WEBSEARCH_PROVIDER:-exa}"
case "$WEBSEARCH_PROVIDER" in
  exa)      WEBSEARCH_ENVVAR="EXA_API_KEY" ;;
  tavily)   WEBSEARCH_ENVVAR="TAVILY_API_KEY" ;;
  firecrawl) WEBSEARCH_ENVVAR="FIRECRAWL_API_KEY" ;;
  parallel) WEBSEARCH_ENVVAR="PARALLEL_API_KEY" ;;
  tinyfish) WEBSEARCH_ENVVAR="TINYFISH_API_KEY" ;;
  *) die "unknown WEBSEARCH_PROVIDER '$WEBSEARCH_PROVIDER' — expected exa|tavily|firecrawl|parallel|tinyfish" ;;
esac
export "${WEBSEARCH_ENVVAR}=${WEBSEARCH_KEY}"

cd "$AGENT_DIR"
PROMPT="$(prompt_for_stage "$STAGE")"

# Resume: a restored checkpoint means the previous run's session history is in
# the (isolated) OpenCode data directory. Continue that session so the agent
# picks up with the analysis it already paid for; a fresh run starts cold.
RESUME_SESSION=0
[ -f "$OPENCODE_DATA/opencode.db" ] && RESUME_SESSION=1
RUN_PROMPT="$PROMPT"
CONTINUE_ARGS=()
if [ "$RESUME_SESSION" = 1 ]; then
  CONTINUE_ARGS+=(--continue)
  RUN_PROMPT="${PROMPT} — NOTE: this is a resumed run — a previous attempt was interrupted before delivery, and its session history and clone state are present. Continue the in-flight run from where it left off (Phase 1 will find the dirty clone and/or this stage's WIP branch); do not start over."
fi

log "running stage=$STAGE agent_dir=$AGENT_DIR model=$MODEL websearch=$WEBSEARCH_PROVIDER"
log "prompt=$PROMPT"
log "resume: session_history=$RESUME_SESSION resume_root=$RESUME_ROOT"

STAGE_LOG="$(mktemp "${TMPDIR:-/tmp}/factory-${STAGE}.XXXXXX")"

# Per-attempt state — each attempt gets its own log slice so the stall watchdog
# and the credit detector look at this attempt's output only.
ATTEMPT_LOG=""
STALL_FLAG=""

# Model-credit exhaustion: the provider (or OpenCode itself) cut the run off
# for lack of balance or quota — including OpenCode's own `provider.free-limit`
# («Free usage limit reached. Connect a provider or subscribe to OpenCode Go»),
# which is a quota event like any other. Those are recoverable (top-up, daily
# reset, provider switch) — they get a distinct diagnosis and an in-job retry
# instead of a plain failure. Rate limits are deliberately NOT matched: they
# self-heal in seconds and are not a credit problem.
credit_exhausted() {
  grep -Eiq \
    'insufficient[_ ](credits?|quota|balance)|credit(s)?[[:space:]]+(balance|exhausted|too low|run[[:space:]]+out)|out of[[:space:]]+credits|no[[:space:]]+credits|exceeded your current quota|payment required|insufficient_quota|status[^0-9]*402|error[^0-9]*402|http[^0-9]*402|402[[:space:]]+Payment|free[-_ ](usage )?limit reached|provider\.free-limit|subscribe to opencode go' \
    "$1"
}

# One attempt: timeout-guarded opencode run + stall watchdog over this
# attempt's log. Returns opencode's exit code; 137/124 are decided by the
# caller from STALL_FLAG / the returned code, exactly as before.
run_attempt() {
  local attempt="$1" timeout_min="$2" rc=0 stage_pid watchdog_pid last_write
  ATTEMPT_LOG="${STAGE_LOG}.a${attempt}"
  STALL_FLAG="${ATTEMPT_LOG}.stall"
  : > "$ATTEMPT_LOG"
  set +e
  timeout --foreground "${timeout_min}m" \
    opencode run --agent "$(agent_name_for_stage "$STAGE")" -m "$MODEL" --format json \
    ${CONTINUE_ARGS[@]+"${CONTINUE_ARGS[@]}"} "$RUN_PROMPT" \
    > >(tee "$ATTEMPT_LOG") 2>&1 &
  stage_pid=$!

  # Stall watchdog: kill the attempt when its output has been silent for
  # STALL_MIN minutes. TERM first — timeout forwards it to opencode — then
  # escalate after a grace period.
  (
    while kill -0 "$stage_pid" 2>/dev/null; do
      last_write=$(stat -c %Y "$ATTEMPT_LOG" 2>/dev/null || echo 0)
      if [ $(( $(date +%s) - last_write )) -ge $(( STALL_MIN * 60 )) ]; then
        : > "$STALL_FLAG"
        kill -TERM "$stage_pid" 2>/dev/null || true
        sleep 30
        pkill -KILL -P "$stage_pid" 2>/dev/null || true
        kill -KILL "$stage_pid" 2>/dev/null || true
        exit 0
      fi
      sleep 30
    done
  ) &
  watchdog_pid=$!

  wait "$stage_pid"
  rc=$?
  if [ -f "$STALL_FLAG" ]; then
    # A stall kill is in progress or done — let the watchdog finish its
    # escalation instead of reaping it mid-flight.
    wait "$watchdog_pid" 2>/dev/null || true
  else
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
  fi
  set -e
  return "$rc"
}

attempt=1
attempts_run=0
rc=0
while :; do
  remaining_min=$(( (TIMEOUT_MIN * 60 - SECONDS) / 60 ))
  if [ "$remaining_min" -lt 20 ]; then
    if [ "$attempts_run" = 0 ]; then
      echo "::error::stage $STAGE budget ${TIMEOUT_MIN}m leaves no room for an attempt" >&2
      exit 124
    fi
    log "stage=$STAGE no budget left for another attempt (${remaining_min}m remaining) — stopping"
    break
  fi
  log "stage=$STAGE attempt=$attempt budget=${remaining_min}m continue=${#CONTINUE_ARGS[@]}"
  rc=0
  attempts_run=1
  run_attempt "$attempt" "$remaining_min" || rc=$?

  # The stall flag file is authoritative: a stall kill outranks every other
  # diagnosis, even when it raced a normal exit or landed as a 124.
  if [ -f "$STALL_FLAG" ]; then
    echo "::error::stage $STAGE stalled — no output for ${STALL_MIN}m; last output:" >&2
    tail -n 50 "$ATTEMPT_LOG" >&2 || true
    exit 137
  fi
  if [ "$rc" = "124" ]; then
    echo "::error::stage $STAGE timed out after ${TIMEOUT_MIN}m total" >&2
    exit 124
  fi
  [ "$rc" = "0" ] && break

  # Credit exhaustion: back off and continue this same job (the clone and the
  # session survive inside the job for free). When the budget or the retry cap
  # is reached, exit 75 — the workflow checkpoints the state, and a re-run of
  # this stage resumes instead of starting over.
  if credit_exhausted "$ATTEMPT_LOG" && [ $(( attempt - 1 )) -lt "$CREDIT_RETRY_MAX" ]; then
    backoff_min=$(( CREDIT_BACKOFF_MIN * (1 << (attempt - 1)) ))
    if [ $(( (TIMEOUT_MIN * 60 - SECONDS) / 60 )) -le $(( backoff_min + 20 )) ]; then
      log "stage=$STAGE credit exhausted and no budget for a ${backoff_min}m backoff — handing over to the next run"
      break
    fi
    echo "::warning::stage $STAGE hit model-credit exhaustion (attempt $attempt, exit $rc) — retrying in ${backoff_min}m with the same session and clone"
    sleep $(( backoff_min * 60 ))
    attempt=$(( attempt + 1 ))
    CONTINUE_ARGS=(--continue)
    RUN_PROMPT="${PROMPT} — NOTE: a previous attempt of this run was interrupted by model-credit exhaustion, and its session history and clone state are present. Continue the in-flight run from where it left off; do not start over."
    continue
  fi
  break
done

log "stage=$STAGE exit=$rc attempts=$attempt"

if credit_exhausted "$ATTEMPT_LOG"; then
  echo "::error::stage $STAGE ran out of model credit (or hit the free-usage limit) after $attempt attempt(s) — resume state is checkpointed; re-run this stage to continue where it left off" >&2
  exit 75
fi
exit "$rc"

#!/usr/bin/env bash
# resume-state.sh — save / restore / purge the resumable state of one factory
# stage run, so a run cut short (credit exhaustion, timeout, stall, cancellation)
# can be continued by the next run instead of starting from zero.
#
# Two things would otherwise die with the runner:
#   * the target clone at $AGENT_DIR/.work — including uncommitted and untracked
#     work (the agents' Phase 1 rules continue a dirty clone);
#   * the OpenCode data directory ($XDG_DATA_HOME/opencode) — the session
#     history, so the next run can `opencode run --continue` and skip the
#     re-analysis it already paid for.
#
# Both are packed as tarballs under $RESUME_ROOT (absolute by the time any
# subcommand runs):
#   $RESUME_ROOT/work.tgz           .work/ — clone with dirty/untracked work
#   $RESUME_ROOT/opencode-data.tgz  opencode/ data dir (db + wal/shm + snapshots)
#   $RESUME_ROOT/meta.json          stage/target/run/state bookkeeping
# actions/cache stores and restores $RESUME_ROOT (key factory-resume-<stage>-
# <slug>-<run_id>-<attempt>, restore-keys prefix factory-resume-<stage>-<slug>-);
# the resume-<stage>-<target> workflow artifact is the eviction-proof fallback,
# downloaded here when the cache left nothing behind.
#
# Subcommands:
#   save      pack the state — called when a run ended without delivering
#   restore   unpack a checkpoint (cache first, artifact fallback); never fails
#             the job when nothing is found
#   purge     delete every cache + artifact checkpoint of this stage+target
#   finish    end-of-run bookkeeping in one step: purge when the target's
#             default branch advanced past the before-snapshot (the stage
#             delivered), otherwise save. Writes `saved` (cache/upload steps
#             gate on it) and `delivered` (the WIP-push step skips a run that
#             really delivered) to $GITHUB_OUTPUT.
#
# Env:
#   STAGE               stage id (requirements|design|backend|web)
#   TARGET              target repo (owner/repo)
#   AGENT_DIR           agent workspace dir (holds .work/)
#   RESUME_ROOT         checkpoint dir (default .factory/resume/<stage>-<slug>)
#   BEFORE_SHA          target default-branch sha taken before the run (finish)
#   GH_TOKEN            token for the target-repo and Actions artifact APIs
#                       (restore's artifact fallback, purge, finish's delivery
#                       check) — optional; without it those paths are skipped
#   GITHUB_REPOSITORY   runner repo (owner/repo) — artifact lookup/purge
#   GITHUB_OUTPUT       step output file — `saved=` / `restored=` /
#                       `delivered=` are written when set (always set in
#                       GitHub Actions)
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

# ---------------------------------------------------------------------------
# Layout: one derived, absolute root + the OpenCode data parent under it.
# run-stage.sh derives the same values the same way, so the session the stage
# runs in and the session this script packs are the same directory.
# ---------------------------------------------------------------------------
if [ -z "${RESUME_ROOT:-}" ]; then
  require_env STAGE TARGET
  RESUME_ROOT=".factory/resume/${STAGE}-$(target_slug "$TARGET")"
fi
mkdir -p "$RESUME_ROOT"
RESUME_ROOT="$(cd "$RESUME_ROOT" && pwd)"
export XDG_DATA_HOME="$RESUME_ROOT/xdg"
OPENCODE_DATA="$XDG_DATA_HOME/opencode"

# Regenerated build/test outputs inside the clone — never worth checkpointing.
# (PRUNE_NAMES itself lives in lib.sh, shared with push-wip.sh.)

out() { # append a key=value line to $GITHUB_OUTPUT when running in Actions
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >> "$GITHUB_OUTPUT"; fi
}

checkpoint_files_present() {
  [ -f "$RESUME_ROOT/work.tgz" ] || [ -f "$RESUME_ROOT/opencode-data.tgz" ]
}

checkpoint_state() { # meta.json state, or "" when absent/unreadable
  if [ -f "$RESUME_ROOT/meta.json" ]; then
    jq -r '.state // empty' "$RESUME_ROOT/meta.json" 2>/dev/null || true
  fi
}

write_meta() { # $1 = state (partial|delivered)
  jq -n \
    --arg stage "${STAGE:-}" --arg target "${TARGET:-}" \
    --arg run "${GITHUB_RUN_ID:-}" --arg attempt "${GITHUB_RUN_ATTEMPT:-}" \
    --arg state "$1" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{stage: $stage, target: $target, run: $run, attempt: $attempt,
      state: $state, saved_at: $ts}' > "$RESUME_ROOT/meta.json"
}

pack_work() { # $1 = AGENT_DIR; packs .work when present and non-empty
  local agent_dir="$1"
  [ -d "$agent_dir/.work" ] || return 1
  [ -n "$(ls -A "$agent_dir/.work" 2>/dev/null)" ] || return 1
  prune_work_dirs "$agent_dir/.work"
  tar -czf "$RESUME_ROOT/work.tgz" -C "$agent_dir" .work
}

pack_opencode_data() { # stops the service first so the sqlite db is consistent
  [ -f "$OPENCODE_DATA/opencode.db" ] || return 1
  if command -v opencode >/dev/null 2>&1; then
    # Best effort: the background service holds the db open; stopping it
    # checkpoints the WAL so db+wal+shm tar cleanly. No service is also fine.
    opencode service stop >/dev/null 2>&1 || true
  fi
  # Drop volatile data the next run regenerates; keep db(+wal/shm) + snapshots.
  rm -rf "$OPENCODE_DATA/log" "$OPENCODE_DATA/tool-output" \
    "$OPENCODE_DATA/shell" "$OPENCODE_DATA/repos" 2>/dev/null || true
  tar -czf "$RESUME_ROOT/opencode-data.tgz" -C "$XDG_DATA_HOME" opencode
}

save() { # pack what exists; sets `saved` — false means "leave older checkpoints alone"
  require_env STAGE TARGET AGENT_DIR
  local saved=false
  if pack_work "$AGENT_DIR"; then saved=true; fi
  if pack_opencode_data; then saved=true; fi
  if [ "$saved" = true ]; then
    write_meta partial
    log "checkpoint saved: $(du -h "$RESUME_ROOT"/*.tgz 2>/dev/null | awk '{printf "%s ", $1}')at $RESUME_ROOT"
  else
    # Nothing happened in this run (preflight/install failure before the agent
    # started): write nothing, so an older checkpoint with actual work stays
    # the newest one the restore will find.
    log "nothing to checkpoint (no clone, no session) — older checkpoints left untouched"
  fi
  out "saved=$saved"
}

# Download one artifact and unpack it into RESUME_ROOT. Succeeds only when it
# actually carried a checkpoint tarball — an artifact holding nothing but the
# delivered marker (meta.json + xdg/) is rejected, so a marker-only upload can
# never shadow older artifacts that still hold real work.
fetch_artifact() {
  local id="$1" name="$2" zipdir f
  log "artifact fallback: downloading $name (artifact $id)"
  if ! gh api "repos/${GITHUB_REPOSITORY}/actions/artifacts/${id}/zip" \
      > "$RESUME_ROOT/resume-artifact.zip" 2>/dev/null; then
    log "artifact fallback: download failed for artifact $id"
    rm -f "$RESUME_ROOT/resume-artifact.zip"
    return 1
  fi
  zipdir="$RESUME_ROOT/artifact"
  rm -rf "$zipdir"; mkdir -p "$zipdir"
  if command -v unzip >/dev/null 2>&1; then
    unzip -o -q "$RESUME_ROOT/resume-artifact.zip" -d "$zipdir" \
      || { rm -rf "$zipdir" "$RESUME_ROOT/resume-artifact.zip"; return 1; }
  elif command -v python3 >/dev/null 2>&1; then
    python3 -m zipfile -e "$RESUME_ROOT/resume-artifact.zip" "$zipdir" \
      || { rm -rf "$zipdir" "$RESUME_ROOT/resume-artifact.zip"; return 1; }
  else
    log "artifact fallback: no unzip/python3 to extract"
    rm -rf "$zipdir" "$RESUME_ROOT/resume-artifact.zip"
    return 1
  fi
  rm -f "$RESUME_ROOT/resume-artifact.zip"
  # Nothing worth resuming in it: leave RESUME_ROOT untouched (in particular
  # do not let its delivered marker overwrite anything) and try an older one.
  if [ ! -f "$zipdir/work.tgz" ] && [ ! -f "$zipdir/opencode-data.tgz" ]; then
    log "artifact fallback: artifact $id holds no checkpoint tarball — trying an older artifact"
    rm -rf "$zipdir"
    return 1
  fi
  # upload-artifact puts the directory's contents at the archive root; move
  # whatever it brought into RESUME_ROOT (it does not overwrite existing files,
  # so a cache hit that reached this point — it cannot — would win).
  for f in "$zipdir"/*; do
    [ -e "$f" ] || continue
    [ -e "$RESUME_ROOT/$(basename "$f")" ] || mv "$f" "$RESUME_ROOT/"
  done
  rm -rf "$zipdir"
  return 0
}

# Newest first: walk this stage+target's unexpired artifacts and stop at the
# first one fetch_artifact accepts. A plain [0] would take the newest upload,
# which is exactly the marker-only one a run that failed without delivering
# leaves behind.
artifact_fallback() {
  require_env STAGE TARGET
  [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] || {
    log "artifact fallback skipped: GH_TOKEN/GITHUB_REPOSITORY not set"; return 0; }
  local name ids id
  name="resume-${STAGE}-$(target_slug "$TARGET")"
  ids=$(gh api "repos/${GITHUB_REPOSITORY}/actions/artifacts?name=${name}&per_page=20" \
    --jq '[.artifacts[] | select(.expired == false) | .id] | .[]' 2>/dev/null) || ids=""
  if [ -z "$ids" ]; then
    log "artifact fallback: no unexpired artifact named $name"; return 0
  fi
  while read -r id; do
    [ -n "$id" ] || continue
    if fetch_artifact "$id" "$name"; then return 0; fi
  done <<< "$ids"
  log "artifact fallback: none of ${name}'s artifacts holds a checkpoint — starting clean"
}

restore() { # unpack a checkpoint; always exits 0 — a fresh start is valid
  require_env STAGE TARGET AGENT_DIR
  local restored=false
  # A delivered marker (written after a successful run) means the previous
  # work shipped: never resurrect older partial checkpoints behind it.
  if [ "$(checkpoint_state)" = delivered ]; then
    log "checkpoint state=delivered — previous run delivered; starting clean"
    out "restored=false"; return 0
  fi
  if ! checkpoint_files_present; then artifact_fallback; fi
  if checkpoint_files_present; then
    if [ -f "$RESUME_ROOT/work.tgz" ]; then
      if tar -xzf "$RESUME_ROOT/work.tgz" -C "$AGENT_DIR" 2>/dev/null; then
        restored=true
        log "restored target clone from checkpoint: $(ls -1 "$AGENT_DIR/.work" 2>/dev/null | tr '\n' ' ')"
      else
        log "warning: work.tgz is unreadable — continuing without the restored clone"
        rm -f "$RESUME_ROOT/work.tgz"
      fi
    fi
    if [ -f "$RESUME_ROOT/opencode-data.tgz" ]; then
      mkdir -p "$XDG_DATA_HOME"
      if tar -xzf "$RESUME_ROOT/opencode-data.tgz" -C "$XDG_DATA_HOME" 2>/dev/null; then
        restored=true
        log "restored OpenCode session history from checkpoint"
      else
        log "warning: opencode-data.tgz is unreadable — continuing without session history"
        rm -f "$RESUME_ROOT/opencode-data.tgz"
      fi
    fi
  else
    log "no checkpoint found for this stage+target — starting clean"
  fi
  out "restored=$restored"
}

purge() { # best effort: remove every checkpoint of this stage+target remotely
  require_env STAGE TARGET
  [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] || {
    log "purge skipped: GH_TOKEN/GITHUB_REPOSITORY not set"; return 0; }
  local slug id
  slug="$(target_slug "$TARGET")"
  local cache_prefix="factory-resume-${STAGE}-${slug}-" artifact_name="resume-${STAGE}-${slug}"
  # Caches: ?key= matches by prefix, newest first.
  while read -r id; do
    [ -n "$id" ] || continue
    gh api -X DELETE "repos/${GITHUB_REPOSITORY}/actions/caches/${id}" >/dev/null 2>&1 \
      || log "warning: could not delete cache $id"
  done < <(gh api "repos/${GITHUB_REPOSITORY}/actions/caches?key=${cache_prefix}&per_page=100" \
    --jq '.caches[].id' 2>/dev/null || true)
  # Artifacts with this stage+target's resume name.
  while read -r id; do
    [ -n "$id" ] || continue
    gh api -X DELETE "repos/${GITHUB_REPOSITORY}/actions/artifacts/${id}" >/dev/null 2>&1 \
      || log "warning: could not delete artifact $id"
  done < <(gh api "repos/${GITHUB_REPOSITORY}/actions/artifacts?name=${artifact_name}&per_page=100" \
    --jq '.artifacts[].id' 2>/dev/null || true)
  log "purged remote checkpoints (cache prefix $cache_prefix, artifact $artifact_name)"
}

finish() { # end-of-run bookkeeping — the one step stage.yml calls with if: always()
  require_env STAGE TARGET
  # Early failures (checkout, validation) leave nothing to checkpoint — say so
  # quietly instead of erroring over an unset AGENT_DIR.
  if [ -z "${AGENT_DIR:-}" ] || [ ! -d "${AGENT_DIR:-}" ]; then
    log "finish: no agent workspace yet — nothing checkpointed"
    out "saved=false"; out "delivered=false"; return 0
  fi
  if ! [[ "$TARGET" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    log "finish: invalid target '$TARGET' — nothing checkpointed"
    out "saved=false"; out "delivered=false"; return 0
  fi
  # Delivered ⇔ the default branch moved PAST the before-snapshot. Anything
  # else — head unchanged, head unreadable, no token, API error — is "not
  # delivered" and takes the save path below. The direction matters: wrongly
  # saving a delivered run is harmless (the next run resets a clean clone),
  # while wrongly discarding a failed run's work is exactly how uncommitted
  # code used to be lost.
  local delivered=false br sha
  if [ -n "${BEFORE_SHA:-}" ] && [ -n "${GH_TOKEN:-}" ]; then
    br=$(gh api "repos/${TARGET}" --jq .default_branch 2>/dev/null) || br=""
    if [ -n "$br" ]; then
      sha=$(gh api "repos/${TARGET}/commits/${br}" --jq .sha 2>/dev/null) || sha=""
      if [ -n "$sha" ] && [ "$sha" != "$BEFORE_SHA" ]; then delivered=true; fi
    fi
  fi
  if [ "$delivered" = true ]; then
    # The stage pushed: the work is on the default branch. Remove the partial
    # checkpoints so the next run starts clean, then leave a tiny delivered
    # marker as the newest checkpoint — a belt against a partial purge, and
    # restore treats it as "nothing to resume".
    purge || true
    rm -f "$RESUME_ROOT/work.tgz" "$RESUME_ROOT/opencode-data.tgz"
    # The live OpenCode data dir sits under RESUME_ROOT too; without this it
    # rode along in every delivered-run cache/artifact for no reason.
    if command -v opencode >/dev/null 2>&1; then
      opencode service stop >/dev/null 2>&1 || true
    fi
    rm -rf "$RESUME_ROOT/xdg"
    write_meta delivered || true
    log "stage delivered — checkpoints purged, delivered marker written"
    out "saved=true"
    out "delivered=true"
  else
    out "delivered=false"
    save
  fi
}

case "${1:-}" in
  save)    save ;;
  restore) restore ;;
  purge)   purge ;;
  finish)  finish ;;
  *) die "usage: resume-state.sh save|restore|purge|finish" ;;
esac

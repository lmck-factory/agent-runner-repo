#!/usr/bin/env bash
# push-wip.sh — save a FAILED stage run's uncommitted work to the target repo
# itself, as the stage's WIP checkpoint branch.
#
# Why this exists: the runner checkpoint (resume-state.sh) lives on the runner
# — caches are evicted after 7 idle days, artifacts after 90, and neither
# survives the repository. A branch on the target does, and it is the branch
# the agents already know: Phase 1 of the next run continues
# `factory/<stage>-wip` when it finds it on the remote, exactly as it continues
# the agent's own checkpoints.
#
# Env:
#   STAGE              stage id (requirements|design|backend|web)
#   TARGET             target repo (owner/repo)
#   AGENT_DIR          agent workspace dir (holds .work/<repo>)
#   GITHUB_RUN_ID      run id, used in the commit message and the fallback
#                      branch name
#   FACTORY_PUSH_TOKEN optional; only used to recognise an SSH origin and
#                      re-point it at HTTPS (configure_git_auth's token
#                      rewrite applies to https:// URLs only)
#
# Best effort by design: every failure path logs and exits 0 — a push problem
# must never re-red an already-failed run. Never force-pushes: when
# factory/<stage>-wip is not fast-forwardable the work goes to
# factory/<stage>-wip-run<run_id> instead.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

require_env STAGE TARGET AGENT_DIR

case "$STAGE" in
  requirements|design|backend|web) ;;
  *) log "push-wip: unknown stage '$STAGE' — nothing pushed"; exit 0 ;;
esac
if ! [[ "$TARGET" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  log "push-wip: invalid target '$TARGET' — nothing pushed"; exit 0
fi
if [ ! -d "$AGENT_DIR/.work" ]; then
  log "push-wip: no target clone at $AGENT_DIR/.work — nothing pushed"
  exit 0
fi

# The clone is .work/<repo-name> (AGENTS.md workspace conventions); tolerate
# .work itself being the repo root.
clone=""
if [ -d "$AGENT_DIR/.work/.git" ]; then
  clone="$AGENT_DIR/.work"
else
  for d in "$AGENT_DIR/.work"/*/; do
    [ -d "$d/.git" ] || continue
    clone="${d%/}"
    break
  done
fi
if [ -z "$clone" ]; then
  log "push-wip: no git clone under $AGENT_DIR/.work — nothing pushed"
  exit 0
fi

# Same pruning as the resume tarball (lib.sh keeps the one list for both), so
# the clone packed into the artifact and the clone pushed here stay identical.
prune_work_dirs "$clone"

# An SSH origin would need a key the runner does not have — re-point it at
# HTTPS so configure_git_auth's insteadOf injects the PAT. https:// origins
# are left alone (their URL is what the token rewrite matches).
if [ -n "${FACTORY_PUSH_TOKEN:-}" ]; then
  case "$(git -C "$clone" remote get-url origin 2>/dev/null || true)" in
    https://*) ;;
    "") log "push-wip: clone has no origin remote — nothing pushed"; exit 0 ;;
    *) git -C "$clone" remote set-url origin "https://github.com/${TARGET}.git" ;;
  esac
fi

# Everything the run left behind — modified, new, and staged files alike;
# .gitignore'd files (build outputs, local config) stay out by construction.
git -C "$clone" add -A
new_commit=false
if ! git -C "$clone" diff --cached --quiet; then
  git -C "$clone" -c user.name=factory-bot -c user.email=factory-bot@users.noreply.github.com \
    commit -q -m "wip: uncommitted ${STAGE} checkpoint from failed run ${GITHUB_RUN_ID:-local}"
  new_commit=true
  log "push-wip: committed the run's uncommitted work in ${clone#"$AGENT_DIR"/}"
fi

# Anything in HEAD that the target's default branch does not have — this also
# covers commits the agent made but never pushed (it commits before it pushes).
git -C "$clone" fetch origin --quiet 2>/dev/null || true
ahead=0
if [ "$new_commit" = true ]; then
  ahead=1
else
  ahead=$(git -C "$clone" rev-list --count origin/HEAD..HEAD 2>/dev/null) || ahead=0
fi
if [ "${ahead:-0}" -le 0 ] 2>/dev/null; then
  log "push-wip: clone is clean and fully pushed — no WIP branch needed"
  exit 0
fi

branch="factory/${STAGE}-wip"
if git -C "$clone" push origin "HEAD:refs/heads/${branch}"; then
  log "push-wip: pushed ${ahead} commit(s) to ${branch} on ${TARGET}"
else
  # Never force-push (the agents' contract forbids it): when the remote WIP
  # branch has diverged, keep this run's work beside it instead.
  alt="factory/${STAGE}-wip-run${GITHUB_RUN_ID:-local}"
  log "push-wip: ${branch} is not fast-forwardable — pushing to ${alt} instead"
  if git -C "$clone" push origin "HEAD:refs/heads/${alt}"; then
    log "push-wip: pushed ${ahead} commit(s) to ${alt} on ${TARGET}"
  else
    log "push-wip: push failed — this run's work survives only in its checkpoint artifact"
  fi
fi
exit 0

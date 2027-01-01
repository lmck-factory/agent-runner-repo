#!/usr/bin/env bash
# Shared helpers for the factory pipeline scripts.
set -euo pipefail

# Stale VS Code js-debug env: NODE_OPTIONS may point at a deleted bootloader.js,
# which crashes any node invocation (MODULE_NOT_FOUND) before the script body
# even runs. Harmless outside VS Code.
unset NODE_OPTIONS VSCODE_INSPECTOR_OPTIONS

log()  { echo "[factory] $*" >&2; }
die()  { echo "[factory][error] $*" >&2; exit 1; }

# owner/repo -> owner-repo: one safe token for cache keys, artifact names and
# checkpoint folder names (GitHub expressions cannot be used inside scripts).
target_slug() {
  printf '%s' "${1//\//-}"
}

require_env() {
  local name
  for name in "$@"; do
    [ -n "${!name:-}" ] || die "required environment variable $name is not set"
  done
}

# Stage -> agent workspace mapping (repo names live in the lmck-factory org).
agent_repo_for_stage() {
  case "$1" in
    requirements) echo "product-manager" ;;
    design)       echo "solution-architect" ;;
    backend)      echo "backend-developer" ;;
    web)          echo "web-developer" ;;
    *) die "unknown stage '$1'" ;;
  esac
}

agent_name_for_stage() {
  case "$1" in
    requirements) echo "product-manager" ;;
    design)       echo "solution-architect" ;;
    backend)      echo "backend-developer" ;;
    web)          echo "web-developer" ;;
    *) die "unknown stage '$1'" ;;
  esac
}

command_for_stage() {
  case "$1" in
    requirements) echo "/requirements" ;;
    design)       echo "/design" ;;
    backend)      echo "/implement-api" ;;
    web)          echo "/implement-web" ;;
    *) die "unknown stage '$1'" ;;
  esac
}

# Regenerated build/test outputs inside a target clone — never worth
# checkpointing into a resume tarball nor pushing to a WIP branch. One list,
# shared by resume-state.sh (pack_work) and push-wip.sh, so the clone packed
# into the artifact and the clone pushed to the target stay identical.
PRUNE_NAMES=(build .gradle target node_modules .next dist coverage playwright-report test-results .turbo)

# prune_work_dirs <root> — drop the directories above from a clone, best
# effort: they are always rebuildable and would otherwise dominate the
# checkpoint size (and the WIP commit).
prune_work_dirs() {
  local root="$1" expr=() name first=1
  [ -d "$root" ] || return 0
  for name in "${PRUNE_NAMES[@]}"; do
    if [ "$first" = 1 ]; then expr+=(-name "$name"); first=0; else expr+=(-o -name "$name"); fi
  done
  # -prune stops descent into each match; the deletion itself is best-effort.
  find "$root" -type d \( "${expr[@]}" \) -prune \
    -exec rm -rf {} + 2>/dev/null || true
}

# Make every git clone inside the runner (agent workspaces, target repos the
# agents clone themselves from within OpenCode) authenticate with the PAT.
configure_git_auth() {
  require_env FACTORY_PUSH_TOKEN
  git config --global user.name "factory-bot"
  git config --global user.email "factory-bot@users.noreply.github.com"
  git config --global --add safe.directory '*'
  git config --global url."https://x-access-token:${FACTORY_PUSH_TOKEN}@github.com/".insteadOf "https://github.com/"
}

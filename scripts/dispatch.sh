#!/usr/bin/env bash
set -euo pipefail

# Usage: dispatch.sh <host> <user> <task> [timeout_seconds] [--teardown]
# Runs a one-shot PicoClaw task and returns output.
# --teardown removes PicoClaw, its workspace and the stored API key afterwards,
# whether the task succeeds, fails or times out.

usage() {
  echo "Usage: $0 <host> <user> <task> [timeout_seconds] [--teardown]" >&2
  exit 1
}

[[ $# -ge 3 ]] || usage

REMOTE_HOST="$1"
REMOTE_USER="$2"
TASK="$3"
shift 3

TIMEOUT_SECONDS=120
TEARDOWN=0
for arg in "$@"; do
  if [[ "$arg" == "--teardown" ]]; then
    TEARDOWN=1
  elif [[ "$arg" =~ ^[1-9][0-9]*$ ]]; then
    TIMEOUT_SECONDS="$arg"
  else
    echo "Unknown argument: $arg" >&2
    usage
  fi
done

SSH_KEY="${SSH_KEY:-}"
SSH_OPTS=("-o" "BatchMode=yes" "-o" "ConnectTimeout=8")
if [[ -n "$SSH_KEY" ]]; then
  SSH_OPTS+=("-i" "$SSH_KEY")
fi

read -r -d '' REMOTE_SCRIPT <<'EOF' || true
set -euo pipefail

STATE_DIR="$HOME/.picoclaw"
BIN="$HOME/.local/bin/picoclaw"
export PATH="$HOME/.local/bin:$PATH"

if ! command -v picoclaw >/dev/null 2>&1; then
  echo "ERROR: picoclaw not installed" >&2
  exit 10
fi

teardown() {
  local rc=$?
  trap - EXIT
  rm -rf "$STATE_DIR" "$BIN" || true
  if [[ -e "$STATE_DIR" || -e "$BIN" ]]; then
    echo "ERROR: teardown incomplete. The API key may still be in $STATE_DIR" >&2
    exit 14
  fi
  echo "[teardown] Removed PicoClaw, its workspace and the stored API key." >&2
  exit "$rc"
}

if [[ "$TEARDOWN" == "1" ]]; then
  # Only remove what deploy.sh created. Checked before the task runs.
  if [[ ! -f "$STATE_DIR/.picoclaw-fleet" ]]; then
    echo "ERROR: this PicoClaw was not installed by deploy.sh, so --teardown will not delete it. Task not run." >&2
    exit 11
  fi
  trap teardown EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
fi

if command -v timeout >/dev/null 2>&1; then
  timeout -k 5 "$TIMEOUT_SECONDS" picoclaw agent -m "$TASK" </dev/null
elif command -v gtimeout >/dev/null 2>&1; then
  gtimeout -k 5 "$TIMEOUT_SECONDS" picoclaw agent -m "$TASK" </dev/null
else
  perl -e 'alarm shift; exec @ARGV' "$TIMEOUT_SECONDS" picoclaw agent -m "$TASK" </dev/null
fi
EOF

{
  printf 'TASK=%q TIMEOUT_SECONDS=%q TEARDOWN=%q\n' "$TASK" "$TIMEOUT_SECONDS" "$TEARDOWN"
  printf '%s\n' "$REMOTE_SCRIPT"
} | ssh "${SSH_OPTS[@]}" "${REMOTE_USER}@${REMOTE_HOST}" "bash -s"

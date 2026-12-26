#!/usr/bin/env bash
set -euo pipefail

# Usage: deploy.sh <host> <user> <arch> [ssh_key]
# Installs PicoClaw on a remote host and configures one model.
#
# Environment:
#   API_KEY_ENV        Name of the variable holding the key (default ANTHROPIC_API_KEY)
#   PROVIDER           PicoClaw provider name (default anthropic)
#   MODEL              Model id (default claude-sonnet-4-6)
#   API_BASE           Optional API base URL, for a gateway or proxy
#   PICOCLAW_VERSION   Release tag to install (default: latest)
#   ALLOW_HOST_ACCESS  Set to 1 to let the agent work outside its workspace

if [[ $# -lt 3 ]]; then
  echo "Usage: $0 <host> <user> <arch> [ssh_key]" >&2
  exit 1
fi

REMOTE_HOST="$1"
REMOTE_USER="$2"
ARCH_RAW="$3"
SSH_KEY="${4:-}"

PICOCLAW_REPO="sipeed/picoclaw"
API_KEY_ENV="${API_KEY_ENV:-ANTHROPIC_API_KEY}"
PROVIDER="${PROVIDER:-anthropic}"
MODEL="${MODEL:-claude-sonnet-4-6}"
API_BASE="${API_BASE:-}"
API_KEY="${!API_KEY_ENV:-}"

if [[ -z "$API_KEY" ]]; then
  echo "Error: $API_KEY_ENV is not set in local environment." >&2
  exit 1
fi

# These values are written into JSON and YAML on the host.
for value in "$PROVIDER" "$MODEL" "$API_BASE" "$API_KEY"; do
  if [[ "$value" == *[\"\\]* || "$value" == *$'\n'* ]]; then
    echo "Error: provider, model, API base and key cannot contain quotes, backslashes or newlines." >&2
    exit 1
  fi
done

case "$ARCH_RAW" in
  amd64|x86_64) ARCH="x86_64" ;;
  arm64|aarch64) ARCH="arm64" ;;
  riscv64) ARCH="riscv64" ;;
  *)
    echo "Unsupported architecture: $ARCH_RAW (expected amd64|arm64|riscv64)" >&2
    exit 1
    ;;
esac

if [[ "${ALLOW_HOST_ACCESS:-0}" == "1" ]]; then RESTRICT="false"; else RESTRICT="true"; fi

SSH_OPTS=("-o" "BatchMode=yes" "-o" "ConnectTimeout=8")
if [[ -n "$SSH_KEY" ]]; then
  SSH_OPTS+=("-i" "$SSH_KEY")
fi

TAG="${PICOCLAW_VERSION:-}"
if [[ -z "$TAG" ]]; then
  echo "[deploy] Resolving latest PicoClaw release ..."
  TAG="$(curl -fsSL "https://api.github.com/repos/${PICOCLAW_REPO}/releases/latest" | sed -nE 's/.*"tag_name": *"([^"]+)".*/\1/p' | head -n1)"
fi
if [[ -z "$TAG" ]]; then
  echo "Failed to resolve the PicoClaw release tag." >&2
  exit 1
fi

read -r -d '' REMOTE_SCRIPT <<'EOF' || true
set -euo pipefail
umask 077

STATE_DIR="$HOME/.picoclaw"
MARKER="$STATE_DIR/.picoclaw-fleet"
BIN="$HOME/.local/bin/picoclaw"

# Never overwrite a PicoClaw install this script did not create.
if [[ ! -f "$MARKER" ]] && { [[ -e "$STATE_DIR" ]] || [[ -e "$BIN" ]]; }; then
  echo "ERROR: this host already has its own PicoClaw install. Nothing was changed." >&2
  exit 11
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

ASSET="picoclaw_$(uname -s)_${ARCH}.tar.gz"
BASE="https://github.com/${PICOCLAW_REPO}/releases/download/${TAG}"
curl -fsSL "$BASE/$ASSET" -o "$WORK/$ASSET"
curl -fsSL "$BASE/picoclaw_${TAG#v}_checksums.txt" -o "$WORK/checksums.txt"

EXPECTED="$(awk -v f="$ASSET" '$2 == f || $2 == "*" f { print $1 }' "$WORK/checksums.txt")"
if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL="$(sha256sum "$WORK/$ASSET" | awk '{print $1}')"
else
  ACTUAL="$(shasum -a 256 "$WORK/$ASSET" | awk '{print $1}')"
fi
if [[ -z "$EXPECTED" || "$EXPECTED" != "$ACTUAL" ]]; then
  echo "ERROR: checksum mismatch for $ASSET" >&2
  exit 12
fi

tar -xzf "$WORK/$ASSET" -C "$WORK" picoclaw

# Written first, so a deploy that fails halfway can still be torn down.
mkdir -p "$STATE_DIR" "$HOME/.local/bin"
echo "$TAG" > "$MARKER"
mv -f "$WORK/picoclaw" "$BIN"
chmod 755 "$BIN"

if [[ ! -f "$STATE_DIR/config.json" ]]; then
  "$BIN" onboard </dev/null >"$WORK/onboard.log" 2>&1 || { cat "$WORK/onboard.log" >&2; exit 13; }
fi

API_BASE_LINE=""
if [[ -n "$API_BASE" ]]; then
  API_BASE_LINE=", \"api_base\": \"${API_BASE}\""
fi

cat > "$STATE_DIR/config.json" <<JSON
{
  "version": 3,
  "agents": {
    "defaults": {
      "workspace": "$STATE_DIR/workspace",
      "restrict_to_workspace": ${RESTRICT},
      "model_name": "fleet"
    }
  },
  "model_list": [
    { "model_name": "fleet", "provider": "${PROVIDER}", "model": "${MODEL}"${API_BASE_LINE} }
  ]
}
JSON

cat > "$STATE_DIR/.security.yml" <<YAML
model_list:
  fleet:
    api_keys:
      - "${API_KEY}"
YAML
chmod 600 "$STATE_DIR/config.json" "$STATE_DIR/.security.yml"
EOF

echo "[deploy] Deploying to ${REMOTE_USER}@${REMOTE_HOST} (${TAG}) ..."
# The key travels over stdin. Command-line arguments are visible to other users in ps.
{
  printf 'PICOCLAW_REPO=%q TAG=%q ARCH=%q RESTRICT=%q\n' "$PICOCLAW_REPO" "$TAG" "$ARCH" "$RESTRICT"
  printf 'PROVIDER=%q MODEL=%q API_BASE=%q API_KEY=%q\n' "$PROVIDER" "$MODEL" "$API_BASE" "$API_KEY"
  printf '%s\n' "$REMOTE_SCRIPT"
} | ssh "${SSH_OPTS[@]}" "${REMOTE_USER}@${REMOTE_HOST}" "bash -s"

echo "[deploy] Success: ${REMOTE_HOST} ready."

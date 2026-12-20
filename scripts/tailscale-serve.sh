#!/bin/zsh
# Publishes the Streamy service on your tailnet only (never Funnel). Won't overwrite an existing serve entry.
set -euo pipefail
TS=$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)
[[ -x "$TS" ]] || { echo "Tailscale isn't installed. Install it from tailscale.com and sign in, then rerun."; exit 1; }
ENV_FILE="$HOME/Library/Application Support/Streamy/.env"
PORT=${STUDIO_MCP_PORT:-$(sed -n 's/^STUDIO_MCP_PORT=//p' "$ENV_FILE" 2>/dev/null || true)}; PORT=${PORT:-3848}
STATUS=$("$TS" serve status 2>&1) || { echo "Couldn't read 'tailscale serve status' — not changing anything."; echo "$STATUS"; exit 1; }
HTTPS_PORT=8448
if echo "$STATUS" | grep -q ":$HTTPS_PORT"; then echo "Port $HTTPS_PORT is already served — not overwriting:"; echo "$STATUS"; exit 1; fi
"$TS" serve --bg --https=$HTTPS_PORT "http://127.0.0.1:$PORT"
HOST=$("$TS" status --json | python3 -I -c "import json,sys;print(json.load(sys.stdin)['Self']['DNSName'].rstrip('.'))")
echo "MCP URL:    https://$HOST:$HTTPS_PORT/mcp"
echo "Health URL: https://$HOST:$HTTPS_PORT/health"

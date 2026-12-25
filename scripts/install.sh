#!/bin/zsh
# Installs Streamy to ~/Applications, and its service and relay as LaunchAgents (start at login, restart on crash).
set -euo pipefail
cd "$(dirname "$0")/.."
SUPPORT="$HOME/Library/Application Support"
DATA="$SUPPORT/Streamy"
LABEL="io.github.asalesage.streamy.service"
RELAY="io.github.asalesage.streamy.relay"
AGENTS="$HOME/Library/LaunchAgents"
# Reinstalling restarts the service. Don't do that in the middle of a show.
if grep -q '"onAir":true' "$DATA/state.json" 2>/dev/null && [[ "${1:-}" != "--force" ]]; then
  echo "A stream is on air, or may be. Stop it first, or run again with --force."; exit 1
fi
./scripts/build-app.sh   # always: an old dist/ would quietly install old code

for L in "$LABEL" "$RELAY"; do launchctl bootout "gui/$(id -u)/$L" 2>/dev/null || true; done
mkdir -p "$DATA/bin" "$DATA/logs" "$DATA/profiles" "$HOME/Applications" "$AGENTS"
mkdir -p -m 700 "$DATA/secrets"
cp dist/streamy-service "$DATA/bin/streamy-service"
cp dist/streamy-relay "$DATA/bin/streamy-relay"
rm -rf "$HOME/Applications/Streamy.app"
cp -R "dist/Streamy.app" "$HOME/Applications/"

agent() {   # label, program, seconds between restarts
  cat > "$AGENTS/$1.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$1</string>
  <key>ProgramArguments</key><array><string>$DATA/bin/$2</string></array>
  <key>WorkingDirectory</key><string>$DATA</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>$3</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$DATA/logs/$2.log</string>
  <key>StandardErrorPath</key><string>$DATA/logs/$2.log</string>
</dict></plist>
PLIST
  launchctl bootstrap "gui/$(id -u)" "$AGENTS/$1.plist"
}
agent "$RELAY" streamy-relay 1   # In the path of the show, so it's back within a second.
agent "$LABEL" streamy-service 5
PORT=${STUDIO_MCP_PORT:-$(sed -n 's/^STUDIO_MCP_PORT=//p' "$DATA/.env" 2>/dev/null || true)}; PORT=${PORT:-3848}
for i in {1..50}; do curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && break; sleep 0.1; done
echo "Installed. Health:"; curl -s "http://127.0.0.1:$PORT/health"; echo

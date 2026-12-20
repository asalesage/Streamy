#!/bin/zsh
# Installs Streamy to ~/Applications and its service as a LaunchAgent (starts at login, restarts on crash).
set -euo pipefail
cd "$(dirname "$0")/.."
SUPPORT="$HOME/Library/Application Support"
DATA="$SUPPORT/Streamy"
LABEL="io.github.asalesage.streamy.service"
AGENTS="$HOME/Library/LaunchAgents"
# Reinstalling restarts the service. Don't do that in the middle of a show.
if grep -q '"onAir":true' "$DATA/state.json" 2>/dev/null && [[ "${1:-}" != "--force" ]]; then
  echo "A stream is on air, or may be. Stop it first, or run again with --force."; exit 1
fi
./scripts/build-app.sh   # always: an old dist/ would quietly install old code

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
mkdir -p "$DATA/bin" "$DATA/logs" "$DATA/profiles" "$HOME/Applications" "$AGENTS"
mkdir -p -m 700 "$DATA/secrets"
cp dist/streamy-service "$DATA/bin/streamy-service"
rm -rf "$HOME/Applications/Streamy.app"
cp -R "dist/Streamy.app" "$HOME/Applications/"

PLIST="$AGENTS/$LABEL.plist"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$DATA/bin/streamy-service</string></array>
  <key>WorkingDirectory</key><string>$DATA</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$DATA/logs/streamy-service.log</string>
  <key>StandardErrorPath</key><string>$DATA/logs/streamy-service.log</string>
</dict></plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$PLIST"
PORT=${STUDIO_MCP_PORT:-$(sed -n 's/^STUDIO_MCP_PORT=//p' "$DATA/.env" 2>/dev/null || true)}; PORT=${PORT:-3848}
for i in {1..50}; do curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && break; sleep 0.1; done
echo "Installed. Health:"; curl -s "http://127.0.0.1:$PORT/health"; echo

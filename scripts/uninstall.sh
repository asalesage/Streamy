#!/bin/zsh
# Removes Streamy's service, relay and app. Leaves client profiles, keys and .env in place.
set -euo pipefail
LABEL="io.github.asalesage.streamy.service"
RELAY="io.github.asalesage.streamy.relay"
for L in "$LABEL" "$RELAY"; do
  launchctl bootout "gui/$(id -u)/$L" 2>/dev/null || true
  rm -f "$HOME/Library/LaunchAgents/$L.plist"
done
rm -rf "$HOME/Applications/Streamy.app"
echo "Removed the service, relay and app. Data kept in ~/Library/Application Support/Streamy."
echo "If you shared it with Tailscale, stop that too: tailscale serve --https=8448 off"

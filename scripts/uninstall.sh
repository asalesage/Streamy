#!/bin/zsh
# Removes Streamy's service and app. Leaves client profiles, keys and .env in place.
set -euo pipefail
LABEL="io.github.asalesage.streamy.service"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/Streamy.app"
echo "Removed the service and app. Data kept in ~/Library/Application Support/Streamy."
echo "If you shared it with Tailscale, stop that too: tailscale serve --https=8448 off"

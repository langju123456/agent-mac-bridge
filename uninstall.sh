#!/bin/bash
# Stop and remove the agent-mac-bridge launchd agent. Results already pushed stay in the queue repo;
# ~/.mac-bridge (queue clone, logs, settings) is kept.
BRIDGE_HOME="${BRIDGE_HOME:-$HOME/.mac-bridge}"
LABEL="${MAC_BRIDGE_LABEL:-io.github.agent-mac-bridge}"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -rf "$BRIDGE_HOME/lock"
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
echo "agent-mac-bridge removed. Local files remain in $BRIDGE_HOME (delete them yourself if you want)."

#!/bin/bash
# Install (or reinstall) the agent-mac-bridge worker as a per-user launchd agent on macOS.
#
#   git clone https://github.com/langju123456/agent-mac-bridge ~/.mac-bridge/app
#   bash ~/.mac-bridge/app/install.sh git@github.com:<you>/<your-private-queue>.git
#
# The queue URL is needed the first time only. The worker uses the git credentials this Mac already has.
# It copies this shell's PATH and proxy settings into the agent (launchd starts with an almost empty
# environment), so git, python3, claude and codex resolve the same way they do in your Terminal.
set -euo pipefail

BRIDGE_HOME="${BRIDGE_HOME:-$HOME/.mac-bridge}"
APP="$(cd "$(dirname "$0")" && pwd)"
LABEL="${MAC_BRIDGE_LABEL:-io.github.agent-mac-bridge}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
QUEUE="$BRIDGE_HOME/queue"

[ "$(uname)" = Darwin ] || { echo "install.sh sets up a macOS launchd agent; on Linux run bridge.sh from cron or systemd." >&2; exit 1; }
mkdir -p "$BRIDGE_HOME/work" "$HOME/Library/LaunchAgents" "$HOME/code"

if [ ! -d "$QUEUE/.git" ]; then
  [ $# -ge 1 ] || { echo "usage: bash install.sh <url of your PRIVATE queue repo>" >&2; exit 1; }
  git clone -q "$1" "$QUEUE"
fi
echo "queue: $(git -C "$QUEUE" remote get-url origin)"
[ -f "$BRIDGE_HOME/config" ] || cat >"$BRIDGE_HOME/config" <<'EOF'
# agent-mac-bridge settings, read by bridge.sh every round. Uncomment to change.
# MAC_BRIDGE_ROOTS="$HOME/code:$HOME/.mac-bridge/work"   # folders a job may run in
# MAC_BRIDGE_TYPES="shell claude codex"                  # job types this Mac accepts
# MAC_BRIDGE_PARALLEL=6                                  # jobs at the same time
EOF

# The agent is one long-running loop that launchd keeps alive. Each round runs a fresh copy of bridge.sh,
# so updating the app clone never rewrites the script while bash reads it.
# (A StartInterval timer was tried first: macOS 26 left it pending as a "speculative" spawn and never ran it.)
cat >"$BRIDGE_HOME/launcher.sh" <<EOF
#!/bin/bash
while true; do
  if [ -f "$APP/bridge.sh" ]; then
    copy="\$(mktemp -t agent-mac-bridge)"
    cp "$APP/bridge.sh" "\$copy" && BRIDGE_HOME="$BRIDGE_HOME" /bin/bash "\$copy"
    rm -f "\$copy"
  fi
  sleep 60
done
EOF
chmod +x "$BRIDGE_HOME/launcher.sh"

xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
env_entries=""
add_env() { env_entries="$env_entries    <key>$1</key><string>$(xml "$2")</string>
"; }
# Where claude, codex, node and Homebrew usually live, in case they come from a shell alias rather than PATH.
path="$PATH"
# ls exits non-zero when any candidate is missing; with pipefail + set -e that would silently abort the install.
app_codex="$( { ls /Applications/*.app/Contents/Resources/codex-cli/bin/codex /Applications/*.app/Contents/Resources/codex \
  "$HOME"/Applications/*.app/Contents/Resources/codex 2>/dev/null || true; } | head -1)"
for dir in "$HOME/.claude/local" "$HOME/.local/bin" "$HOME/.npm-global/bin" "$HOME/.bun/bin" \
           /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin ${app_codex:+"$(dirname "$app_codex")"}; do
  case ":$path:" in *":$dir:"*) ;; *) [ -d "$dir" ] && path="$path:$dir" ;; esac
done
add_env PATH "$path"
add_env HOME "$HOME"
add_env LANG "${LANG:-en_US.UTF-8}"
add_env NO_PROXY "localhost,127.0.0.1,::1${NO_PROXY:+,$NO_PROXY}"
for name in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; do
  value="${!name:-}"
  [ -n "$value" ] && add_env "$name" "$value"
done

cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$BRIDGE_HOME/launcher.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>EnvironmentVariables</key>
  <dict>
$env_entries  </dict>
  <key>StandardOutPath</key><string>$BRIDGE_HOME/launchd.log</string>
  <key>StandardErrorPath</key><string>$BRIDGE_HOME/launchd.log</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
loaded=false
for attempt in 1 2 3 4 5; do  # bootout finishes asynchronously; bootstrap fails until it has
  if launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then loaded=true; break; fi
  sleep 2
done
$loaded || launchctl load -w "$PLIST"
rm -f "$BRIDGE_HOME/PAUSE"
launchctl kickstart -k "gui/$(id -u)/$LABEL" 2>/dev/null || true  # start now rather than whenever launchd gets to it

running=false
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  if launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | grep -q "state = running"; then running=true; break; fi
  sleep 1
done
if $running; then
  echo "agent-mac-bridge installed and running: checks the queue every minute."
else
  echo "agent-mac-bridge installed, but launchd has not started it yet. What launchd says:"
  launchctl print "gui/$(id -u)/$LABEL" 2>&1 | grep -iE "state|runs|exit|spawn" | head
fi
seen() { PATH="$path" command -v "$1" || echo missing; }
echo "  tools seen: git=$(seen git)  python3=$(seen python3)  claude=$(seen claude)  codex=$(seen codex)"
echo "  settings: $BRIDGE_HOME/config    pause: touch $BRIDGE_HOME/PAUSE    log: $BRIDGE_HOME/bridge.log"
echo "  remove:   bash $APP/uninstall.sh"

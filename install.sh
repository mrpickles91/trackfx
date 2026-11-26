#!/bin/sh
# Installs trackfx and its LaunchAgent (starts at login, restarts if it stops).
#   ./install.sh            build, install, (re)start the daemon
#   ./install.sh uninstall  stop it and remove the LaunchAgent (settings and log stay)
set -e
cd "$(dirname "$0")"
DIR="$HOME/Library/Application Support/trackfx"
BIN="$DIR/trackfx"
LABEL=local.trackfx
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
if [ "$1" = "uninstall" ]; then rm -f "$PLIST"; echo "trackfx daemon removed."; exit 0; fi
./build-trackfx.sh
mkdir -p "$DIR" "$HOME/.local/bin" "$HOME/Library/LaunchAgents"
cp -f trackfx "$BIN.new" && mv -f "$BIN.new" "$BIN"
ln -sf "$BIN" "$HOME/.local/bin/trackfx"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$LABEL</string>
	<key>ProgramArguments</key><array><string>$BIN</string><string>daemon</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ProcessType</key><string>Interactive</string>
	<key>StandardErrorPath</key><string>$HOME/Library/Logs/trackfx.err.log</string>
</dict>
</plist>
PL
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed: $BIN (also ~/.local/bin/trackfx), LaunchAgent $LABEL started."

#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
APP_SUPPORT_DIR="$HOME/Library/Application Support/SidecarAutoConnect"
BIN_PATH="$APP_SUPPORT_DIR/sidecar-autoconnect"
PLIST_LABEL="com.local.sidecar-autoconnect"
PLIST_PATH="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"
LOG_PATH="$HOME/Library/Logs/sidecar-autoconnect.log"
UID_NUM="$(id -u)"

USE_MIRROR=1
if [[ "${1:-}" == "--extend" ]]; then
    USE_MIRROR=0
fi

echo "==> Compiling sidecar-autoconnect..."
clang -O2 -fobjc-arc -Wall -Wextra \
    -framework Foundation -framework AppKit -framework IOKit -framework CoreGraphics \
    "$SCRIPT_DIR/sidecar_autoconnect.m" \
    -o "$SCRIPT_DIR/sidecar-autoconnect"

echo "==> Installing binary to: $BIN_PATH"
mkdir -p "$APP_SUPPORT_DIR"
mkdir -p "$HOME/Library/LaunchAgents"
mkdir -p "$HOME/Library/Logs"
cp -f "$SCRIPT_DIR/sidecar-autoconnect" "$BIN_PATH"
chmod 755 "$BIN_PATH"

MIRROR_XML=""
if [[ "$USE_MIRROR" -eq 1 ]]; then
    MIRROR_XML="        <string>--mirror</string>"
fi

echo "==> Writing LaunchAgent plist: $PLIST_PATH"
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_PATH}</string>
        <string>--daemon</string>
${MIRROR_XML}
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>${LOG_PATH}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
</dict>
</plist>
EOF

echo "==> Reloading LaunchAgent ($PLIST_LABEL)..."
if launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1; then
    launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" 2>/dev/null || true
    for _ in {1..20}; do
        launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1 || break
        sleep 0.1
    done
fi
launchctl bootstrap "gui/${UID_NUM}" "$PLIST_PATH"
launchctl kickstart -k "gui/${UID_NUM}/${PLIST_LABEL}"

echo "==> Installed and started successfully!"
echo "    Log file: $LOG_PATH"

#!/bin/zsh
set -euo pipefail

PLIST_LABEL="com.local.sidecar-autoconnect"
PLIST_PATH="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"
APP_SUPPORT_DIR="$HOME/Library/Application Support/SidecarAutoConnect"
UID_NUM="$(id -u)"

echo "==> Stopping LaunchAgent ($PLIST_LABEL)..."
launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" 2>/dev/null || true

rm -f "$PLIST_PATH"
rm -rf "$APP_SUPPORT_DIR"

echo "==> Uninstalled sidecar-autoconnect."

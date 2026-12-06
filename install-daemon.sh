#!/bin/bash
set -euo pipefail

CONFIG="${1:-Debug}"
if [[ "$CONFIG" != "Debug" && "$CONFIG" != "Release" ]]; then
    echo "Usage: $0 [Debug|Release]" >&2
    exit 1
fi

DERIVED_DATA="$(mktemp -d /tmp/aftertalk-build.XXXXXX)"
cleanup() {
    rm -rf "$DERIVED_DATA"
}
trap cleanup EXIT

echo "=== AfterTalk Daemon Installer ($CONFIG) ==="
echo

# Build into a deterministic DerivedData directory
echo "Building AfterTalk ($CONFIG)..."
xcodebuild \
    -project AfterTalk.xcodeproj \
    -scheme AfterTalk \
    -configuration "$CONFIG" \
    -derivedDataPath "$DERIVED_DATA" \
    build | tail -10

APP_PATH="$DERIVED_DATA/Build/Products/$CONFIG/AfterTalk.app"
HELPER_SRC="$APP_PATH/Contents/XPCServices/AfterTalkHelper.xpc/Contents/MacOS/AfterTalkHelper"
HELPER_DST="/Library/PrivilegedHelperTools/com.codebutler.aftertalk.helper"
PLIST_SRC="Apps/AfterTalkHelper/com.codebutler.aftertalk.helper.plist"
PLIST_DST="/Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist"

if [[ ! -d "$APP_PATH" ]]; then
    echo "ERROR: Built app not found at $APP_PATH" >&2
    exit 1
fi
if [[ ! -f "$HELPER_SRC" ]]; then
    echo "ERROR: Helper binary not found at $HELPER_SRC" >&2
    exit 1
fi

echo "Built app: $APP_PATH"

# Install app
echo
echo "Installing to /Applications..."
sudo rm -rf /Applications/AfterTalk.app
sudo cp -R "$APP_PATH" /Applications/
sudo chown -R root:wheel /Applications/AfterTalk.app
echo "Installed /Applications/AfterTalk.app"

# Remove legacy user LaunchAgent if present
echo
echo "Removing old launchd agent (if any)..."
launchctl bootout "gui/$(id -u)/com.codebutler.aftertalk.helper" 2>/dev/null || true
rm -f ~/Library/LaunchAgents/com.codebutler.aftertalk.helper.plist

# Unload existing system daemon if running
echo "Unloading existing launchd daemon (if any)..."
sudo launchctl bootout system/com.codebutler.aftertalk.helper 2>/dev/null || true

# Install root-owned privileged helper binary (prevents non-root tampering)
echo
echo "Installing privileged helper binary to $HELPER_DST..."
sudo mkdir -p /Library/PrivilegedHelperTools
sudo install -o root -g wheel -m 0755 "$HELPER_SRC" "$HELPER_DST"

# Install launchd plist with strict root:wheel 0644 permissions
echo "Installing launchd daemon plist..."
sudo install -o root -g wheel -m 0644 "$PLIST_SRC" "$PLIST_DST"
sudo launchctl bootstrap system "$PLIST_DST"
echo "Daemon installed and bootstrapped"

# Verify
echo
echo "Verifying daemon is running..."
if sudo launchctl print system/com.codebutler.aftertalk.helper >/dev/null 2>&1; then
    echo "SUCCESS: Daemon is registered"
else
    echo "WARNING: Daemon not found in launchctl" >&2
fi

# Reset FSKit
echo
echo "Resetting FSKit..."
sudo pkill -9 fskitd 2>/dev/null || true
pkill -9 fskit_agent 2>/dev/null || true
pluginkit -a /Applications/AfterTalk.app/Contents/Extensions/AfterTalkFS.appex || true

echo
echo "=== Installation Complete ==="
echo
echo "IMPORTANT: Toggle the FSKit extension off then on in:"
echo "  System Settings > General > Login Items & Extensions > File System Extensions"
echo
echo "Test with:"
echo "  mkdir -p /tmp/afptest"
echo "  mount -F -t aft \"aft://<user>@<host>:548/\" /tmp/afptest"

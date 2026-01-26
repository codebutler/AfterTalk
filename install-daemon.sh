#!/bin/bash
set -e

echo "=== AfterTalk Daemon Installer ==="
echo

# Build
echo "Building AfterTalk..."
xcodebuild -project AfterTalk.xcodeproj -scheme AfterTalk -configuration Debug build | tail -5

# Find build output
BUILD_DIR=$(find ~/Library/Developer/Xcode/DerivedData -name "AfterTalk-*" -type d 2>/dev/null | head -1)
if [[ -z "$BUILD_DIR" ]]; then
    echo "ERROR: Build directory not found"
    exit 1
fi
APP_PATH="$BUILD_DIR/Build/Products/Debug/AfterTalk.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "ERROR: Built app not found at $APP_PATH"
    exit 1
fi
echo "Built app: $APP_PATH"

# Install app
echo
echo "Installing to /Applications..."
rm -rf /Applications/AfterTalk.app
cp -R "$APP_PATH" /Applications/
echo "Installed /Applications/AfterTalk.app"

# Unload old agent if exists
echo
echo "Removing old launchd agent (if any)..."
launchctl unload ~/Library/LaunchAgents/com.codebutler.aftertalk.helper.plist 2>/dev/null || true
rm -f ~/Library/LaunchAgents/com.codebutler.aftertalk.helper.plist

# Unload old daemon if exists
echo "Removing old launchd daemon (if any)..."
sudo launchctl unload /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist 2>/dev/null || true

# Install daemon
echo
echo "Installing launchd daemon..."
sudo cp Apps/AfterTalkHelper/com.codebutler.aftertalk.helper.plist /Library/LaunchDaemons/
sudo launchctl load /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist
echo "Daemon installed"

# Verify
echo
echo "Verifying daemon is running..."
if sudo launchctl list | grep -q aftertalk; then
    echo "SUCCESS: Daemon is registered"
else
    echo "WARNING: Daemon not found in launchctl list"
fi

# Reset FSKit
echo
echo "Resetting FSKit..."
sudo pkill -9 fskitd 2>/dev/null || true
pkill -9 fskit_agent 2>/dev/null || true

echo
echo "=== Installation Complete ==="
echo
echo "IMPORTANT: You must toggle the FSKit extension off then on in:"
echo "  System Settings > General > Login Items & Extensions > File System Extensions"
echo
echo "Test with:"
echo "  mkdir -p /tmp/afptest"
echo "  mount -F -t aft \"aft://User:password@192.168.1.100:548/\" /tmp/afptest"

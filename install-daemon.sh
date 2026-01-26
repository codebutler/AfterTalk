#!/bin/bash
set -e

echo "=== ClassicShare Daemon Installer ==="
echo

# Build
echo "Building ClassicShare..."
xcodebuild -project ClassicShare.xcodeproj -scheme ClassicShare -configuration Debug build | tail -5

# Find build output
BUILD_DIR=$(find ~/Library/Developer/Xcode/DerivedData -name "ClassicShare-*" -type d 2>/dev/null | head -1)
if [[ -z "$BUILD_DIR" ]]; then
    echo "ERROR: Build directory not found"
    exit 1
fi
APP_PATH="$BUILD_DIR/Build/Products/Debug/ClassicShare.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "ERROR: Built app not found at $APP_PATH"
    exit 1
fi
echo "Built app: $APP_PATH"

# Install app
echo
echo "Installing to /Applications..."
rm -rf /Applications/ClassicShare.app
cp -R "$APP_PATH" /Applications/
echo "Installed /Applications/ClassicShare.app"

# Unload old agent if exists
echo
echo "Removing old launchd agent (if any)..."
launchctl unload ~/Library/LaunchAgents/com.retromount.app.helper.plist 2>/dev/null || true
rm -f ~/Library/LaunchAgents/com.retromount.app.helper.plist

# Unload old daemon if exists
echo "Removing old launchd daemon (if any)..."
sudo launchctl unload /Library/LaunchDaemons/com.retromount.app.helper.plist 2>/dev/null || true

# Install daemon
echo
echo "Installing launchd daemon..."
sudo cp ClassicShareHelper/com.retromount.app.helper.plist /Library/LaunchDaemons/
sudo launchctl load /Library/LaunchDaemons/com.retromount.app.helper.plist
echo "Daemon installed"

# Verify
echo
echo "Verifying daemon is running..."
if sudo launchctl list | grep -q retromount; then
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
echo "  mount -F -t csafp \"csafp://User:password@192.168.1.100:548/\" /tmp/afptest"

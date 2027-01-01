#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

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

# Generate Xcode project from project.yml (AfterTalk.xcodeproj is gitignored)
XCODEGEN_BIN="$(command -v xcodegen || true)"
if [[ -z "$XCODEGEN_BIN" ]]; then
    for candidate in /opt/homebrew/bin/xcodegen /usr/local/bin/xcodegen; do
        if [[ -x "$candidate" ]]; then
            XCODEGEN_BIN="$candidate"
            break
        fi
    done
fi
if [[ -n "$XCODEGEN_BIN" ]]; then
    echo "Generating AfterTalk.xcodeproj from project.yml..."
    "$XCODEGEN_BIN" generate
elif [[ ! -d "AfterTalk.xcodeproj" ]]; then
    echo "ERROR: AfterTalk.xcodeproj not found and 'xcodegen' is not installed." >&2
    echo "Install XcodeGen (e.g., 'brew install xcodegen') and re-run." >&2
    exit 1
else
    echo "WARNING: 'xcodegen' not found; using existing AfterTalk.xcodeproj (may be stale)." >&2
fi
echo

# Build into a deterministic DerivedData directory
echo "Building AfterTalk ($CONFIG)..."
XCODEBUILD_ARGS=(
    -project AfterTalk.xcodeproj
    -scheme AfterTalk
    -configuration "$CONFIG"
    -derivedDataPath "$DERIVED_DATA"
)
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
    XCODEBUILD_ARGS+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM" -allowProvisioningUpdates)
fi

BUILD_LOG="$DERIVED_DATA/xcodebuild.log"
if ! xcodebuild "${XCODEBUILD_ARGS[@]}" build >"$BUILD_LOG" 2>&1; then
    echo "ERROR: xcodebuild failed. Relevant errors:" >&2
    grep -E "error:|BUILD FAILED" "$BUILD_LOG" | tail -n 20 >&2 || tail -n 30 "$BUILD_LOG" >&2
    if [[ -z "${DEVELOPMENT_TEAM:-}" ]]; then
        echo "" >&2
        echo "Hint: Pass your Apple Developer Team ID, e.g.:" >&2
        echo "  DEVELOPMENT_TEAM=<TEAM_ID> $0 $CONFIG" >&2
    fi
    exit 1
fi
tail -5 "$BUILD_LOG"

APP_NAME="AfterTalk.app"
APP_PATH="$DERIVED_DATA/Build/Products/$CONFIG/$APP_NAME"
APP_DST="/Applications/$APP_NAME"
LEGACY_HOST_APP="/Applications/AfterTalkFSKitHost.app"
HELPER_SRC="$APP_PATH/Contents/MacOS/AfterTalkHelper"
HELPER_INSTALLED="$APP_DST/Contents/MacOS/AfterTalkHelper"
# Laid out like the app: the helper looks for its frameworks in ../Frameworks.
HELPER_DIR="/Library/PrivilegedHelperTools/AfterTalk"
HELPER_DST="$HELPER_DIR/MacOS/AfterTalkHelper"
# Where earlier versions of this script put the helper, without its frameworks.
LEGACY_HELPER="/Library/PrivilegedHelperTools/com.codebutler.aftertalk.helper"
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

# Remove legacy separate FSKit host app if present
if [[ -d "$LEGACY_HOST_APP" ]]; then
    echo "Removing legacy $LEGACY_HOST_APP..."
    pluginkit -r "$LEGACY_HOST_APP/Contents/Extensions/AfterTalkFS.appex" 2>/dev/null || true
    sudo rm -rf "$LEGACY_HOST_APP"
fi

# Install app
echo
echo "Installing to $APP_DST..."
sudo rm -rf "$APP_DST"
sudo cp -R "$APP_PATH" "$APP_DST"
sudo chown -R root:wheel "$APP_DST"
echo "Installed $APP_DST"

# Remove legacy user LaunchAgent if present
echo
echo "Removing old launchd agent (if any)..."
launchctl bootout "gui/$(id -u)/com.codebutler.aftertalk.helper" 2>/dev/null || true
rm -f ~/Library/LaunchAgents/com.codebutler.aftertalk.helper.plist

# Unload existing system daemon if running
echo "Unloading existing launchd daemon (if any)..."
sudo launchctl bootout system/com.codebutler.aftertalk.helper 2>/dev/null || true

# Run a root-owned copy. Members of the admin group can replace an app in /Applications, and
# launchd would then start their file as root.
codesign --verify --strict "$HELPER_INSTALLED"
# Only the helper's own folders: deploy/README.md puts the `aft` daemon beside them.
sudo rm -rf "$HELPER_DIR/MacOS" "$HELPER_DIR/Frameworks" "$LEGACY_HELPER"
sudo install -d -o root -g wheel -m 0755 "$HELPER_DIR" "$HELPER_DIR/MacOS" "$HELPER_DIR/Frameworks"
sudo install -o root -g wheel -m 0755 "$HELPER_INSTALLED" "$HELPER_DST"
codesign --verify --strict "$HELPER_DST"
# The frameworks it links, such as Sentry's, have to come along, or launchd cannot start it.
otool -L "$HELPER_INSTALLED" | sed -n 's|^[[:space:]]*@rpath/\([^/]*\.framework\)/.*|\1|p' | sort -u |
while IFS= read -r framework; do
    sudo cp -R "$APP_DST/Contents/Frameworks/$framework" "$HELPER_DIR/Frameworks/"
    codesign --verify --strict "$HELPER_DIR/Frameworks/$framework"
    echo "Installed $HELPER_DIR/Frameworks/$framework"
done
sudo chown -R root:wheel "$HELPER_DIR/MacOS" "$HELPER_DIR/Frameworks"
sudo chmod -R go-w "$HELPER_DIR/MacOS" "$HELPER_DIR/Frameworks"

# Install launchd daemon plist pointing to the root-owned helper copy
echo
echo "Installing launchd daemon plist..."
TMP_PLIST="$DERIVED_DATA/com.codebutler.aftertalk.helper.plist"
cat > "$TMP_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.codebutler.aftertalk.helper</string>
    <key>MachServices</key>
    <dict>
        <key>com.codebutler.aftertalk.helper</key>
        <true/>
    </dict>
    <key>ProgramArguments</key>
    <array>
        <string>$HELPER_DST</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
EOF
sudo install -o root -g wheel -m 0644 "$TMP_PLIST" "$PLIST_DST"
sudo launchctl bootstrap system "$PLIST_DST"
sudo launchctl kickstart -k system/com.codebutler.aftertalk.helper 2>/dev/null || true
echo "Daemon installed and bootstrapped"

# Verify
echo
echo "Verifying daemon is running..."
sleep 1
if sudo launchctl print system/com.codebutler.aftertalk.helper 2>/dev/null | grep -q "state = running"; then
    echo "SUCCESS: Daemon is running"
else
    echo "WARNING: Daemon is not in running state:" >&2
    sudo launchctl print system/com.codebutler.aftertalk.helper 2>&1 | grep -E "state =|last exit" >&2 || true
fi

# Reset FSKit
echo
echo "Resetting FSKit..."
sudo pkill -9 fskitd 2>/dev/null || true
pkill -9 fskit_agent 2>/dev/null || true
pluginkit -a "$APP_DST/Contents/Extensions/AfterTalkFS.appex" || true

echo
echo "=== Installation Complete ==="
echo
echo "IMPORTANT: Toggle the FSKit extension off then on in:"
echo "  System Settings > General > Login Items & Extensions > File System Extensions"
echo
echo "Test with:"
echo "  mkdir -p /tmp/afptest"
echo "  mount -F -t aft \"aft://<user>@<host>:548/\" /tmp/afptest"

# Finder integration (FSKit)

How to build, install, mount and debug the FSKit extension on a Mac.

The FSKit extension (`AfterTalkFS`) provides native Finder integration for AFP volumes. For isolated live testing inside a dedicated macOS UTM VM (without disturbing the host's `/Applications/AfterTalk.app` or `/Library/LaunchDaemons/`), see [`docs/testing/MACOS_VM_TESTING.md`](../testing/MACOS_VM_TESTING.md).

## Architecture

The FSKit extension (`AfterTalkFS.appex`) cannot make network connections directly due to sandbox restrictions. It communicates via XPC to `AfterTalkHelper`, which runs as a **launchd daemon** in the system namespace.

```
FSKit Extension (fskitd namespace) ──XPC──> AfterTalkHelper (system daemon) ──TCP──> AFP Server
```

**Why daemon, not agent?** FSKit extensions run under `fskitd` which is in the system/global bootstrap namespace. Launchd agents (user namespace) are invisible to fskitd. Only daemons in `/Library/LaunchDaemons/` are accessible.

## Prerequisites
1. **AfterTalkHelper daemon must be running** - installed via `scripts/install-daemon.sh`
2. **Extension must be enabled** in System Settings

## Build and Install

```bash
# Generate the Xcode project from project.yml (AfterTalk.xcodeproj is gitignored)
xcodegen generate

# Build
xcodebuild -project AfterTalk.xcodeproj -scheme AfterTalk -configuration Debug build

# Install
rm -rf /Applications/AfterTalk.app
cp -R ~/Library/Developer/Xcode/DerivedData/AfterTalk-*/Build/Products/Debug/AfterTalk.app /Applications/

# Reset extension registration
pkill -9 fskit_agent
pluginkit -a /Applications/AfterTalk.app/Contents/Extensions/AfterTalkFS.appex
```

## Enable Extension (REQUIRED after every build)

**CRITICAL**: After installing a new build, you MUST toggle the extension off then on in:
**System Settings > General > Login Items & Extensions > File System Extensions**

The extension UUID changes with each build. Mount will fail with "File system named aft not found" until this is done.

## Mount Command

```bash
mkdir -p /tmp/afpmount
# NOTE: If you get "Stale NFS file handle", use a different path (e.g., /tmp/afp2)

# Connect directly to AFP server (helper daemon handles the connection; credentials read from Keychain)
mount -F -t aft "aft://<username>@<server-ip>:548/" /tmp/afpmount
open /tmp/afpmount
umount /tmp/afpmount
```

## Troubleshooting

| Error | Fix |
|-------|-----|
| `File system named aft not found` | Toggle extension off/on in System Settings |
| `invalid file system` | **Use a different mount point path** (e.g., `/tmp/afp2` instead of `/tmp/afpmount`) - stale mount points cause this |
| `Resource busy` | `sudo pkill -9 fskitd` |
| `NIOConnectionError` | Launch AfterTalk.app |
| `Stale NFS file handle` | Use different mount point |
| `Couldn't communicate with helper` | Daemon not running or XPC issue - check daemon status |
| `extensionKit.errorDomain error 2` | Extension blocked by system policy or crashing - check crash logs |

```bash
# Nuclear reset
sudo pkill -9 fskitd
pkill -9 fskit_agent
# Then toggle extension in System Settings
```

## FSKit Extension Crash Logs

**CRITICAL**: When the extension fails silently, CHECK CRASH LOGS FIRST:

```bash
# List recent FSKit extension crashes
ls -lt ~/Library/Logs/DiagnosticReports/ | grep -i aftertalk | head -5

# View most recent crash (look for "faultingThread" and stack trace)
head -100 ~/Library/Logs/DiagnosticReports/AfterTalkFS-*.ips | tail -1
```

**Common crash causes:**
- `LoggingSystem.bootstrap` called twice → assertion failure
- XPC connection issues → check daemon is running as root

## Extension Registration Checks

```bash
# Check if extension is registered with pluginkit
pluginkit -m -v | grep -i aftertalk
pluginkit -m -p com.apple.fskit.fsmodule

# Check if extension is blocked by system policy
spctl --assess -vvv /Applications/AfterTalk.app/Contents/Extensions/AfterTalkFS.appex
# If "rejected" → clear quarantine:
sudo xattr -rd com.apple.quarantine /Applications/AfterTalk.app
```

## XPC Helper Daemon

The FSKit extension communicates with AfterTalkHelper via XPC. The helper must run as a **launchd daemon** (not agent) because fskitd runs in the system namespace.

```bash
# Check daemon status
sudo launchctl list com.codebutler.aftertalk.helper
ps aux | grep AfterTalkHelper  # Should show running as root

# Check daemon plist exists
ls -la /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist

# Restart daemon
sudo launchctl unload /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist
sudo launchctl load /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist
```

## Full Reset Procedure

When mount completely fails:

```bash
# 1. Kill all related processes
sudo pkill -9 AfterTalkHelper
sudo pkill -9 fskitd
pkill -9 fskit_agent

# 2. Reinstall app
sudo rm -rf /Applications/AfterTalk.app
sudo cp -R ~/Library/Developer/Xcode/DerivedData/AfterTalk-*/Build/Products/Debug/AfterTalk.app /Applications/
sudo xattr -rd com.apple.quarantine /Applications/AfterTalk.app

# 3. Re-register extension
pluginkit -a /Applications/AfterTalk.app/Contents/Extensions/AfterTalkFS.appex

# 4. Reload daemon
sudo launchctl unload /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist 2>/dev/null
sudo launchctl load /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist

# 5. Toggle extension in System Settings → General → Login Items & Extensions → File System Extensions

# 6. Test mount
mount -F -t aft "aft://<username>@<server-ip>:548/" /tmp/afptest
```

## FSKit Implementation Notes

1. **xattrs**: Don't implement `supportedXattrNames(for:)` - let FSKit call `xattrs(of:)` instead
2. **AFP Bitmap**: Must include `.parentDirID` or `openFork` fails with "object not found"
3. **FinderInfo**: Only report in `xattrs(of:)` if non-nil; throw `ENOATTR` if missing
4. **Debugging**: Use `logger.fault()`, view with: `/bin/bash -c 'log show --predicate "subsystem == \"com.aftertalk.fs\"" --last 30s'`
5. **Auto-reconnection**: Connection errors trigger automatic reconnect; open forks are cleared

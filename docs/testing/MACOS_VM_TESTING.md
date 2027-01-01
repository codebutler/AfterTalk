# Isolated macOS UTM VM Live Testing & UTM Input Automation Playbook

Practical guide for running **isolated live macOS system tests** — FSKit (`AfterTalkFS.appex`), `SMAppService` background daemon registration, `scripts/install-daemon.sh`, `AfterTalkHelper` XPC, and signed `AfterTalk.app` builds — inside a dedicated **macOS UTM VM** (for example, `macOS 27`) so developers and agents never disturb a host Mac's `/Applications/AfterTalk.app`, `/Library/LaunchDaemons/`, `/Library/PrivilegedHelperTools/`, or host TCC / FSKit consent state.

> **Security rule:** Never write real passwords, personal usernames, personal IP addresses, or private keys into documentation, scripts, or logs. Always use placeholders (`<vm-name>`, `<vm-user>`, `<vm-host>`, `<vm-password>`, `<TEAM_ID>`).

---

## 1. Booting the VM & Non-Interactive SSH

### Boot and verify VM status (`utmctl`)

`utmctl` ships inside `UTM.app` (on `PATH` if symlinked, otherwise `/Applications/UTM.app/Contents/MacOS/utmctl`):

```bash
UTMCTL="$(command -v utmctl || echo /Applications/UTM.app/Contents/MacOS/utmctl)"

"$UTMCTL" list
"$UTMCTL" status "<vm-name>"
"$UTMCTL" start "<vm-name>"
```

### One-time SSH key installation (`SSH_ASKPASS_REQUIRE=force`)

- **Never** use `/usr/bin/expect` or a Python `pty` wrapper against macOS `sshd` — macOS uses `keyboard-interactive` (`Password:` with a capital `P`), causing `expect`/`pty` wrappers to hang.
- Use OpenSSH's built-in `SSH_ASKPASS_REQUIRE=force` once to install your local public key (`~/.ssh/id_ed25519.pub`) into the VM's `~/.ssh/authorized_keys`, then immediately remove the temporary askpass helper:

```bash
ASKPASS="$(mktemp /tmp/askpass.XXXXXX)"
trap 'rm -f "$ASKPASS"; unset VM_PASSWORD' EXIT
printf '#!/bin/sh\nprintf "%%s\\n" "$VM_PASSWORD"\n' > "$ASKPASS"
chmod 700 "$ASKPASS"

printf 'VM password: ' >&2
IFS= read -rs VM_PASSWORD
printf '\n' >&2

VM_PASSWORD="$VM_PASSWORD" DISPLAY=:0 SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force \
  ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
  -o PreferredAuthentications=keyboard-interactive,password \
  <vm-user>@<vm-host> \
  'umask 077 && mkdir -p ~/.ssh && key=$(cat) && (grep -qxF "$key" ~/.ssh/authorized_keys 2>/dev/null || printf "%s\n" "$key" >> ~/.ssh/authorized_keys)' \
  < ~/.ssh/id_ed25519.pub

rm -f "$ASKPASS"
unset VM_PASSWORD
```

### Subsequent non-interactive commands (`BatchMode=yes`)

Once the public key is installed, always pass `-o BatchMode=yes` so SSH fails fast instead of hanging on a password prompt:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=5 <vm-user>@<vm-host> "sw_vers && uname -m"
```

> **Note:** SSH sessions run in the `Background` Mach bootstrap namespace (`launchctl managername` → `Background`), not the interactive `Aqua` GUI session. Use SSH for file staging, `scripts/install-daemon.sh`, `launchctl`, `pluginkit`, `mount -F -t aft`, `aft` CLI runs, and opening URLs (`open ...`), and use the **UTM Input Automation Suite** below for clicking/typing inside macOS GUI and System Settings windows. For Finder/Desktop screenshot capture inside the VM's `Aqua` session, see [SCREENSHOTS.md](SCREENSHOTS.md).

---

## 2. UTM Input Automation Suite (`sdef /Applications/UTM.app`, `UTMi`)

UTM exposes a built-in AppleScript dictionary — **`UTM Input Automation Suite`** (four-character code `UTMi`) — that lets the host capture the VM's screen and inject mouse clicks, ASCII keystrokes, and raw PC AT scan codes directly into the guest.

This is the cleanest way to automate macOS OS-level UI flows inside the VM without requiring guest Accessibility/TCC permissions or touching host apps:
- **System Settings → General → Login Items & Extensions → By Category → File System Extensions** (enabling/toggling **AfterTalk File System**)
- **`SMAppService` Background App Activity** approval prompts and toggles
- **Live `AfterTalk.app` GUI flows** (onboarding, Settings, FSKit mount actions, helper registration)

Inspect the exact dictionary installed on your host at any time with:

```bash
sdef /Applications/UTM.app
```

> **Apple Virtualization backend requirement:** On the Apple backend (macOS VMs on Apple Silicon), `capture screen` and all `input *` commands route through the VM's display window, so **the VM display window must be open** (unlike QEMU VMs, where `capture screen` works without a visible window).

### Command Reference

| AppleScript Command | Parameters | Notes |
| --- | --- | --- |
| `capture screen vm to POSIX file "/tmp/utm-screen.png"` | `to` (`file`) | Saves the VM's primary display as a PNG (replaces any existing file). |
| `input mouse click vm at {x, y}` | `at` (`{x, y}` integers), optional `to <monitor>` (1-indexed), optional `with mouse button left\|right\|middle` | On the Apple backend, `{x, y}` are **exact pixel coordinates** of the PNG saved by `capture screen`, and only monitor `1` is supported. |
| `input keystroke vm text "..."` | `text` (ASCII string), optional `with modifiers {command, shift, option, control, caps lock, escape}` | Sends ASCII characters as a keystroke sequence. |
| `input scan code vm codes {28, 156}` | `codes` (list of integers) | Sends raw **PC AT set 1** scan codes (press, then release = `press + 128`). On the Apple backend, UTM translates them to the matching Mac keys. |

#### Common PC AT Set 1 Scan Codes (`input scan code`)

| Key | Press | Release (`+0x80`) | `codes` List |
| --- | --- | --- | --- |
| Return / Enter | `28` (`0x1C`) | `156` (`0x9C`) | `{28, 156}` |
| Escape | `1` (`0x01`) | `129` (`0x81`) | `{1, 129}` |
| Backspace | `14` (`0x0E`) | `142` (`0x8E`) | `{14, 142}` |
| Tab | `15` (`0x0F`) | `143` (`0x8F`) | `{15, 143}` |
| Space | `57` (`0x39`) | `185` (`0xB9`) | `{57, 185}` |

### Ready-to-Use `osascript` Examples

```bash
VM_NAME="<vm-name>"

# 1. Capture the current VM display to a PNG
osascript -e "tell application \"UTM\"
    set vm to virtual machine named \"$VM_NAME\"
    capture screen vm to POSIX file \"/tmp/utm-screen.png\"
end tell"

# 2. Click exact pixel coordinates {x, y} measured from /tmp/utm-screen.png
osascript -e "tell application \"UTM\"
    set vm to virtual machine named \"$VM_NAME\"
    input mouse click vm at {640, 420}
end tell"

# 3. Type ASCII text via an environment variable so secrets never appear in `ps` / shell history
#    (optionally add `with modifiers {command}` / `{shift}` / `{option}` / `{control}`)
printf 'Text to type: ' >&2
IFS= read -rs UTM_TEXT
printf '\n' >&2
UTM_TEXT="$UTM_TEXT" osascript -e "tell application \"UTM\"
    set vm to virtual machine named \"$VM_NAME\"
    input keystroke vm text (system attribute \"UTM_TEXT\")
end tell"
unset UTM_TEXT

# 4. Press & release Return using PC AT set 1 scan codes (28 = press, 156 = release)
osascript -e "tell application \"UTM\"
    set vm to virtual machine named \"$VM_NAME\"
    input scan code vm codes {28, 156}
end tell"
```

### Closed-Loop System Settings Automation Workflow

1. **Open the exact System Settings pane via SSH** (avoids navigating menus manually):
   ```bash
   ssh -o BatchMode=yes <vm-user>@<vm-host> \
     'open "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"'
   ```
2. **Capture the VM screen** with `capture screen vm to POSIX file "/tmp/utm-screen.png"` and inspect the PNG dimensions/pixel coordinates of the target row or toggle (for example, the info `(i)` button next to **By Category → File System Extensions**, the **AfterTalk File System** toggle, or the **Allow in the Background** toggle for `SMAppService`).
3. **Click the target** with `input mouse click vm at {x, y}` using the exact PNG pixel coordinates.
4. **Authenticate if prompted** by macOS (`Touch ID or enter password`): reuse step 3 of the `osascript` examples above — read the password into `UTM_TEXT` with `IFS= read -rs UTM_TEXT` and pass it with the command-scoped `UTM_TEXT="$UTM_TEXT" osascript ...` assignment so `input keystroke vm text (system attribute "UTM_TEXT")` receives the value without exposing it in `osascript -e` argv — followed by `input scan code vm codes {28, 156}` (Enter).
5. **Re-capture** `/tmp/utm-screen.png` and verify the UI state changed, then cross-check via SSH (`launchctl`, `FSClient`, `mount -F -t aft`).

---

## 3. Deploying & Testing Signed `AfterTalk.app`, `AfterTalkHelper` & FSKit

### Stage signed artifacts into the VM

Build on the host (never replacing the host's `/Applications/AfterTalk.app` or `/Library/LaunchDaemons/`), then copy the built bundle and CLI into the VM:

```bash
# Copy signed AfterTalk.app and signed aft CLI into the VM staging directory
rsync -az --delete -e "ssh -o BatchMode=yes -o ConnectTimeout=5" \
  /path/to/Build/Products/Release/AfterTalk.app/ <vm-user>@<vm-host>:/tmp/AfterTalk.app/
scp -o BatchMode=yes -o ConnectTimeout=5 /path/to/signed/aft <vm-user>@<vm-host>:/tmp/aft
```

Install into `/Applications/AfterTalk.app` inside the VM (or run `scripts/install-daemon.sh` inside the VM when testing the launchd daemon installer directly). Non-interactive `sudo -n` commands over `BatchMode=yes` SSH require a `NOPASSWD` sudo test account inside the disposable VM; otherwise run these commands in an interactive VM terminal where `sudo` can prompt normally:

```bash
ssh -o BatchMode=yes <vm-user>@<vm-host> '
  sudo -n rm -rf /Applications/AfterTalk.app
  sudo -n cp -R /tmp/AfterTalk.app /Applications/AfterTalk.app
  sudo -n chown -R root:wheel /Applications/AfterTalk.app
  sudo -n xattr -rd com.apple.quarantine /Applications/AfterTalk.app 2>/dev/null || true
'
```

- **Testing `SMAppService` helper registration:** Launch `/Applications/AfterTalk.app` inside the VM, trigger `SMAppService.daemon(plistName: "com.codebutler.aftertalk.helper.plist")` registration in AfterTalk's Settings, approve **Background App Activity** via the UTM Input Automation workflow above, and verify with `sudo launchctl print system/com.codebutler.aftertalk.helper`.
- **Testing `scripts/install-daemon.sh`:** Run [`scripts/install-daemon.sh`](../../scripts/install-daemon.sh) inside a checkout in the VM to verify root-owned helper installation (`/Library/PrivilegedHelperTools/AfterTalk/MacOS/AfterTalkHelper` + `Frameworks/`), `/Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist` bootstrap, and FSKit registration.
- **Testing FSKit mount:** Toggle **AfterTalk File System** under **By Category → File System Extensions**, then run:
  ```bash
  ssh -o BatchMode=yes <vm-user>@<vm-host> '
    mkdir -p /tmp/afptest
    mount -F -t aft "aft://<afp-user>@<afp-host>:548/" /tmp/afptest
    ls -la /tmp/afptest
    umount /tmp/afptest
  '
  ```

---

## 4. Hard-Won macOS 27 Live-Testing Notes

1. **Always toggle FSKit under *By Category → File System Extensions*, never *By App*:**
   - Open **System Settings → General → Login Items & Extensions → By Category → File System Extensions** and toggle **AfterTalk File System** there.
   - Toggling the extension under **By App** can fail inside macOS's `LoginItems` extension with `NSPOSIXErrorDomain Code=1` (`Operation not permitted`).

2. **`pluginkit -m -v` can show `+` while `FSClient.shared.installedExtensions` still reports `isEnabled: false`:**
   - Replacing `/Applications/AfterTalk.app` causes `fskit_agent` to reset FSKit user consent even though `pluginkit -m -v` continues showing `+` for `com.codebutler.aftertalk.fs`.
   - `FSClient.shared.installedExtensions` (used by `FSKitMountService.refreshExtensionStatus()`) will report `isEnabled: false` and `mount -F -t aft` will fail until you explicitly re-toggle **AfterTalk File System** off and back on under **By Category → File System Extensions**.

3. **`AfterTalkHelper` enforces XPC peer code-signing (`TeamIdentifier`):**
   - `XPCPeerPolicy` in [`Sources/AfterTalkHelper/AfterTalkHelper.swift`](../../Sources/AfterTalkHelper/AfterTalkHelper.swift) reads the helper's own `kSecCodeInfoTeamIdentifier` at startup (failing closed if unsigned) and enforces `NSXPCConnection.setCodeSigningRequirement` requiring `anchor apple generic`, a matching `certificate leaf[subject.OU] = "<TEAM_ID>"`, and an allowed identifier (`com.codebutler.aftertalk`, `com.codebutler.aftertalk.fs`, `com.codebutler.aftertalk.gui`, or `aft`).
   - Live non-root `aft ... --mode xpc` tests therefore require a **Developer-ID-signed** `aft` binary matching the helper's Team ID — an unsigned or ad-hoc `swift build` binary will be rejected by XPC.

4. **Shared NAT `vmnet` drops non-IP EtherTalk (IEEE 802.3 SNAP) frames:**
   - Apple `Virtualization.framework`'s shared NAT `vmnet` does **not** forward non-IP IEEE 802.3 SNAP EtherTalk frames between guest and host.
   - Inside a shared-NAT macOS UTM VM, use `en0` to verify local `AfterTalkHelper` BPF device opening/binding and self-frame paths. For full end-to-end EtherTalk traffic between peers, use the isolated headless VM lab (`scripts/vm-lab/l2_hub.py` on `127.0.0.1`; see [VM_LAB_SETUP.md](VM_LAB_SETUP.md)) or a private host-only bridge with no uplink — never attach test VMs to a production or public network.

---

## 5. Post-Run Cleanup

Always remove temporary screenshots, staged bundles, and test mount points after finishing a run:

```bash
rm -f /tmp/utm-screen*.png
# Use rmdir (never rm -rf) on the mount point so a still-mounted AFP share is never wiped
ssh -o BatchMode=yes <vm-user>@<vm-host> 'rm -rf /tmp/AfterTalk.app /tmp/aft && rmdir /tmp/afptest'
```

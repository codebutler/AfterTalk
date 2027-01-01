# AfterTalk Screenshot Capture Playbook

Practical guide for capturing authentic, reproducible, zero-desktop-interruption screenshots of **AfterTalk** across macOS, Ubuntu Linux Wayland, Classic Mac OS VMs, and the website.

> **Core integrity rule**: Every screenshot in `docs/screenshots/`, `website/public/`, and PR descriptions **MUST** show genuine rendered windows — never synthesized/painted OS chrome, never X11/XWayland on Linux, and never mock Classic Mac framebuffers.

---

## Hero Layout Geometry (macOS & Linux Twins)

Both `docs/screenshots/aftertalk-action{,-dark}.png` (macOS) and `docs/screenshots/aftertalk-linux{,-dark}.png` (Ubuntu 24.04 Wayland) share an exact **`2720×1530`** (`1360×765` logical @ `2×` HiDPI) 4-window composition so toggling **macOS | Linux** on the website has zero layout jump:

| Slot | Window | Logical Rect (`x, y, w×h`) | Notes |
| --- | --- | --- | --- |
| Top-left | `AfterTalk` (unified 48×42 icon-only toolbar + Network Map) | `(14, 40)`, `644×444` | Active Platinum pinstripes; canonical 3-branch topology (`My AfterTalk` → `EtherTalk`, `LocalTalk`, `Alice's MacBook Pro`) with System 6/7/OS 8 & LaserWriter IIg / ImageWriter II icons |
| Bottom-left | `Peers Activity` | `(14, 498)`, `644×360` | Active Platinum pinstripes; deterministic Peer ID `A7F2-91C4`, 2 peers online, 3 relays |
| Top-right | Native OS File Manager (`Quadra 800 HD`) | `(673, 40)`, `673×320` | **Focused/active** real macOS Finder or Ubuntu Files (Nautilus), `~196–204px` sidebar showing mounted `Quadra 800 HD ⏏` (contrasting cleanly with local `Macintosh HD` on macOS), 4×2 grid of 8 authentic Mac OS 8.1 items, **no Get Info dialog** |
| Bottom-right | `Quadra 800` | `(673, 374)`, `673×579` | Active Platinum pinstripes, **`14px` wallpaper gap** below file manager, genuine Classic Mac OS 8.1 screen (`website/public/classic/hero-macos81-quadra800.png`) showing `About This Computer` (`Mac OS 8.1`) and `Quadra 800 HD` open with the **exact same 8 items** |

The 8 matching `Quadra 800 HD` items across macOS Finder, Ubuntu Nautilus, and Classic Mac OS 8.1 Finder are:
- **Folders (row 1)**: `Apple Extras`, `Applications`, `System Folder`, `Utilities`
- **Files (row 2)**: `About Mac OS 8.1 Update`, `Apple Video Player`, `AppleCD Audio Player`, `Drive Setup`

---

## 1. AfterTalk Platinum Windows on macOS (100% Headless Offscreen Metal)

Setting `AFTERTALK_CAPTURE_DIR` (non-empty) or `AFTERTALK_IDLE_PURITY_CHECK=1` automatically runs `AfterTalkGUI` **100% headlessly via offscreen Metal** at `2×` Retina (`NSApplication.ActivationPolicy.prohibited`, zero `NSWindow`s, no Dock icon, no menu bar takeover, no focus steal).

- **NEVER** pass `AFTERTALK_VISIBLE_CAPTURE=1` or open visible GUI windows on a developer's host macOS desktop without explicit permission.
- **Website pictures made on Linux**: Set `AFTERTALK_CAPTURE_PLATFORM=macos`, so that Settings shows the Mac app's Finder pane instead of Mounted Volumes, as in the other website pictures.
- **Active pinstripes on all hero windows**: Pass `AFTERTALK_FORCE_ACTIVE=1` (wired into `PlatinumIsWindowActive` and `computeWindowActiveState`) so every captured hero window renders with active Platinum pinstripes and full-contrast controls without affecting normal interactive focus behavior.
- **Exact `644×360` Peers Activity sizing**: Passing `AFTERTALK_ALIGNED_HERO=1` locks `Peers Activity` to `644×360` directly in `P2PActivityScreen` (necessary in offscreen Metal where `NSApp.windows` is empty) and clears any host LAN Bonjour/SLP/SavedServer rows (`cfprefsd` ignores `$HOME` on macOS, so `ScreenshotCapture+Hero.swift` explicitly clears them via `seedDemo([])`).
- **Offscreen padding**: Offscreen Metal captures include a `28pt` (`56px` at `2×`) lavender backdrop border around each window (`1400×1000` → `1288×888` inner `644×444`; `1400×832` → `1288×720` inner `644×360`; `1458×1270` → `1346×1158` inner `673×579`). Crop those 56px margins cleanly when compositing.

```bash
# Build once, then capture Light & Dark hero windows headlessly (zero host windows)
swift build --product AfterTalkGUI
for mode in light dark; do
  mkdir -p "/tmp/hero-platinum/$mode" "/tmp/hero-platinum/home-$mode"
  HOME="/tmp/hero-platinum/home-$mode" \
  AFTERTALK_NO_TELEMETRY=1 \
  AFTERTALK_FORCE_ACTIVE=1 \
  AFTERTALK_ALIGNED_HERO=1 \
  AFTERTALK_APPEARANCE="$mode" \
  AFTERTALK_CAPTURE_DIR="/tmp/hero-platinum/$mode" \
    .build/debug/AfterTalkGUI
done
```

---

## 2. Real macOS Finder & Desktop Captures (Dedicated macOS UTM VM)

**NEVER** open Finder, toggle Light/Dark appearance, or run `screencapture` on a developer's host macOS desktop. Always capture real macOS Finder and wallpaper/menu bar inside the dedicated macOS UTM VM (`eric@Erics-Virtual-Machine.local`, fallback `192.168.64.11`).

> **Isolated macOS live testing (FSKit, `SMAppService`, `AfterTalkHelper` XPC, signed `AfterTalk.app`) & `UTM Input Automation Suite`:** See [MACOS_VM_TESTING.md](MACOS_VM_TESTING.md) for booting the macOS UTM VM via `utmctl`, driving System Settings and live app UI with UTM's AppleScript `UTMi` commands (`capture screen`, `input mouse click`, `input keystroke`, `input scan code`), and macOS 27 FSKit/XPC/vmnet notes.

### Non-interactive SSH authentication (CRITICAL)
- **NEVER** use `/usr/bin/expect` or a Python `pty` wrapper for SSH against macOS `sshd` — macOS uses `keyboard-interactive` (`Password:` with capital `P`), causing `expect`/`pty` scripts to hang indefinitely.
- **ALWAYS** use OpenSSH's built-in `SSH_ASKPASS_REQUIRE=force` to install your local `~/.ssh/id_ed25519.pub` into the VM's `~/.ssh/authorized_keys` once, then use passwordless `ssh`/`scp` with `-o ConnectTimeout=5`:

```bash
ASKPASS=$(mktemp /tmp/askpass.XXXXXX)
printf '#!/bin/sh\necho <vm-password>\n' > "$ASKPASS"
chmod 700 "$ASKPASS"
PUBKEY="$(cat ~/.ssh/id_ed25519.pub)"
DISPLAY=:0 SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force \
  ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o PreferredAuthentications=keyboard-interactive,password \
  eric@Erics-Virtual-Machine.local \
  "mkdir -p ~/.ssh && chmod 700 ~/.ssh && (grep -qxF '$PUBKEY' ~/.ssh/authorized_keys 2>/dev/null || echo '$PUBKEY' >> ~/.ssh/authorized_keys) && chmod 600 ~/.ssh/authorized_keys" </dev/null
rm -f "$ASKPASS"
```

### Aqua GUI session & macOS TCC rules
- Background `sshd` sessions run in the `Background` Mach bootstrap session (`launchctl managername` → `Background`), NOT `Aqua`, so `screencapture` fails with `could not create image from display` and `osascript` hits TCC prompts.
- **Execution pattern**: Grant **Screen & System Audio Recording**, **Automation → Finder**, and **Automation → System Events** once to **Terminal.app** inside the VM (plus click **Allow** on the one-time ScreenCaptureKit consent sheet). Then drive captures over SSH by writing a script to `/tmp/capture-vm-finder.command` (`chmod +x`), launching it in the VM's Aqua session via `open -a Terminal /tmp/capture-vm-finder.command`, polling for a `.done` sentinel with a strict timeout, and copying PNGs back via `scp`.
- **Disable VM screen auto-lock & keep display awake**: Turn off auto-lock in the VM's **System Settings → Lock Screen** (`Start Screen Saver` / `Require password` → **Never**), and start `caffeinate -u -t 90 &` inside the capture script (killed in `cleanup()`). If the VM screen locks (`CGSSessionScreenIsLocked = true`), `screencapture -l` fails with `could not create image from window`.
- **No Xcode CLT required in VM**: Do not assume `python3` or `swift` exists in the VM (`/usr/bin/python3` triggers an Xcode CLT install dialog!). Use built-in `bash`, `perl`, `plutil`, `osascript`, `hdiutil`, `screencapture`, and `sips` inside the VM. Build the temporary `PowerMacG4HD.dmg` (with `NSWorkspace.shared.setIcon` + `com.apple.FinderInfo` xattrs) headlessly on the host (`hdiutil attach -nobrowse`), `hdiutil convert -format UDZO`, and `scp` it to `/tmp/PowerMacG4HD.dmg` in the VM.

### Clean Finder & AfterTalk menu bar capture checklist
1. Immediately hide Terminal (`set visible of process "Terminal" to false`) and quit `System Settings` before capturing.
2. **Capture AfterTalk's real macOS menu bar (`54px` / `27pt @ 2×`) before attaching `PowerMacG4HD.dmg`**: Build an ad-hoc signed local `AfterTalk.app` on the host (`xcodegen generate && xcodebuild -project AfterTalk.xcodeproj -scheme AfterTalk -configuration Debug ... CODE_SIGNING_ALLOWED=NO build && codesign --force --deep --sign - ...`) — **never** launch it on the host Mac — and `rsync` it to `/tmp/AfterTalk.app` inside the macOS 27 VM. Launch `/tmp/AfterTalk.app` inside the VM's Aqua session (`open -n --env HOME=/tmp/aft-menubar-home --env AFTERTALK_NO_TELEMETRY=1 /tmp/AfterTalk.app`), activate `AfterTalk`, move its windows below the top strip, and capture Light & Dark full-screen `screencapture -x` frames (waiting ~4s after toggling `dark mode` so the dynamic wallpaper finishes crossfading). This captures AfterTalk's genuine menu bar (` AfterTalk File Edit View Network Window` on the left AND the Horizontal Mirror Sleek `menubar_36.png` `NSStatusItem` next to Spotlight/Control Center/clock on the right) instead of Finder's menu bar, with no stray removable disk icon in the top-right corner. Quit `AfterTalk` and delete `/tmp/AfterTalk.app` on cleanup.
3. Attach `/tmp/Quadra800HD.dmg` with `-shadow /tmp/q800hd.shadow` (writable shadow for `.DS_Store`). Naming the remote volume **`Quadra 800 HD`** cleanly contrasts local `Macintosh HD` above and mounted remote **`Quadra 800 HD ⏏`** below under **Locations** in Finder's sidebar.
4. **Native symmetric 4×2 grid & 2-line label wrapping**: Do **not** use `arrangement = not arranged` (freeform mode uses wide single-line labels and risks asymmetric right-edge crowding). Instead, enable `defaults write com.apple.finder _FXSortFoldersFirst -bool true` (folders row 1 A–Z, files row 2 A–Z, restored in `cleanup()`) and write a clean `.DS_Store` with `'.' → 'icvp'` (`gridSpacing = 58.0`, `iconSize = 48.0`, `textSize = 11.0`, `arrangeBy = "name"`). Finder then natively lays out all 8 items in a symmetric 4×2 grid inside the `469px` content pane with generous balanced left/right padding and clean 2-line wrapping.
5. Collapse Finder's `Favorites` section (`SidebarPlacesSectionDisclosedState = false`, `SidebarDevicesSectionDisclosedState = true`) and set `SidebarWidth2 = 204` so **`Locations → Quadra 800 HD ⏏`** fits unclipped inside the `673×320` window.
6. Ensure Finder is **actively focused** (`set index of w to 1`, `activate`) so traffic lights are vibrant red/yellow/green (never grayed-out unfocused chrome). Use `id of front Finder window` directly as the `CGWindowID` for `screencapture -x -l "$WID"` (avoiding `CGWindowListCopyWindowInfo`).
7. Always restore the VM's original `dark mode`, close Finder windows, detach `$ATTACHED_DEV`, remove shadow/temp files, and write the `.done` sentinel inside a `trap cleanup EXIT`.
8. Standalone VM script: [`scripts/capture-macos-hero-vm.sh`](../../scripts/capture-macos-hero-vm.sh) — updates both `docs/screenshots/aftertalk-action{,-dark}.png` and the standalone window-only Light & Dark Finder PNGs at `website/public/gui/{light,dark}/macos-finder-mounted.png`. Pass `--reuse-vm-captures` on a host macOS machine to run **100% headlessly** (skips all Finder/`osascript`/`screencapture` calls, captures fresh Light & Dark AfterTalk Platinum windows via offscreen Metal, and recomposites them onto the committed VM-captured Finder windows and 54px AfterTalk menu bar strips).

---

## 3. Real Ubuntu 24.04 Nautilus & Wayland Captures (Headless Docker Sway)

Every Linux desktop screenshot **MUST** be captured on a modern native Wayland compositor (`SDL_VIDEODRIVER=wayland`, Sway + `grim`) — never X11, XWayland, or XFCE/Xvfb.

```bash
./scripts/test-wayland-headless.sh --docker --hero \
  --out docs/screenshots/aftertalk-linux.png \
  --out-dark docs/screenshots/aftertalk-linux-dark.png
```

In `--hero` mode, `scripts/test-wayland-headless.sh` also captures standalone window-only Light & Dark Ubuntu Files (Nautilus) PNGs (using two-background `#000000`/`#ffffff` alpha matting in Sway so rounded Libadwaita corners stay cleanly transparent with zero wallpaper bleed) and writes them directly to `website/public/gui/{light,dark}/linux-nautilus-mounted.png`.

### Hard-won Ubuntu 24.04 / Nautilus 46 / Sway lessons
- **CRITICAL — NEVER set `GTK_THEME` on Libadwaita / Nautilus 46**: Setting `GTK_THEME=Yaru` or `GTK_THEME=Adwaita:dark` overrides Libadwaita's built-in stylesheet with legacy GTK4 CSS that injects `gridview > child box { margin: 12px; border-spacing: 8px; }`, creating a massive ~44px empty gap between every icon and its label! Instead, leave `GTK_THEME` **unset**, set `ADW_DEBUG_COLOR_SCHEME=prefer-light` or `prefer-dark`, `gtk-icon-theme-name=Yaru`, and `gtk-font-name=Ubuntu Sans 9.5`.
- **`G_RESOURCE_OVERLAYS` for exact `673×320` desktop layout**: Nautilus 46 hardcodes `height-request=380` and a narrow-mode breakpoint `max-width: 682sp` inside its compiled UI GResource. Overlaying `/org/gnome/nautilus/ui/nautilus-window.ui` with `height-request=300`, `min-sidebar-width=196`, and `max-width: 500sp` (plus compact headerbar button padding in `gtk-4.0/gtk.css`, never touching `gridview` cells) lets real Nautilus render cleanly at `673×320` with rounded bottom corners, unclipped sidebar (`Quadra 800 HD ⏏`), unclipped path bar (`[drive] Quadra 800 HD`), and an exact **`14px` wallpaper gap** above `Quadra 800`.
- **Real mounted volume in Nautilus sidebar**: GIO's `GUnixVolumeMonitor` ignores `tmpfs` and `overlay` bind mounts. Passing `--cap-add SYS_ADMIN --device /dev/fuse` to Docker and mounting the staged folder via real kernel FUSE 3 (`fuse.aftertalk`) at `/media/<user>/Quadra 800 HD` makes Nautilus automatically display **`Quadra 800 HD ⏏`** as an active mounted volume in the sidebar and root the path bar cleanly at `[drive] Quadra 800 HD` (zero clipped `Home /`).
- **All 3 AfterTalk windows active**: Set `AFTERTALK_WAYLAND_HERO=1` and `AFTERTALK_FORCE_ACTIVE=1` so `AfterTalk`, `Peers Activity`, and `Quadra 800` all render with active Platinum pinstripes while Sway focuses `org.gnome.Nautilus` (so Nautilus also renders in its crisp active/focused state).
- **Authentic Ubuntu 24.04 chrome**: Uses `swift:6.4.4-noble`, `yaru-theme-icon`, `ubuntu-wallpapers` (`warty-final-ubuntu.png` / `ubuntu-wallpaper-d.png`), `fonts-ubuntu`, `swaybg`, and a `26px` dark GNOME-style `waybar` top panel (`font-size: 1px` on workspace pills prevents Waybar inflating to `36px`; always start Waybar *after* `dbus-daemon`).
- **Persistent GSettings in Docker**: Without `dconf-service`, `gsettings` falls back to memory. Set `GSETTINGS_BACKEND=keyfile` and configure both `org.gtk.Settings.FileChooser` and `org.gtk.gtk4.Settings.FileChooser` (`sort-directories-first true`, `migrated-gtk-settings true`).
- **QuickTime MIME magic**: Use big-endian `struct.pack(">I4s4sI4s", 20, b"ftyp", b"qt  ", 0x20050300, b"qt  ")` + `moov` so `shared-mime-info` identifies `Sample Movie` as `video/quicktime` and renders the Yaru video icon.
- **Docker disk hygiene**: Clean temporary images/containers after runs (`docker ps -a`, `docker image prune -f`) so Docker Desktop never exhausts disk space.

---

## 4. Real Classic Mac OS 9.2.2 Captures (Headless QEMU)

- **ALWAYS** boot Classic Mac VMs headlessly via [`scripts/vm-lab/aft-vm-lab`](../../scripts/vm-lab/aft-vm-lab) (`-display none -audio none`, `--rootless-l2` for zero `sudo`, disposable CoW overlay backed by golden images in `~/AfterTalkTestVMs/`).
- **NEVER** mutate golden base disk images (`disk.qcow2`, `.img`, `.hda`) and **NEVER** launch visible QEMU (`--headed`), Snow, Mini vMac, or GSport GUI windows on a developer's host macOS desktop.
- **Capture via QMP**: Use `./scripts/vm-lab/aft-vm-lab screenshot <vm> <out.png>` (lossless QMP `screendump` PPM → PNG).
- **Staging real Classic Mac files**: Transfer authentic Mac OS 9 files (preserving both data & resource forks plus Type/Creator codes) over live AFP using `.build/debug/aft afp connect -H <net.node.socket> -i udp://127.0.0.1:<hub-port> ...` (`get` / `put` / `mkdir` / `rm`).
- **Interactive GUI tweaks inside headless QEMU `mac99`**: `mac99,via=pmu` uses a relative ADB mouse (`rel`, not `abs` tablet). Drive clicks/drags reliably via a closed-loop QMP pixel-diff cursor finder (jiggle `+6px`/`-6px` across two QMP `screendump`s to locate the cursor hotspot to `±1px`), use `0.12s` mouse-down hold times so Mac OS 9 registers clicks, switch resolution cleanly to `800×600` via the Control Strip for maximum legibility inside the `673`-wide Remote Control canvas, and run `View → Clean Up` for exact icon baselines.
- Always run `./scripts/vm-lab/aft-vm-lab down` when done so overlays and hubs are cleaned up.

---

## 5. Website Verification & PR Checklist

`website/scripts/prepare.mjs` automatically syncs `docs/screenshots/aftertalk-{action,linux}{,-dark}.png` byte-for-byte into `website/public/gui/{light,dark}/aftertalk-{action,linux}.png` during `bun run build`.

```bash
cd website
bun install --frozen-lockfile
bun run build && bun run check
# Also verify PR preview / subdirectory base path when changing image paths or links:
SITE_BASE=/AfterTalk/pr-preview/pr-257/ bun run build && SITE_BASE=/AfterTalk/pr-preview/pr-257/ bun run check
```

Before committing and pushing:
1. **Visually inspect ALL 4 hero PNGs** (`aftertalk-action.png`, `aftertalk-action-dark.png`, `aftertalk-linux.png`, `aftertalk-linux-dark.png`) side-by-side at high resolution:
   - Identical `2720×1530` dimensions and exact 4-window alignment.
   - macOS top menu bar (`54px` @ `2×`) shows **AfterTalk's** real menu bar (` AfterTalk File Edit View Network Window` on the left and the Horizontal Mirror Sleek `menubar_36` status item next to Spotlight/Control Center/clock on the right) in both Light and Dark modes — never Finder's menu bar.
   - Vibrant active/focused chrome on **all 4 windows** (macOS traffic lights colorful, Nautilus active, all 3 AfterTalk windows with active Platinum pinstripes).
   - Visible sidebar with mounted **`Quadra 800 HD ⏏`** in both Finder and Nautilus, crisp icon-to-label spacing, zero clipping, exact `14px` gap above `Quadra 800`.
   - Matching `Quadra 800 HD` Finder window with the exact same 8 items (plus `About This Computer` showing `Mac OS 8.1`) open inside `Quadra 800`.
2. Clean up `.build`, `website/dist`, temporary `/tmp` files (both host and VM), and unused Docker artifacts.
3. Attach and embed the updated screenshots directly in the PR description or review comment via `gh pr edit` / `gh pr comment --attach '<path>#<alt text>'`.

### Pictures in pull requests from a cloud session

Claude's cloud sessions cannot use `gh pr --attach`, and their GitHub connection turns long picture links into plain text. In 50 links from 11 pull requests, all of up to 148 characters rendered and all of 150 or more did not. Stay within that limit; do not try to get around it with redirects, link shorteners or other encodings.

1. Look at every picture first. The repository is public, and a pushed picture stays reachable by its commit SHA after it is removed.
2. Put the pictures in `pr-media/` with short names (such as `pr-media/login-before.png`), and commit them on their own.
3. Remove `pr-media/` in the next commit, so that it never reaches `main`. Push both commits.
4. Embed each picture with the full SHA of the first commit. Keep the address under 140 characters, which leaves about 35 for the file name:
   ```
   ![Login before](https://raw.githubusercontent.com/codebutler/AfterTalk/<full commit SHA>/pr-media/login-before.png)
   ```
5. Read the description back with `gh api repos/codebutler/AfterTalk/pulls/<number> --jq .body`. If a link came back as code text, shorten the file name.

---

## 6. Full-App Interactive Screenshot Review Tool

Regenerate the complete Light & Dark 2× Retina interactive review and annotation HTML (`aftertalk-screenshot-review.html`) covering every `AfterTalkGUI` window, dialog, Settings pane, Activity Monitor, Previewer, Widget Gallery, Platform/Hero capture, and paired Light/Dark Platinum Icon Inspection Plates in one command:

```bash
# Full Light & Dark 2x Retina review doc + Icons plates (100% headless offscreen Metal)
./scripts/generate-screenshot-review.sh --output /tmp/aftertalk-screenshot-review --open
```

### Options

| Flag | Description |
| --- | --- |
| `--output <dir>` | Target directory for `aftertalk-screenshot-review.html` and `screenshots/{light,dark}/` (default: `/tmp/aftertalk-screenshot-review`) |
| `--binary <path>` | Use an existing prebuilt `AfterTalkGUI` binary instead of compiling |
| `--skip-build` | Reuse `.build/debug/AfterTalkGUI` without re-running `swift build` |
| `--icons-only` | Fast path: render only the Light & Dark Platinum `Icons` inspection plates + interactive HTML |
| `--no-icons` | Skip `Icons` plate rendering |
| `--with-wasm` | Also rebuild `AfterTalkGUI.wasm` via Docker (`scripts/build-wasm-gui.sh --docker`) and capture live Browser `/admin/` Light & Dark via headless Chrome (by default copies committed `website/public/gui/{light,dark}/browser-admin*.png`) |
| `--sync-website` | Crop the `56px` offscreen Metal backdrop and sync all freshly captured Light & Dark GUI screenshots into `website/public/gui/{light,dark}/` plus shared icons from `Sources/AfterTalkGUI/Resources/Icons/` into `website/public/icons/` (preserves external platform captures and fails if any non-external committed GUI PNG is unmapped) |
| `--open` | Open the generated `aftertalk-screenshot-review.html` in the default browser when finished |

### How It Works

- **100% headless offscreen Metal**: `scripts/screenshot-review/build_review.py` always runs `AfterTalkGUI` with `AFTERTALK_CAPTURE_DIR`, `AFTERTALK_FORCE_ACTIVE=1`, `AFTERTALK_NO_TELEMETRY=1`, and an isolated temporary `$HOME` (explicitly unsetting `AFTERTALK_VISIBLE_CAPTURE`).
- **Auto-discovery for future screens**: Curated slugs, categories, titles, and Swift source mappings live in [`scripts/screenshot-review/metadata.json`](../../scripts/screenshot-review/metadata.json). Any newly added `AFTERTALK_*_CAPTURE` pass in `ScreenshotCapture.swift` or new `snap(...)` output is automatically discovered, categorized, and added to the review viewer without manual script edits.
- **Icons inspection plates**: [`scripts/screenshot-review/render_icons.py`](../../scripts/screenshot-review/render_icons.py) renders paired Light Platinum (`#DDDDDD`) and Dark Platinum (`#2B2E36`) 2× Retina plates (1× native + 4× nearest-neighbor zoom) covering 100% of `Sources/AfterTalkGUI/Resources/Icons/`, AppIcon/Linux hicolor/favicon/website SVGs, and runtime transforms (`openFolder32` `ttOpen`, `kTransformDisabled`, status LEDs & pixel badge). Uses Pillow directly if installed, automatically falls back to `uv run --with pillow` if `uv` is available, or skips gracefully with a clear notice if Pillow is unavailable.
- **Zero external dependencies (`file://` ready)**: The viewer HTML ([`scripts/screenshot-review/template.html`](../../scripts/screenshot-review/template.html)) works completely offline via `file://` with trackpad pinch-to-zoom, two-finger pan, Space+drag pan, Pin (`1`) & Box (`2`) annotations, `localStorage` persistence, JSON save/load, annotated PNG export, and `"Export Prompt"` Markdown generation for coding agents. Never commit generated review HTML or output screenshot directories to git.

### Bulk-Refreshing Website Light & Dark GUI Screenshots (`--sync-website`)

To keep the live Starlight documentation website (`website/public/gui/{light,dark}/` and `website/public/icons/`) in sync after GUI polish, icon updates, or shared Platinum widget changes, run:

```bash
# Refresh all 72 Metal Light & Dark GUI pairs + shared icons (100% headless offscreen Metal)
./scripts/generate-screenshot-review.sh --sync-website

# Also rebuild AfterTalkGUI.wasm via Docker and refresh Browser /admin/ Light & Dark PNGs (all 74 pairs)
./scripts/generate-screenshot-review.sh --sync-website --with-wasm

# Refresh the 4 README / homepage hero composites 100% headlessly (macOS + Ubuntu Wayland)
./scripts/capture-macos-hero-vm.sh --reuse-vm-captures
./scripts/test-wayland-headless.sh --docker --hero \
  --out docs/screenshots/aftertalk-linux.png \
  --out-dark docs/screenshots/aftertalk-linux-dark.png

# Verify website links, frontmatter, and assets before committing
cd website && bun install --frozen-lockfile && bun run build && bun run check
```

- **Deterministic mapping & drift guard**: Every committed Metal GUI screenshot and Browser `/admin/` PNG is mapped in `website_sync` inside [`scripts/screenshot-review/metadata.json`](../../scripts/screenshot-review/metadata.json). `--sync-website` automatically crops the `56px` (`28pt @ 2×`) offscreen Metal backdrop border so every window sits flush inside Starlight's panel frame, updates any changed shared icons from `Sources/AfterTalkGUI/Resources/Icons/` into `website/public/icons/` (leaving website-only `appleScript_32.png` and 32×32 `aftertalk_32.png` untouched), and fails loudly if any committed non-external PNG in `website/public/gui/{light,dark}/` is missing from the mapping.
- **Preserved external platform captures**: The 3 external non-Metal pairs are explicitly left untouched by `--sync-website` and come from their respective platform capture workflows:
  - `website/public/gui/{light,dark}/macos-finder-mounted.png` — macOS UTM VM Finder capture (`./scripts/capture-macos-hero-vm.sh`)
  - `website/public/gui/{light,dark}/linux-nautilus-mounted.png` — Ubuntu 24.04 Wayland Nautilus capture (`./scripts/test-wayland-headless.sh --docker --hero`)
  - `website/public/gui/{light,dark}/wasm-embed.png` — live headless Chromium Web Demo capture (`AfterTalkEmbed.wasm`)

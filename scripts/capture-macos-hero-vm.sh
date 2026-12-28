#!/usr/bin/env bash
#
# capture-macos-hero-vm.sh — Reproducible macOS Light & Dark 4-window hero composite
# capture script designed to run inside a dedicated macOS UTM VM (never touching a
# developer's daily-driver desktop).
#
# Usage (inside macOS 27 UTM VM at repo root):
#   ./scripts/capture-macos-hero-vm.sh [--skip-build] [--mount-path <mounted-volume-dir>]
#
# Produces pixel-aligned 2720x1530 (1360x765 @ 2x) Retina hero composites matching
# docs/screenshots/aftertalk-linux{,-dark}.png, plus standalone window-only Finder PNGs
# for the website documentation:
#   - docs/screenshots/aftertalk-action.png              (Light mode, focused Finder + sidebar)
#   - docs/screenshots/aftertalk-action-dark.png         (Dark mode, focused Finder + sidebar)
#   - website/public/gui/light/macos-finder-mounted.png  (Light standalone Finder window)
#   - website/public/gui/dark/macos-finder-mounted.png   (Dark standalone Finder window)
#
# Window layout (exact logical coordinates matching Ubuntu Wayland hero):
#   - Top-left:     AfterTalk             (14,   40), 644x444  [ACTIVE]
#   - Bottom-left:  Peers Activity        (14,  498), 644x360  [ACTIVE]
#   - Top-right:    Finder (PowerMac G4 HD) (673, 40), 673x320 [ACTIVE / FOCUSED, 204px sidebar]
#   - Bottom-right: PowerMac G4 — Control (673, 374), 673x579  [ACTIVE]

set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: capture-macos-hero-vm.sh must be run on macOS." >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKIP_BUILD=0
CUSTOM_MOUNT_PATH=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1; shift ;;
    --mount-path) CUSTOM_MOUNT_PATH="$2"; shift 2 ;;
    -h|--help) sed -n '3,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

WORK_DIR="$(mktemp -d /tmp/aftertalk-macos-hero.XXXXXX)"
ATTACHED_DEV=""
caffeinate -u -t 300 >/dev/null 2>&1 &
CAFF_PID=$!
ORIG_DARK="$(osascript -e 'tell application "System Events" to tell appearance preferences to get dark mode')"
ORIG_APP="$(osascript -e 'tell application "System Events" to get name of first application process whose frontmost is true' 2>/dev/null || true)"
ORIG_PLACES="$(defaults read com.apple.finder SidebarPlacesSectionDisclosedState 2>/dev/null || echo "__UNSET__")"
ORIG_TAGS="$(defaults read com.apple.finder SidebarTagsSctionDisclosedState 2>/dev/null || echo "__UNSET__")"
ORIG_FOLDERS_FIRST="$(defaults read com.apple.finder _FXSortFoldersFirst 2>/dev/null || echo "__UNSET__")"

cleanup() {
  kill "$CAFF_PID" >/dev/null 2>&1 || true
  osascript -e 'tell application "Finder" to close (every Finder window whose name is "PowerMac G4 HD")' >/dev/null 2>&1 || true
  if [[ -n "$ATTACHED_DEV" ]]; then
    hdiutil detach -force "$ATTACHED_DEV" >/dev/null 2>&1 || true
  fi
  if [[ "$ORIG_PLACES" == "__UNSET__" ]]; then
    defaults delete com.apple.finder SidebarPlacesSectionDisclosedState >/dev/null 2>&1 || true
  else
    defaults write com.apple.finder SidebarPlacesSectionDisclosedState -int "$ORIG_PLACES" >/dev/null 2>&1 || true
  fi
  if [[ "$ORIG_TAGS" == "__UNSET__" ]]; then
    defaults delete com.apple.finder SidebarTagsSctionDisclosedState >/dev/null 2>&1 || true
  else
    defaults write com.apple.finder SidebarTagsSctionDisclosedState -int "$ORIG_TAGS" >/dev/null 2>&1 || true
  fi
  if [[ "$ORIG_FOLDERS_FIRST" == "__UNSET__" ]]; then
    defaults delete com.apple.finder _FXSortFoldersFirst >/dev/null 2>&1 || true
  else
    defaults write com.apple.finder _FXSortFoldersFirst -int "$ORIG_FOLDERS_FIRST" >/dev/null 2>&1 || true
  fi
  killall Finder >/dev/null 2>&1 || true
  osascript -e "tell application \"System Events\" to tell appearance preferences to set dark mode to ${ORIG_DARK}" >/dev/null 2>&1 || true
  if [[ -n "$ORIG_APP" && "$ORIG_APP" != "Finder" ]]; then
    osascript -e "tell application \"${ORIG_APP}\" to activate" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

cd "$REPO_ROOT"

if [[ "$SKIP_BUILD" != "1" ]]; then
  echo "==> Building AfterTalkGUI..."
  rm -f .build/out/Products/Debug/AfterTalkGUI .build/debug/AfterTalkGUI
  swift build --product AfterTalkGUI >"$WORK_DIR/build.log" 2>&1 || {
    echo "Build failed:" >&2
    tail -n 30 "$WORK_DIR/build.log" >&2
    exit 1
  }
fi

GUI_BIN="$REPO_ROOT/.build/debug/AfterTalkGUI"
if [[ ! -x "$GUI_BIN" ]]; then
  echo "Error: AfterTalkGUI binary not found at $GUI_BIN" >&2
  exit 1
fi

echo "==> Capturing AfterTalkGUI Platinum windows headlessly via offscreen Metal (Light & Dark)..."
mkdir -p "$WORK_DIR/mac-light" "$WORK_DIR/mac-dark" "$WORK_DIR/home-light" "$WORK_DIR/home-dark"
HOME="$WORK_DIR/home-light" \
AFTERTALK_NO_TELEMETRY=1 \
AFTERTALK_FORCE_ACTIVE=1 \
AFTERTALK_CAPTURE_DIR="$WORK_DIR/mac-light" \
AFTERTALK_ALIGNED_HERO=1 \
AFTERTALK_APPEARANCE=light \
  "$GUI_BIN" >"$WORK_DIR/gui-light.log" 2>&1

HOME="$WORK_DIR/home-dark" \
AFTERTALK_NO_TELEMETRY=1 \
AFTERTALK_FORCE_ACTIVE=1 \
AFTERTALK_CAPTURE_DIR="$WORK_DIR/mac-dark" \
AFTERTALK_ALIGNED_HERO=1 \
AFTERTALK_APPEARANCE=dark \
  "$GUI_BIN" >"$WORK_DIR/gui-dark.log" 2>&1

# Mount a real local HFS+ disk image volume named "PowerMac G4 HD" (unless --mount-path
# points to an already-mounted FSKit / AFP volume) so Finder's sidebar clearly contrasts
# local "Macintosh HD" above and remote "PowerMac G4 HD" with an eject icon below.
if [[ -n "$CUSTOM_MOUNT_PATH" ]]; then
  STAGE_DIR="$CUSTOM_MOUNT_PATH"
  echo "==> Using existing mounted volume at $STAGE_DIR"
else
  echo "==> Creating and attaching temporary HFS+ volume 'PowerMac G4 HD'..."
  DMG_PATH="$WORK_DIR/PowerMacG4HD.dmg"
  hdiutil create -size 32m -fs HFS+ -volname "PowerMac G4 HD" "$DMG_PATH" >/dev/null
  ATTACH_PLIST="$WORK_DIR/attach.plist"
  hdiutil attach -readwrite -plist "$DMG_PATH" >"$ATTACH_PLIST"
  IFS=$'\t' read -r ATTACHED_DEV STAGE_DIR < <(python3 - "$ATTACH_PLIST" <<'PY'
import plistlib, sys
data = plistlib.load(open(sys.argv[1], "rb"))
dev = ""
mp = ""
for ent in data.get("system-entities", []):
    if ent.get("mount-point"):
        mp = ent["mount-point"]
    if ent.get("dev-entry") and not dev:
        dev = ent["dev-entry"]
print(f"{dev}\t{mp}")
PY
)
  if [[ -z "$STAGE_DIR" || ! -d "$STAGE_DIR" ]]; then
    echo "Error: failed to attach temporary PowerMac G4 HD disk image" >&2
    exit 1
  fi
  echo "==> Attached $ATTACHED_DEV at $STAGE_DIR"

  echo "==> Populating PowerMac G4 HD volume with authentic Classic Mac items..."
  swift - "$STAGE_DIR" <<'SWIFT'
import AppKit
import Foundation
import UniformTypeIdentifiers

let stageRoot = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let fm = FileManager.default

for folder in ["Applications (Mac OS 9)", "Documents", "System Folder", "Utilities"] {
    try fm.createDirectory(at: stageRoot.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
}

func writeFile(_ name: String, data: Data, typeCode: String, creatorCode: String, icon: NSImage) throws {
    let url = stageRoot.appendingPathComponent(name)
    try data.write(to: url)
    var finderInfo = Data(count: 32)
    let tBytes = Array(typeCode.utf8.prefix(4))
    let cBytes = Array(creatorCode.utf8.prefix(4))
    for i in 0..<4 {
        finderInfo[i] = tBytes[i]
        finderInfo[4 + i] = cBytes[i]
    }
    _ = finderInfo.withUnsafeBytes { raw in
        setxattr(url.path, "com.apple.FinderInfo", raw.baseAddress, raw.count, 0, 0)
    }
    NSWorkspace.shared.setIcon(icon, forFile: url.path, options: [])
}

let readmeData = Data("QuickTime 4.1.2 for Mac OS 9\n\nWelcome to QuickTime.\n".utf8)
var movData = Data()
movData.append(contentsOf: [0x00, 0x00, 0x00, 0x14])
movData.append(contentsOf: "ftypqt  ".utf8)
movData.append(contentsOf: [0x20, 0x05, 0x03, 0x00])
movData.append(contentsOf: "qt  ".utf8)
movData.append(contentsOf: [0x00, 0x00, 0x00, 0x08])
movData.append(contentsOf: "moov".utf8)
let appStub = Data("Joy!peffpwpc".utf8)

let appIcon = NSImage(contentsOfFile: "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericApplicationIcon.icns")
    ?? NSWorkspace.shared.icon(for: .applicationBundle)
let textIcon = NSWorkspace.shared.icon(for: .plainText)
let movIcon = NSWorkspace.shared.icon(for: .quickTimeMovie)

try writeFile("Disk Copy", data: appStub, typeCode: "APPL", creatorCode: "dCpy", icon: appIcon)
try writeFile("QuickTime READ ME", data: readmeData, typeCode: "TEXT", creatorCode: "ttxt", icon: textIcon)
try writeFile("Sample Movie", data: movData, typeCode: "MooV", creatorCode: "TVOD", icon: movIcon)
try writeFile("SimpleText", data: appStub, typeCode: "APPL", creatorCode: "ttxt", icon: appIcon)
SWIFT

  # Write a clean spec-compliant .DS_Store with icvp (gridSpacing=58, iconSize=48, textSize=11,
  # arrangeBy=name) so Finder natively lays out a symmetric 4x2 grid with equal left/right margins
  # and wraps "Applications (Mac OS 9)" / "QuickTime READ ME" cleanly onto 2 lines.
  python3 - "$STAGE_DIR/.DS_Store" <<'PY'
import plistlib, struct, sys

icvp_blob = plistlib.dumps({
    "arrangeBy": "name",
    "backgroundColorBlue": 1.0,
    "backgroundColorGreen": 1.0,
    "backgroundColorRed": 1.0,
    "backgroundType": 0,
    "gridOffsetX": 0.0,
    "gridOffsetY": 0.0,
    "gridSpacing": 58.0,
    "iconSize": 48.0,
    "labelOnBottom": True,
    "showIconPreview": True,
    "showItemInfo": False,
    "textSize": 11.0,
    "viewOptionsVersion": 1,
}, fmt=plistlib.FMT_BINARY)
record = struct.pack(">I", 1) + ".".encode("utf-16-be") + b"icvp" + b"blob" + struct.pack(">I", len(icvp_blob)) + icvp_blob
node_block = bytearray(4096)
node_hdr = struct.pack(">II", 0, 1) + record
node_block[:len(node_hdr)] = node_hdr
dsdb_block = struct.pack(">IIIII", 2, 0, 1, 1, 4096).ljust(32, b"\x00")
addrs = [0x0800 | 11, 0x0020 | 5, 0x1000 | 12]
root = bytearray(2048)
struct.pack_into(">II", root, 0, len(addrs), 0)
for idx, a in enumerate(addrs):
    struct.pack_into(">I", root, 8 + idx * 4, a)
pos = 8 + 256 * 4
struct.pack_into(">I", root, pos, 1); pos += 4
root[pos] = 4; pos += 1
root[pos:pos+4] = b"DSDB"; pos += 4
struct.pack_into(">I", root, pos, 1); pos += 4
free_by_exp = {6: [0x0040], 7: [0x0080], 8: [0x0100], 9: [0x0200], 10: [0x0400]}
for exp in range(32):
    fl = free_by_exp.get(exp, [])
    struct.pack_into(">I", root, pos, len(fl)); pos += 4
    for off in fl:
        struct.pack_into(">I", root, pos, off); pos += 4
buf = bytearray(4 + 0x2000)
struct.pack_into(">I", buf, 0, 1)
struct.pack_into(">4sIII", buf, 4, b"Bud1", 0x0800, 2048, 0x0800)
buf[4 + 0x0020 : 4 + 0x0020 + 32] = dsdb_block
buf[4 + 0x0800 : 4 + 0x0800 + 2048] = root
buf[4 + 0x1000 : 4 + 0x1000 + 4096] = node_block
with open(sys.argv[1], "wb") as f:
    f.write(buf)
PY

  defaults write com.apple.finder _FXSortFoldersFirst -bool true
  defaults write com.apple.finder SidebarPlacesSectionDisclosedState -bool false
  defaults write com.apple.finder SidebarDevicesSectionDisclosedState -bool true
  defaults write com.apple.finder SidebarTagsSctionDisclosedState -bool false
  defaults write com.apple.finder SidebarWidth2 -int 204
  killall Finder >/dev/null 2>&1 || true
  sleep 1.5
fi

find_finder_wid() {
  swift -e '
import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list {
    let layer = w[kCGWindowLayer as String] as? Int ?? -1
    let owner = w[kCGWindowOwnerName as String] as? String ?? ""
    let name = w[kCGWindowName as String] as? String ?? ""
    let wid = w[kCGWindowNumber as String] as? Int ?? 0
    if layer == 0 && owner == "Finder" && name == "PowerMac G4 HD" && wid > 0 {
        print(wid)
        break
    }
}
'
}

capture_focused_finder() {
  local mode="$1"
  local out_png="$2"
  local dark_bool="false"
  [[ "$mode" == "dark" ]] && dark_bool="true"

  echo "==> Capturing focused native macOS Finder (${mode})..."
  osascript -e "tell application \"System Events\" to tell appearance preferences to set dark mode to ${dark_bool}"
  sleep 0.5

  osascript - "$STAGE_DIR" <<'APPLESCRIPT'
on run argv
    set stagePath to item 1 of argv
    tell application "Finder"
        set stageFolder to POSIX file stagePath as alias
        set w to make new Finder window to stageFolder
        set current view of w to icon view
        set toolbar visible of w to true
        set statusbar visible of w to true
        set pathbar visible of w to false
        -- Keep Finder's sidebar visible (204px) so "PowerMac G4 HD" appears unclipped under
        -- Locations with an eject icon, contrasting cleanly with local "Macintosh HD" above.
        -- Icon view spacing & native 2-line wrapping come from .DS_Store icvp (gridSpacing=58,
        -- iconSize=48, textSize=11, arrangeBy=name) paired with _FXSortFoldersFirst=true.
        set sidebar width of w to 204
        set bounds of w to {200, 120, 873, 440}
        set selection to {}
        set index of w to 1
        activate
    end tell
end run
APPLESCRIPT

  sleep 0.7
  local wid
  wid="$(osascript -e 'tell application "Finder" to get id of front Finder window' 2>/dev/null | tr -d '\r\n')"
  if [[ -z "$wid" ]]; then
    wid="$(find_finder_wid)"
  fi
  if [[ -z "$wid" ]]; then
    echo "Error: could not locate active Finder window for PowerMac G4 HD" >&2
    exit 1
  fi
  screencapture -l "$wid" -o -x "$out_png"
  osascript -e 'tell application "Finder" to close (every Finder window whose name is "PowerMac G4 HD")' >/dev/null 2>&1 || true
}

capture_focused_finder light "$WORK_DIR/finder-light.png"
capture_focused_finder dark "$WORK_DIR/finder-dark.png"

mkdir -p "$REPO_ROOT/website/public/gui/light" "$REPO_ROOT/website/public/gui/dark"
cp "$WORK_DIR/finder-light.png" "$REPO_ROOT/website/public/gui/light/macos-finder-mounted.png"
cp "$WORK_DIR/finder-dark.png" "$REPO_ROOT/website/public/gui/dark/macos-finder-mounted.png"
echo "==> Saved standalone Finder windows to website/public/gui/{light,dark}/macos-finder-mounted.png"

echo "==> Compositing docs/screenshots/aftertalk-action{,-dark}.png (2720x1530)..."
swift - "$WORK_DIR" "$REPO_ROOT" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let workDir = CommandLine.arguments[1]
let repoRoot = CommandLine.arguments[2]

func loadImage(_ path: String, index: Int = 0) -> CGImage {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, index, nil) else {
        fatalError("Failed to load image: \(path) [\(index)]")
    }
    return img
}

func savePNG(_ img: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("Failed to create PNG destination: \(path)")
    }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else {
        fatalError("Failed to write PNG: \(path)")
    }
}

func cropWindowSnapshot(_ img: CGImage, padPx: Int = 56) -> CGImage {
    let rect = CGRect(x: padPx, y: padPx, width: img.width - padPx * 2, height: img.height - padPx * 2)
    return img.cropping(to: rect)!
}

func composite(mode: String, outPath: String) {
    let W = 2720
    let H = 1530
    let cs = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: cs, bitmapInfo: bitmapInfo.rawValue)!
    ctx.interpolationQuality = .high

    let wallIdx = (mode == "dark") ? 1 : 0
    let rawWall = loadImage("/System/Library/Desktop Pictures/Sonoma.heic", index: wallIdx)
    let scale = max(CGFloat(W) / CGFloat(rawWall.width), CGFloat(H) / CGFloat(rawWall.height))
    let drawW = CGFloat(rawWall.width) * scale
    let drawH = CGFloat(rawWall.height) * scale
    ctx.draw(rawWall, in: CGRect(x: (CGFloat(W) - drawW) / 2.0, y: (CGFloat(H) - drawH) / 2.0, width: drawW, height: drawH))

    let menuSource = loadImage("\(repoRoot)/docs/screenshots/aftertalk-action\(mode == "dark" ? "-dark" : "").png")
    if let menuBar = menuSource.cropping(to: CGRect(x: 0, y: 0, width: W, height: 52)) {
        ctx.draw(menuBar, in: CGRect(x: 0, y: H - 52, width: W, height: 52))
    }

    let shotDir = "\(workDir)/mac-\(mode)"
    let aftertalkImg = cropWindowSnapshot(loadImage("\(shotDir)/aligned-aftertalk.png"))
    let peersImg = cropWindowSnapshot(loadImage("\(shotDir)/aligned-peers.png"))
    let remoteImg = cropWindowSnapshot(loadImage("\(shotDir)/aligned-remote.png"))
    let finderImg = loadImage("\(workDir)/finder-\(mode).png")

    func drawWin(_ img: CGImage, xLogical: CGFloat, yLogical: CGFloat, shadowAlpha: CGFloat = 0.42, shadowBlur: CGFloat = 24, shadowOffsetY: CGFloat = -10) {
        let pxX = xLogical * 2.0
        let pxW = CGFloat(img.width)
        let pxH = CGFloat(img.height)
        let pxY = CGFloat(H) - (yLogical * 2.0) - pxH
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: shadowOffsetY), blur: shadowBlur, color: CGColor(red: 0, green: 0, blue: 0, alpha: shadowAlpha))
        ctx.draw(img, in: CGRect(x: pxX, y: pxY, width: pxW, height: pxH))
        ctx.restoreGState()
    }

    drawWin(peersImg, xLogical: 14, yLogical: 498)
    drawWin(remoteImg, xLogical: 673, yLogical: 374)
    drawWin(aftertalkImg, xLogical: 14, yLogical: 40, shadowAlpha: 0.44, shadowBlur: 26, shadowOffsetY: -10)
    drawWin(finderImg, xLogical: 673, yLogical: 40, shadowAlpha: 0.48, shadowBlur: 32, shadowOffsetY: -14)

    savePNG(ctx.makeImage()!, to: outPath)
    print("Wrote \(outPath)")
}

composite(mode: "light", outPath: "\(repoRoot)/docs/screenshots/aftertalk-action.png")
composite(mode: "dark", outPath: "\(repoRoot)/docs/screenshots/aftertalk-action-dark.png")
SWIFT

echo "==> Done! Updated docs/screenshots/aftertalk-action{,-dark}.png and website/public/gui/{light,dark}/macos-finder-mounted.png"

#!/usr/bin/env bash
#
# package-macos.sh — Build, inside-out Developer ID sign, package into a .dmg,
# notarize, staple, and Gatekeeper-verify AfterTalk for macOS.
#
# Usage:
#   ./scripts/package-macos.sh [options]
#
# Options:
#   --version <ver>           Release version (e.g. 1.0.0 or v1.0.0; default: git tag or 1.0.0)
#   --build-number <num>      CFBundleVersion build number (default: GITHUB_RUN_NUMBER or 1)
#   --arch <arch>             Target arch: arm64, x86_64, or universal (default: host arch)
#   --out-dir <dir>           Output directory for .dmg and checksums (default: dist)
#   --derived-data-dir <dir>  Optional persistent Xcode DerivedData path (or AFTERTALK_DERIVED_DATA_DIR)
#   --team-id <id>            Apple Team ID for entitlements substitution (default: APPLE_TEAM_ID or ZJ9GEQ36AH)
#   --sign-identity <id>      Developer ID Application certificate identity (or MACOS_SIGN_IDENTITY)
#   --keychain <path>         Optional keychain path to pass to codesign
#   --notary-key <path>       Path to App Store Connect API .p8 private key (or APPLE_NOTARY_KEY_PATH)
#   --notary-key-id <id>      App Store Connect API Key ID (or APPLE_NOTARY_KEY_ID)
#   --notary-issuer-id <id>   App Store Connect Issuer ID (or APPLE_NOTARY_ISSUER_ID)
#   --notary-profile <name>   Alternative notarytool keychain profile (or APPLE_NOTARY_PROFILE)
#   --sparkle-public-key <k>  Base64 Sparkle 2 EdDSA public key stamped into SUPublicEDKey (or SPARKLE_PUBLIC_ED_KEY)
#   --dsym-dir <dir>          Optional output directory to copy .dSYM bundles for symbolication
#   --sentry-dsn <dsn>        Optional Sentry/GlitchTip DSN to embed into Info.plist (or AFTERTALK_SENTRY_DSN)
#   --unsigned                Build and create an unsigned .dmg (local dev / CI dry-run without certs)
#   --skip-notarize           Sign with Developer ID but skip Apple notarization & stapling
#   --dry-run                 Validate configuration and render entitlements without building or signing
#   --help                    Show this help message
#
# Signing order (strictly inside-out; never `codesign --deep` so nested entitlements stay intact):
#   1. Nested frameworks/dylibs (if any)
#   2. AfterTalk.app/Contents/Extensions/AfterTalkFS.appex  (AfterTalkFS.entitlements, Hardened Runtime)
#   3. AfterTalk.app/Contents/MacOS/AfterTalkHelper         (AfterTalkHelper.entitlements, Hardened Runtime)
#   4. AfterTalk.app/Contents/MacOS/aft                     (Hardened Runtime)
#   5. AfterTalk.app/Contents/MacOS/AfterTalkGUI            (if distinct from AfterTalk, Hardened Runtime)
#   6. AfterTalk.app                                        (AfterTalk.entitlements, Hardened Runtime)
#   7. AfterTalk-<version>-macOS.dmg                        (Developer ID + secure timestamp)

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=""
BUILD_NUMBER="${GITHUB_RUN_NUMBER:-1}"
ARCH="$(uname -m)"
OUT_DIR="${ROOT_DIR}/dist"
DERIVED_DATA_DIR="${AFTERTALK_DERIVED_DATA_DIR:-}"
TEAM_ID="${APPLE_TEAM_ID:-ZJ9GEQ36AH}"
SIGN_IDENTITY="${MACOS_SIGN_IDENTITY:-}"
KEYCHAIN_PATH="${MACOS_KEYCHAIN_PATH:-}"
NOTARY_KEY_PATH="${APPLE_NOTARY_KEY_PATH:-}"
NOTARY_KEY_ID="${APPLE_NOTARY_KEY_ID:-}"
NOTARY_ISSUER_ID="${APPLE_NOTARY_ISSUER_ID:-}"
NOTARY_PROFILE="${APPLE_NOTARY_PROFILE:-}"
SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY:-}"
DSYM_DIR=""
SENTRY_DSN="${AFTERTALK_SENTRY_DSN:-}"
UNSIGNED=0
SKIP_NOTARIZE=0
DRY_RUN=0

usage() {
  sed -n '3,37p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      VERSION="$2"
      shift 2
      ;;
    --build-number)
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --arch)
      ARCH="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --derived-data-dir)
      DERIVED_DATA_DIR="$2"
      shift 2
      ;;
    --team-id)
      TEAM_ID="$2"
      shift 2
      ;;
    --sign-identity)
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    --keychain)
      KEYCHAIN_PATH="$2"
      shift 2
      ;;
    --notary-key)
      NOTARY_KEY_PATH="$2"
      shift 2
      ;;
    --notary-key-id)
      NOTARY_KEY_ID="$2"
      shift 2
      ;;
    --notary-issuer-id)
      NOTARY_ISSUER_ID="$2"
      shift 2
      ;;
    --notary-profile)
      NOTARY_PROFILE="$2"
      shift 2
      ;;
    --sparkle-public-key)
      SPARKLE_PUBLIC_ED_KEY="$2"
      shift 2
      ;;
    --dsym-dir)
      DSYM_DIR="$2"
      shift 2
      ;;
    --sentry-dsn)
      SENTRY_DSN="$2"
      shift 2
      ;;
    --unsigned)
      UNSIGNED=1
      shift
      ;;
    --skip-notarize)
      SKIP_NOTARIZE=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$VERSION" ]]; then
  if git -C "$ROOT_DIR" describe --tags --exact-match >/dev/null 2>&1; then
    VERSION="$(git -C "$ROOT_DIR" describe --tags --exact-match)"
  else
    VERSION="1.0.0"
  fi
fi
VERSION="${VERSION#v}"

case "$ARCH" in
  arm64|aarch64)
    ARCH="arm64"
    XCODE_ARCHS="arm64"
    SWIFT_ARCHS=("arm64")
    ;;
  x86_64|amd64)
    ARCH="x86_64"
    XCODE_ARCHS="x86_64"
    SWIFT_ARCHS=("x86_64")
    ;;
  universal)
    XCODE_ARCHS="arm64 x86_64"
    SWIFT_ARCHS=("arm64" "x86_64")
    ;;
  *)
    echo "Error: Unsupported macOS architecture '${ARCH}' (expected arm64, x86_64, or universal)." >&2
    exit 2
    ;;
esac

# Normalize CFBundleShortVersionString to numeric major.minor.patch when version has a pre-release suffix.
BUNDLE_SHORT_VERSION="${VERSION%%-*}"
if [[ ! "$BUNDLE_SHORT_VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  BUNDLE_SHORT_VERSION="1.0.0"
fi

# Entitlements source files (source of truth from project.yml Release configs)
APP_ENTITLEMENTS_SRC="${ROOT_DIR}/Sources/AfterTalkGUI/AfterTalk.entitlements"
FS_ENTITLEMENTS_SRC="${ROOT_DIR}/Sources/AfterTalkFS/AfterTalkFS.entitlements"
HELPER_ENTITLEMENTS_SRC="${ROOT_DIR}/Sources/AfterTalkHelper/AfterTalkHelper.entitlements"

for ent in "$APP_ENTITLEMENTS_SRC" "$FS_ENTITLEMENTS_SRC" "$HELPER_ENTITLEMENTS_SRC"; do
  if [[ ! -f "$ent" ]]; then
    echo "Error: Required entitlements file missing: $ent" >&2
    exit 1
  fi
done

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aftertalk-macos-pkg.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# Render entitlements plists with $(TeamIdentifierPrefix) and $(AppIdentifierPrefix)
# expanded to "${TEAM_ID}." so manual codesign preserves App Groups, Keychain Access Groups,
# and com.apple.developer.fskit.fsmodule exactly as Xcode would.
render_entitlements() {
  local src="$1"
  local dst="$2"
  local prefix="${TEAM_ID}."
  sed \
    -e "s/\$(TeamIdentifierPrefix)/${prefix}/g" \
    -e "s/\$(AppIdentifierPrefix)/${prefix}/g" \
    "$src" > "$dst"
}

APP_ENTITLEMENTS="${WORK_DIR}/AfterTalk.entitlements"
FS_ENTITLEMENTS="${WORK_DIR}/AfterTalkFS.entitlements"
HELPER_ENTITLEMENTS="${WORK_DIR}/AfterTalkHelper.entitlements"

render_entitlements "$APP_ENTITLEMENTS_SRC" "$APP_ENTITLEMENTS"
render_entitlements "$FS_ENTITLEMENTS_SRC" "$FS_ENTITLEMENTS"
render_entitlements "$HELPER_ENTITLEMENTS_SRC" "$HELPER_ENTITLEMENTS"

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
DMG_NAME="AfterTalk-${VERSION}-macOS.dmg"
DMG_PATH="${OUT_DIR}/${DMG_NAME}"

if [[ "$DRY_RUN" == "1" ]]; then
  echo "==> [dry-run] macOS Release Packaging Plan"
  echo "  Version:          ${VERSION} (CFBundleShortVersionString=${BUNDLE_SHORT_VERSION}, CFBundleVersion=${BUILD_NUMBER})"
  echo "  Architecture:     ${ARCH} (xcodebuild ARCHS='${XCODE_ARCHS}')"
  echo "  Team ID:          ${TEAM_ID}"
  echo "  DerivedData:      ${DERIVED_DATA_DIR:-<temp>/DerivedData}"
  echo "  Unsigned mode:    ${UNSIGNED}"
  echo "  Skip notarize:    ${SKIP_NOTARIZE}"
  echo "  Output DMG:       ${DMG_PATH}"
  echo "  Rendered entitlements verified:"
  for ent in "$APP_ENTITLEMENTS" "$FS_ENTITLEMENTS" "$HELPER_ENTITLEMENTS"; do
    if grep -q '\$(' "$ent"; then
      echo "Error: Unexpanded variable remaining in rendered entitlements: $ent" >&2
      exit 1
    fi
    echo "    OK: $(basename "$ent")"
  done
  exit 0
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: scripts/package-macos.sh must run on macOS (unless --dry-run is specified)." >&2
  exit 1
fi

for cmd in xcodegen xcodebuild swift hdiutil codesign /usr/libexec/PlistBuddy; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required macOS tool not found: $cmd" >&2
    exit 1
  fi
done

if [[ "$UNSIGNED" == "0" ]]; then
  if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "Error: --sign-identity (or MACOS_SIGN_IDENTITY) is required unless --unsigned is set." >&2
    exit 1
  fi
  if [[ "$SKIP_NOTARIZE" == "0" ]]; then
    has_api_key=0
    if [[ -n "$NOTARY_KEY_PATH" && -n "$NOTARY_KEY_ID" && -n "$NOTARY_ISSUER_ID" ]]; then
      has_api_key=1
    fi
    if [[ "$has_api_key" == "0" && -z "$NOTARY_PROFILE" ]]; then
      echo "Error: Notarization requires App Store Connect API credentials (--notary-key, --notary-key-id, --notary-issuer-id) or --notary-profile (or pass --skip-notarize / --unsigned)." >&2
      exit 1
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 1. Generate AfterTalk.xcodeproj from project.yml (never committed)
# ---------------------------------------------------------------------------
echo "==> Generating AfterTalk.xcodeproj with xcodegen..."
(cd "$ROOT_DIR" && xcodegen generate)

# ---------------------------------------------------------------------------
# 2. Build Release AfterTalk.app (includes Platinum GUI, AfterTalkFS.appex, AfterTalkHelper)
# ---------------------------------------------------------------------------
if [[ -n "$DERIVED_DATA_DIR" ]]; then
  mkdir -p "$DERIVED_DATA_DIR"
  DERIVED_DATA="$(cd "$DERIVED_DATA_DIR" && pwd)"
  # Clear prior Release products, .dSYMs, and build logs so stale artifacts from
  # earlier versions never leak, while preserving SourcePackages and
  # Build/Intermediates.noindex for fast incremental builds.
  rm -rf "${DERIVED_DATA}/Build/Products/Release" "${DERIVED_DATA}/Logs"
else
  DERIVED_DATA="${WORK_DIR}/DerivedData"
fi
echo "==> Building Release AfterTalk.app (ARCHS='${XCODE_ARCHS}', DerivedData='${DERIVED_DATA}')..."
xcodebuild \
  -project "${ROOT_DIR}/AfterTalk.xcodeproj" \
  -scheme AfterTalk \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  -skipMacroValidation \
  -skipPackagePluginValidation \
  ARCHS="${XCODE_ARCHS}" \
  ONLY_ACTIVE_ARCH=NO \
  DEVELOPMENT_TEAM="${TEAM_ID}" \
  MARKETING_VERSION="${BUNDLE_SHORT_VERSION}" \
  CURRENT_PROJECT_VERSION="${BUILD_NUMBER}" \
  SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY}" \
  DEBUG_INFORMATION_FORMAT=dwarf-with-dsym \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  build

BUILT_APP="${DERIVED_DATA}/Build/Products/Release/AfterTalk.app"
if [[ ! -d "$BUILT_APP" ]]; then
  echo "Error: Built AfterTalk.app not found at ${BUILT_APP}" >&2
  exit 1
fi

if [[ -n "$DSYM_DIR" ]]; then
  mkdir -p "$DSYM_DIR"
  DSYM_DIR="$(cd "$DSYM_DIR" && pwd)"
  echo "==> Collecting macOS .dSYM bundles into ${DSYM_DIR}..."
  while IFS= read -r -d '' dsym; do
    ditto "$dsym" "${DSYM_DIR}/$(basename "$dsym")"
  done < <(find "${DERIVED_DATA}/Build/Products/Release" -maxdepth 2 -name '*.dSYM' -print0)
fi

# ---------------------------------------------------------------------------
# 3. Build Release CLI (`aft`) via SwiftPM
# ---------------------------------------------------------------------------
echo "==> Building Release CLI (aft) for ${ARCH}..."
AFT_BIN="${WORK_DIR}/aft"
if [[ "${#SWIFT_ARCHS[@]}" -eq 1 ]]; then
  target_arch="${SWIFT_ARCHS[0]}"
  (cd "$ROOT_DIR" && swift build -c release --arch "$target_arch" --product aft)
  bin_dir="$(cd "$ROOT_DIR" && swift build -c release --arch "$target_arch" --show-bin-path)"
  cp "${bin_dir}/aft" "$AFT_BIN"
else
  lipo_inputs=()
  for target_arch in "${SWIFT_ARCHS[@]}"; do
    (cd "$ROOT_DIR" && swift build -c release --arch "$target_arch" --product aft)
    bin_dir="$(cd "$ROOT_DIR" && swift build -c release --arch "$target_arch" --show-bin-path)"
    # Stage each slice immediately so build systems sharing a single Release output
    # path (such as Swift 6.4's Swift Build) do not overwrite the prior arch before lipo.
    arch_bin="${WORK_DIR}/aft-${target_arch}"
    cp "${bin_dir}/aft" "$arch_bin"
    lipo_inputs+=("$arch_bin")
  done
  lipo -create "${lipo_inputs[@]}" -output "$AFT_BIN"
fi
chmod 755 "$AFT_BIN"

if [[ -n "$DSYM_DIR" ]] && command -v dsymutil >/dev/null 2>&1; then
  dsymutil "$AFT_BIN" -o "${DSYM_DIR}/aft.dSYM" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# 4. Stage AfterTalk.app and bundle `aft` CLI inside Contents/MacOS/
# ---------------------------------------------------------------------------
STAGE_APP="${WORK_DIR}/stage/AfterTalk.app"
mkdir -p "${WORK_DIR}/stage"
ditto "$BUILT_APP" "$STAGE_APP"
cp "$AFT_BIN" "${STAGE_APP}/Contents/MacOS/aft"
chmod 755 "${STAGE_APP}/Contents/MacOS/aft"

# Stamp consistent release version metadata on AfterTalk.app and AfterTalkFS.appex
stamp_plist_version() {
  local plist="$1"
  if [[ -f "$plist" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${BUNDLE_SHORT_VERSION}" "$plist" 2>/dev/null \
      || /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string ${BUNDLE_SHORT_VERSION}" "$plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER}" "$plist" 2>/dev/null \
      || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string ${BUILD_NUMBER}" "$plist"
    if [[ -n "$SENTRY_DSN" ]]; then
      /usr/libexec/PlistBuddy -c "Set :AfterTalkSentryDSN ${SENTRY_DSN}" "$plist" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Add :AfterTalkSentryDSN string ${SENTRY_DSN}" "$plist"
    fi
  fi
}
stamp_plist_version "${STAGE_APP}/Contents/Info.plist"
if [[ -n "$SPARKLE_PUBLIC_ED_KEY" ]]; then
  /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey ${SPARKLE_PUBLIC_ED_KEY}" "${STAGE_APP}/Contents/Info.plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string ${SPARKLE_PUBLIC_ED_KEY}" "${STAGE_APP}/Contents/Info.plist"
fi
stamp_plist_version "${STAGE_APP}/Contents/Extensions/AfterTalkFS.appex/Contents/Info.plist"

# Verify expected embedded components exist
for required in \
  "${STAGE_APP}/Contents/MacOS/AfterTalk" \
  "${STAGE_APP}/Contents/MacOS/AfterTalkHelper" \
  "${STAGE_APP}/Contents/MacOS/aft" \
  "${STAGE_APP}/Contents/Extensions/AfterTalkFS.appex"; do
  if [[ ! -e "$required" ]]; then
    echo "Error: Expected bundle component missing: ${required}" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------------------
# 5. Inside-out Developer ID Code Signing (Hardened Runtime + Secure Timestamps)
# ---------------------------------------------------------------------------
codesign_bin() {
  local target="$1"
  local entitlements="${2:-}"
  local args=(--force --options runtime --timestamp --sign "$SIGN_IDENTITY")
  if [[ -n "$KEYCHAIN_PATH" ]]; then
    args+=(--keychain "$KEYCHAIN_PATH")
  fi
  if [[ -n "$entitlements" ]]; then
    args+=(--entitlements "$entitlements")
  fi
  echo "  Signing: ${target#"${WORK_DIR}/stage/"}"
  codesign "${args[@]}" "$target"
}

if [[ "$UNSIGNED" == "0" ]]; then
  echo "==> Signing AfterTalk.app inside-out with Developer ID (${SIGN_IDENTITY})..."

  # 5a. Any embedded frameworks/dylibs first, signing Sparkle 2's nested XPCServices,
  #     Autoupdate binary, and Updater.app strictly inside-out before Sparkle.framework.
  if [[ -d "${STAGE_APP}/Contents/Frameworks" ]]; then
    while IFS= read -r -d '' nested; do
      codesign_bin "$nested"
    done < <(find "${STAGE_APP}/Contents/Frameworks" -type d \( -name '*.xpc' -o -name '*.app' \) -print0)
    while IFS= read -r -d '' helper_bin; do
      codesign_bin "$helper_bin"
    done < <(find "${STAGE_APP}/Contents/Frameworks" -type f -name 'Autoupdate' -print0)
    while IFS= read -r -d '' fw; do
      codesign_bin "$fw"
    done < <(find "${STAGE_APP}/Contents/Frameworks" -maxdepth 2 \( -name '*.dylib' -o -name '*.framework' \) -print0)
  fi

  # 5b. FSKit Extension (ExtensionKit) — MUST preserve com.apple.developer.fskit.fsmodule & sandbox entitlements
  codesign_bin "${STAGE_APP}/Contents/Extensions/AfterTalkFS.appex" "$FS_ENTITLEMENTS"

  # 5c. Privileged XPC Helper daemon
  codesign_bin "${STAGE_APP}/Contents/MacOS/AfterTalkHelper" "$HELPER_ENTITLEMENTS"

  # 5d. Bundled CLI executable (`aft`) and distinct `AfterTalkGUI` binary if present
  codesign_bin "${STAGE_APP}/Contents/MacOS/aft"
  if [[ -f "${STAGE_APP}/Contents/MacOS/AfterTalkGUI" ]]; then
    codesign_bin "${STAGE_APP}/Contents/MacOS/AfterTalkGUI"
  fi

  # 5e. Outer AfterTalk.app bundle last (NEVER --deep)
  codesign_bin "$STAGE_APP" "$APP_ENTITLEMENTS"

  echo "==> Verifying strict code signature and FSKit entitlements..."
  codesign --verify --deep --strict --verbose=2 "$STAGE_APP"
  codesign --display --entitlements - "${STAGE_APP}/Contents/Extensions/AfterTalkFS.appex" \
    | grep -q "com.apple.developer.fskit.fsmodule"
else
  echo "==> Skipping Developer ID signing (--unsigned mode)."
fi

# ---------------------------------------------------------------------------
# 6. Package into a clean versioned .dmg with /Applications symlink
# ---------------------------------------------------------------------------
DMG_STAGE="${WORK_DIR}/dmg-root"
mkdir -p "$DMG_STAGE"
ditto "$STAGE_APP" "${DMG_STAGE}/AfterTalk.app"
ln -s /Applications "${DMG_STAGE}/Applications"

echo "==> Creating disk image ${DMG_NAME}..."
rm -f "$DMG_PATH"
hdiutil create \
  -volname "AfterTalk ${VERSION}" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

# ---------------------------------------------------------------------------
# 7. Sign, Notarize, Staple, and Gatekeeper-verify the .dmg
# ---------------------------------------------------------------------------
if [[ "$UNSIGNED" == "0" ]]; then
  echo "==> Signing ${DMG_NAME}..."
  dmg_sign_args=(--force --timestamp --sign "$SIGN_IDENTITY")
  if [[ -n "$KEYCHAIN_PATH" ]]; then
    dmg_sign_args+=(--keychain "$KEYCHAIN_PATH")
  fi
  codesign "${dmg_sign_args[@]}" "$DMG_PATH"
  codesign --verify --verbose=2 "$DMG_PATH"

  if [[ "$SKIP_NOTARIZE" == "0" ]]; then
    echo "==> Submitting ${DMG_NAME} to Apple Notary Service..."
    notary_args=()
    if [[ -n "$NOTARY_KEY_PATH" && -n "$NOTARY_KEY_ID" && -n "$NOTARY_ISSUER_ID" ]]; then
      notary_args+=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
    else
      notary_args+=(--keychain-profile "$NOTARY_PROFILE")
    fi

    NOTARY_JSON="${WORK_DIR}/notary-result.json"
    if ! xcrun notarytool submit "$DMG_PATH" "${notary_args[@]}" --wait --output-format json > "$NOTARY_JSON"; then
      cat "$NOTARY_JSON" >&2 || true
      sub_id="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("id",""))' "$NOTARY_JSON" 2>/dev/null || true)"
      if [[ -n "$sub_id" ]]; then
        echo "==> Fetching notarization log for submission ${sub_id}..." >&2
        xcrun notarytool log "$sub_id" "${notary_args[@]}" >&2 || true
      fi
      exit 1
    fi
    cat "$NOTARY_JSON"

    status="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("status",""))' "$NOTARY_JSON")"
    if [[ "$status" != "Accepted" ]]; then
      sub_id="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("id",""))' "$NOTARY_JSON" 2>/dev/null || true)"
      echo "Error: Notarization status was '${status}' (expected Accepted)." >&2
      if [[ -n "$sub_id" ]]; then
        xcrun notarytool log "$sub_id" "${notary_args[@]}" >&2 || true
      fi
      exit 1
    fi

    echo "==> Stapling notarization ticket to ${DMG_NAME}..."
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"

    echo "==> Verifying Gatekeeper acceptance (spctl --assess)..."
    spctl --assess --type open --context context:primary-signature -vvv "$DMG_PATH"
    # Mount the notarized DMG read-only to assess the stapled/signed app inside
    MOUNT_DIR="${WORK_DIR}/dmg-mount"
    mkdir -p "$MOUNT_DIR"
    hdiutil attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MOUNT_DIR" >/dev/null
    spctl_rc=0
    spctl --assess --type execute -vvv "${MOUNT_DIR}/AfterTalk.app" || spctl_rc=$?
    hdiutil detach "$MOUNT_DIR" -quiet || true
    if [[ "$spctl_rc" -ne 0 ]]; then
      echo "Error: spctl --assess failed on AfterTalk.app inside ${DMG_NAME}" >&2
      exit "$spctl_rc"
    fi
  else
    echo "==> Skipping notarization and Gatekeeper assessment (--skip-notarize)."
  fi
fi

# ---------------------------------------------------------------------------
# 8. Write SHA-256 checksum
# ---------------------------------------------------------------------------
(cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
echo "==> macOS package ready:"
ls -lh "$DMG_PATH"
cat "${OUT_DIR}/${DMG_NAME}.sha256"

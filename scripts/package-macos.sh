#!/usr/bin/env bash
#
# package-macos.sh — Build, strip, embed provisioning profiles, inside-out
# Developer ID sign, notarize/staple AfterTalk.app and .dmg, and run automated
# pre-release DMG smoke tests for AfterTalk on macOS.
#
# Usage:
#   ./scripts/package-macos.sh [options]
#
# Options:
#   --version <ver>                Release version (e.g. 1.0.0 or v1.0.0; default: git tag or 1.0.0)
#   --build-number <num>           CFBundleVersion build number (default: from the version, see build-number.sh)
#   --arch <arch>                  Target arch: arm64, x86_64, or universal (default: host arch)
#   --out-dir <dir>                Output directory for .dmg and checksums (default: dist)
#   --derived-data-dir <dir>       Optional persistent Xcode DerivedData path (or AFTERTALK_DERIVED_DATA_DIR)
#   --team-id <id>                 Apple Team ID for entitlements substitution (default: APPLE_TEAM_ID or ZJ9GEQ36AH)
#   --sign-identity <id>           Developer ID Application certificate identity (or MACOS_SIGN_IDENTITY)
#   --keychain <path>              Optional keychain path to pass to codesign
#   --app-provision-profile <path> Developer ID .provisionprofile for AfterTalk.app (or AFTERTALK_APP_PROVISION_PROFILE)
#   --fs-provision-profile <path>  Developer ID .provisionprofile for AfterTalkFS.appex (or AFTERTALK_FS_PROVISION_PROFILE)
#   --notary-key <path>            Path to App Store Connect API .p8 private key (or APPLE_NOTARY_KEY_PATH)
#   --notary-key-id <id>           App Store Connect API Key ID (or APPLE_NOTARY_KEY_ID)
#   --notary-issuer-id <id>        App Store Connect Issuer ID (or APPLE_NOTARY_ISSUER_ID)
#   --notary-profile <name>        Alternative notarytool keychain profile (or APPLE_NOTARY_PROFILE)
#   --sparkle-public-key <k>       Base64 Sparkle 2 EdDSA public key stamped into SUPublicEDKey (or SPARKLE_PUBLIC_ED_KEY)
#   --dsym-dir <dir>               Optional output directory to copy .dSYM bundles for symbolication
#   --sentry-dsn <dsn>             Optional Sentry/GlitchTip DSN to embed into Info.plist (or AFTERTALK_SENTRY_DSN)
#   --unsigned                     Build and create an unsigned .dmg (local dev / CI dry-run without certs)
#   --skip-notarize                Sign with Developer ID but skip Apple notarization & stapling
#   --dry-run                      Validate configuration and render entitlements without building or signing
#   --help                         Show this help message
#
# Signing order (strictly inside-out; never `codesign --deep` so nested entitlements stay intact):
#   1. Embed validated Developer ID provisioning profiles into AfterTalk.app & AfterTalkFS.appex
#   2. Nested frameworks/dylibs (Sparkle XPCServices / Autoupdate / Updater.app, SentryWithoutUIKit)
#   3. AfterTalk.app/Contents/Extensions/AfterTalkFS.appex  (AfterTalkFS.entitlements, Hardened Runtime)
#   4. AfterTalk.app/Contents/MacOS/AfterTalkHelper         (AfterTalkHelper.entitlements, Hardened Runtime)
#   5. AfterTalk.app/Contents/MacOS/aft                     (Hardened Runtime)
#   6. AfterTalk.app/Contents/MacOS/AfterTalkGUI            (if distinct from AfterTalk, Hardened Runtime)
#   7. AfterTalk.app                                        (AfterTalk.entitlements, Hardened Runtime)
#   8. Notarize & staple AfterTalk.app, then package, sign, notarize & staple AfterTalk-<version>-macOS.dmg

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=""
BUILD_NUMBER=""
ARCH="$(uname -m)"
OUT_DIR="${ROOT_DIR}/dist"
DERIVED_DATA_DIR="${AFTERTALK_DERIVED_DATA_DIR:-}"
TEAM_ID="${APPLE_TEAM_ID:-ZJ9GEQ36AH}"
SIGN_IDENTITY="${MACOS_SIGN_IDENTITY:-}"
KEYCHAIN_PATH="${MACOS_KEYCHAIN_PATH:-}"
APP_PROVISION_PROFILE="${AFTERTALK_APP_PROVISION_PROFILE:-}"
FS_PROVISION_PROFILE="${AFTERTALK_FS_PROVISION_PROFILE:-}"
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
  sed -n '3,41p' "$0" | sed 's/^# \{0,1\}//'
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
    --app-provision-profile)
      APP_PROVISION_PROFILE="$2"
      shift 2
      ;;
    --fs-provision-profile)
      FS_PROVISION_PROFILE="$2"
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
# The full version goes into AfterTalkFullVersion, so that a beta can tell that the final version is newer.
BUNDLE_SHORT_VERSION="${VERSION%%-*}"
FULL_VERSION="$VERSION"
if [[ ! "$BUNDLE_SHORT_VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  BUNDLE_SHORT_VERSION="1.0.0"
  FULL_VERSION="$BUNDLE_SHORT_VERSION"
fi
if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$("${ROOT_DIR}/scripts/build-number.sh" "$FULL_VERSION" 2>/dev/null || echo 1)"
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
ACTIVE_MOUNT_DIR=""
cleanup() {
  if [[ -n "$ACTIVE_MOUNT_DIR" ]]; then
    hdiutil detach "$ACTIVE_MOUNT_DIR" -quiet 2>/dev/null \
      || hdiutil detach "$ACTIVE_MOUNT_DIR" -force -quiet 2>/dev/null \
      || true
    ACTIVE_MOUNT_DIR=""
  fi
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

# Validate a macOS Developer ID .provisionprofile using `security cms -D` + python3 plistlib.
# Confirms non-expired macOS Developer ID distribution profile (not Development), matching
# application-identifier, allowed keychain-access-groups, and (for FSKit) fsmodule entitlement.
validate_provision_profile() {
  local profile_path="$1"
  local expected_bundle_id="$2"
  local require_fskit="$3"
  local label="$4"

  if [[ ! -f "$profile_path" ]]; then
    echo "Error: ${label} provisioning profile not found at: ${profile_path}" >&2
    exit 1
  fi

  local decoded_plist="${WORK_DIR}/profile-$(basename "$profile_path").plist"
  if ! security cms -D -i "$profile_path" > "$decoded_plist" 2>/dev/null; then
    echo "Error: Failed to decode CMS signature of ${label} provisioning profile: ${profile_path}" >&2
    exit 1
  fi

  python3 - "$decoded_plist" "$TEAM_ID" "$expected_bundle_id" "$require_fskit" "$label" <<'PY'
import datetime
import plistlib
import sys

plist_path, team_id, bundle_id, require_fskit, label = sys.argv[1:6]
with open(plist_path, "rb") as f:
    profile = plistlib.load(f)

if not isinstance(profile, dict):
    sys.exit(f"Error: {label} provisioning profile did not decode to a plist dictionary.")

# 1. Confirm macOS platform when specified
platforms = profile.get("Platform")
if platforms is not None:
    if not isinstance(platforms, list) or not any(p in ("OSX", "macOS") for p in platforms):
        sys.exit(f"Error: {label} provisioning profile is not a macOS profile (Platform={platforms!r}).")

# 2. Confirm non-expired
exp = profile.get("ExpirationDate")
if not isinstance(exp, datetime.datetime):
    sys.exit(f"Error: {label} provisioning profile missing valid ExpirationDate.")
if exp.tzinfo is None:
    exp = exp.replace(tzinfo=datetime.timezone.utc)
now = datetime.datetime.now(datetime.timezone.utc)
if exp <= now:
    sys.exit(f"Error: {label} provisioning profile expired on {exp.isoformat()} (now={now.isoformat()}).")

# 3. Confirm Developer ID distribution profile (must NOT be a Development / Ad Hoc profile)
if profile.get("ProvisionedDevices"):
    sys.exit(
        f"Error: {label} provisioning profile contains ProvisionedDevices (Development/Ad Hoc profile); "
        "a Developer ID distribution profile is required."
    )

entitlements = profile.get("Entitlements")
if not isinstance(entitlements, dict):
    sys.exit(f"Error: {label} provisioning profile missing Entitlements dictionary.")

if entitlements.get("get-task-allow") is True:
    sys.exit(
        f"Error: {label} provisioning profile has get-task-allow=true (Development profile); "
        "a Developer ID distribution profile is required."
    )

# 4. Confirm application-identifier matches <TEAM_ID>.<bundle_id>
expected_app_id = f"{team_id}.{bundle_id}"
actual_app_id = entitlements.get("com.apple.application-identifier")
if actual_app_id != expected_app_id:
    sys.exit(
        f"Error: {label} provisioning profile com.apple.application-identifier={actual_app_id!r}, "
        f"expected {expected_app_id!r}."
    )

# 5. Confirm keychain-access-groups allows <TEAM_ID>.com.codebutler.aftertalk.shared
required_kag = f"{team_id}.com.codebutler.aftertalk.shared"
kags = entitlements.get("keychain-access-groups")
def kag_matches(pattern: str, target: str) -> bool:
    if pattern == target:
        return True
    if pattern.endswith(".*"):
        return target.startswith(pattern[:-1])
    return False

if not isinstance(kags, list) or not any(isinstance(p, str) and kag_matches(p, required_kag) for p in kags):
    sys.exit(
        f"Error: {label} provisioning profile keychain-access-groups={kags!r} does not allow {required_kag!r}."
    )

# 6. Confirm com.apple.developer.fskit.fsmodule == true for FSKit extension
if require_fskit == "1":
    if entitlements.get("com.apple.developer.fskit.fsmodule") is not True:
        sys.exit(
            f"Error: {label} provisioning profile missing com.apple.developer.fskit.fsmodule=true "
            f"(got {entitlements.get('com.apple.developer.fskit.fsmodule')!r})."
        )

name = profile.get("Name", "<unnamed>")
uuid = profile.get("UUID", "<unknown>")
print(f"  OK: {label} profile '{name}' (UUID={uuid}, AppID={actual_app_id}, expires {exp.strftime('%Y-%m-%d')})")
PY
  rm -f "$decoded_plist"
}

# Print unique LC_RPATH paths for a Mach-O binary (optionally restricted to one slice).
list_rpaths() {
  local bin="$1"
  local arch="${2:-}"
  local otool_args=(-l)
  if [[ -n "$arch" ]]; then
    otool_args=(-arch "$arch" -l)
  fi
  otool "${otool_args[@]}" "$bin" | awk '
    $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
    in_rpath && $1 == "path" {
      $1 = ""
      sub(/^ /, "")
      sub(/ \(offset [0-9]+\)$/, "")
      print
      in_rpath = 0
    }
  '
}

# Remove CI/Xcode toolchain rpaths (/Applications/Xcode*, /Library/Developer/*) and ensure
# required_rpath is present on every slice of a Mach-O binary.
sanitize_binary_rpaths() {
  local bin="$1"
  local required_rpath="$2"
  local label="${bin#"${WORK_DIR}/stage/"}"

  # Delete any Xcode / Developer toolchain rpaths across all slices
  local bad_rpaths=()
  while IFS= read -r rp; do
    if [[ -n "$rp" ]]; then
      bad_rpaths+=("$rp")
    fi
  done < <(list_rpaths "$bin" | grep -E '^(/Applications/Xcode|/Library/Developer/)' | sort -u || true)

  if [[ "${#bad_rpaths[@]}" -gt 0 ]]; then
    for rp in "${bad_rpaths[@]}"; do
      echo "  Removing toolchain LC_RPATH from ${label}: ${rp}"
      install_name_tool -delete_rpath "$rp" "$bin"
    done
  fi

  # Ensure required_rpath is present in every slice
  local slices=()
  read -r -a slices <<< "$(lipo -archs "$bin")"
  local missing_required=0
  for slice in "${slices[@]}"; do
    if ! list_rpaths "$bin" "$slice" | grep -Fxq "$required_rpath"; then
      missing_required=1
      break
    fi
  done

  if [[ "$missing_required" == "1" ]]; then
    echo "  Adding LC_RPATH to ${label}: ${required_rpath}"
    install_name_tool -add_rpath "$required_rpath" "$bin"
  fi
}

# Verify a Mach-O binary has zero forbidden toolchain rpaths and contains required_rpath in every slice.
verify_binary_rpaths() {
  local bin="$1"
  local required_rpath="$2"
  local label="$3"

  local bad
  bad="$(list_rpaths "$bin" | grep -E '^(/Applications/Xcode|/Library/Developer/)' || true)"
  if [[ -n "$bad" ]]; then
    echo "Error: ${label} still contains forbidden toolchain LC_RPATH:" >&2
    printf '  %s\n' "$bad" >&2
    exit 1
  fi

  local slices=()
  read -r -a slices <<< "$(lipo -archs "$bin")"
  for slice in "${slices[@]}"; do
    if ! list_rpaths "$bin" "$slice" | grep -Fxq "$required_rpath"; then
      echo "Error: ${label} (${slice}) missing required LC_RPATH '${required_rpath}'." >&2
      echo "  Actual LC_RPATH entries:" >&2
      list_rpaths "$bin" "$slice" | sed 's/^/    /' >&2
      exit 1
    fi
  done
  echo "  OK: LC_RPATH verified for ${label} (${slices[*]})"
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
  echo "  App profile:      ${APP_PROVISION_PROFILE:-<unset>}"
  echo "  FSKit profile:    ${FS_PROVISION_PROFILE:-<unset>}"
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
  if [[ "$(uname -s)" == "Darwin" ]]; then
    if [[ -n "$APP_PROVISION_PROFILE" ]]; then
      validate_provision_profile "$APP_PROVISION_PROFILE" "com.codebutler.aftertalk" "0" "AfterTalk.app"
    fi
    if [[ -n "$FS_PROVISION_PROFILE" ]]; then
      validate_provision_profile "$FS_PROVISION_PROFILE" "com.codebutler.aftertalk.fs" "1" "AfterTalkFS.appex"
    fi
  fi
  exit 0
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: scripts/package-macos.sh must run on macOS (unless --dry-run is specified)." >&2
  exit 1
fi

for cmd in xcodegen xcodebuild swift hdiutil codesign security otool install_name_tool lipo strip python3 /usr/libexec/PlistBuddy; do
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
  # Fail fast if Developer ID provisioning profiles are missing: AfterTalk.app uses
  # keychain-access-groups and AfterTalkFS.appex uses com.apple.developer.fskit.fsmodule
  # + keychain-access-groups, both of which fail AMFI (-413) at launch without embedded profiles.
  if [[ -z "$APP_PROVISION_PROFILE" ]]; then
    echo "Error: --app-provision-profile (or AFTERTALK_APP_PROVISION_PROFILE) is required in signed mode (AfterTalk.app requires an embedded Developer ID provisioning profile for keychain-access-groups)." >&2
    exit 1
  fi
  if [[ -z "$FS_PROVISION_PROFILE" ]]; then
    echo "Error: --fs-provision-profile (or AFTERTALK_FS_PROVISION_PROFILE) is required in signed mode (AfterTalkFS.appex requires an embedded Developer ID provisioning profile for com.apple.developer.fskit.fsmodule and keychain-access-groups)." >&2
    exit 1
  fi
  echo "==> Validating Developer ID provisioning profiles..."
  validate_provision_profile "$APP_PROVISION_PROFILE" "com.codebutler.aftertalk" "0" "AfterTalk.app"
  validate_provision_profile "$FS_PROVISION_PROFILE" "com.codebutler.aftertalk.fs" "1" "AfterTalkFS.appex"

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
else
  # Even in --unsigned mode, validate any explicitly supplied profiles before embedding.
  if [[ -n "$APP_PROVISION_PROFILE" ]]; then
    validate_provision_profile "$APP_PROVISION_PROFILE" "com.codebutler.aftertalk" "0" "AfterTalk.app"
  fi
  if [[ -n "$FS_PROVISION_PROFILE" ]]; then
    validate_provision_profile "$FS_PROVISION_PROFILE" "com.codebutler.aftertalk.fs" "1" "AfterTalkFS.appex"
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

# Extract .dSYM bundles BEFORE stripping staged binaries so Sentry symbolication stays 100% intact.
if [[ -n "$DSYM_DIR" ]]; then
  mkdir -p "$DSYM_DIR"
  DSYM_DIR="$(cd "$DSYM_DIR" && pwd)"
  echo "==> Collecting macOS .dSYM bundles into ${DSYM_DIR} (pre-strip)..."
  while IFS= read -r -d '' dsym; do
    ditto "$dsym" "${DSYM_DIR}/$(basename "$dsym")"
  done < <(find "${DERIVED_DATA}/Build/Products/Release" -maxdepth 2 -name '*.dSYM' -print0)
fi

# ---------------------------------------------------------------------------
# 3. Build Release CLI (`aft`) via SwiftPM (size-optimized + dead-code stripped)
# ---------------------------------------------------------------------------
echo "==> Building Release CLI (aft) for ${ARCH}..."
AFT_BIN="${WORK_DIR}/aft"
AFT_SWIFT_FLAGS=(-c release -Xswiftc -Osize -Xlinker -dead_strip)
if [[ "${#SWIFT_ARCHS[@]}" -eq 1 ]]; then
  target_arch="${SWIFT_ARCHS[0]}"
  (cd "$ROOT_DIR" && swift build "${AFT_SWIFT_FLAGS[@]}" --arch "$target_arch" --product aft)
  bin_dir="$(cd "$ROOT_DIR" && swift build "${AFT_SWIFT_FLAGS[@]}" --arch "$target_arch" --show-bin-path)"
  cp "${bin_dir}/aft" "$AFT_BIN"
else
  lipo_inputs=()
  for target_arch in "${SWIFT_ARCHS[@]}"; do
    (cd "$ROOT_DIR" && swift build "${AFT_SWIFT_FLAGS[@]}" --arch "$target_arch" --product aft)
    bin_dir="$(cd "$ROOT_DIR" && swift build "${AFT_SWIFT_FLAGS[@]}" --arch "$target_arch" --show-bin-path)"
    # Stage each slice immediately so build systems sharing a single Release output
    # path (such as Swift 6.4's Swift Build) do not overwrite the prior arch before lipo.
    arch_bin="${WORK_DIR}/aft-${target_arch}"
    cp "${bin_dir}/aft" "$arch_bin"
    lipo_inputs+=("$arch_bin")
  done
  lipo -create "${lipo_inputs[@]}" -output "$AFT_BIN"
fi
chmod 755 "$AFT_BIN"

# Extract aft.dSYM BEFORE modifying rpaths or stripping aft.
if [[ -n "$DSYM_DIR" ]] && command -v dsymutil >/dev/null 2>&1; then
  echo "==> Generating aft.dSYM into ${DSYM_DIR} (pre-strip)..."
  dsymutil "$AFT_BIN" -o "${DSYM_DIR}/aft.dSYM"
fi

# ---------------------------------------------------------------------------
# 4. Stage AfterTalk.app, fix LC_RPATHs, strip Mach-O binaries, embed profiles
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
    /usr/libexec/PlistBuddy -c "Set :AfterTalkFullVersion ${FULL_VERSION}" "$plist" 2>/dev/null \
      || /usr/libexec/PlistBuddy -c "Add :AfterTalkFullVersion string ${FULL_VERSION}" "$plist"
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
APP_BIN="${STAGE_APP}/Contents/MacOS/AfterTalk"
HELPER_BIN="${STAGE_APP}/Contents/MacOS/AfterTalkHelper"
STAGED_AFT_BIN="${STAGE_APP}/Contents/MacOS/aft"
FS_APPEX="${STAGE_APP}/Contents/Extensions/AfterTalkFS.appex"
FS_BIN="${FS_APPEX}/Contents/MacOS/AfterTalkFS"

for required in "$APP_BIN" "$HELPER_BIN" "$STAGED_AFT_BIN" "$FS_APPEX" "$FS_BIN"; do
  if [[ ! -e "$required" ]]; then
    echo "Error: Expected bundle component missing: ${required}" >&2
    exit 1
  fi
done

# 4a. Sanitize LC_RPATH entries across all 4 bundled Mach-O executables BEFORE stripping & signing:
#     - Remove any CI/Xcode toolchain paths (/Applications/Xcode*.app/..., /Library/Developer/...)
#     - Ensure @executable_path/../Frameworks (or @executable_path/../../../../Frameworks for .appex)
#       so SentryWithoutUIKit.framework & Sparkle.framework always resolve inside the bundle.
echo "==> Sanitizing LC_RPATH entries on bundled Mach-O executables..."
sanitize_binary_rpaths "$APP_BIN" "@executable_path/../Frameworks"
sanitize_binary_rpaths "$STAGED_AFT_BIN" "@executable_path/../Frameworks"
sanitize_binary_rpaths "$HELPER_BIN" "@executable_path/../Frameworks"
sanitize_binary_rpaths "$FS_BIN" "@executable_path/../../../../Frameworks"

# 4b. Strip local/debug symbol tables from all 4 Mach-O executables (dSYMs were already extracted above).
#     `strip` on dynamically-linked MH_EXECUTE binaries (equivalent to `strip -u -r`, Xcode's
#     STRIP_STYLE=all Release default) preserves LC_UUID, LC_MAIN, Swift/ObjC runtime metadata
#     (__swift5_types, __objc_classlist), and all dynamically referenced symbols.
echo "==> Stripping bundled Mach-O executables..."
for bin in "$APP_BIN" "$STAGED_AFT_BIN" "$HELPER_BIN" "$FS_BIN"; do
  before_bytes="$(stat -f %z "$bin")"
  strip "$bin"
  after_bytes="$(stat -f %z "$bin")"
  printf "  Stripped %-18s %6.1f MB -> %6.1f MB\n" \
    "$(basename "$bin"):" \
    "$(awk "BEGIN { printf \"%.1f\", ${before_bytes} / 1048576 }")" \
    "$(awk "BEGIN { printf \"%.1f\", ${after_bytes} / 1048576 }")"
done
if [[ -f "${STAGE_APP}/Contents/MacOS/AfterTalkGUI" ]]; then
  strip "${STAGE_APP}/Contents/MacOS/AfterTalkGUI"
fi

# 4c. Embed validated provisioning profiles BEFORE code signing.
if [[ -n "$APP_PROVISION_PROFILE" ]]; then
  echo "==> Embedding provisioning profile into AfterTalk.app..."
  cp "$APP_PROVISION_PROFILE" "${STAGE_APP}/Contents/embedded.provisionprofile"
  chmod 644 "${STAGE_APP}/Contents/embedded.provisionprofile"
fi
if [[ -n "$FS_PROVISION_PROFILE" ]]; then
  echo "==> Embedding provisioning profile into AfterTalkFS.appex..."
  cp "$FS_PROVISION_PROFILE" "${FS_APPEX}/Contents/embedded.provisionprofile"
  chmod 644 "${FS_APPEX}/Contents/embedded.provisionprofile"
fi

# ---------------------------------------------------------------------------
# 5. Inside-out Developer ID Code Signing & App Notarization/Stapling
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

notary_args=()
if [[ -n "$NOTARY_KEY_PATH" && -n "$NOTARY_KEY_ID" && -n "$NOTARY_ISSUER_ID" ]]; then
  notary_args+=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
elif [[ -n "$NOTARY_PROFILE" ]]; then
  notary_args+=(--keychain-profile "$NOTARY_PROFILE")
fi

submit_to_notary() {
  local artifact="$1"
  local label="$2"
  local notary_json="${WORK_DIR}/notary-$(basename "$artifact").json"

  echo "==> Submitting ${label} to Apple Notary Service..."
  if ! xcrun notarytool submit "$artifact" "${notary_args[@]}" --wait --output-format json > "$notary_json"; then
    cat "$notary_json" >&2 || true
    local sub_id
    sub_id="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("id",""))' "$notary_json" 2>/dev/null || true)"
    if [[ -n "$sub_id" ]]; then
      echo "==> Fetching notarization log for submission ${sub_id}..." >&2
      xcrun notarytool log "$sub_id" "${notary_args[@]}" >&2 || true
    fi
    exit 1
  fi
  cat "$notary_json"

  local status
  status="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("status",""))' "$notary_json")"
  if [[ "$status" != "Accepted" ]]; then
    local sub_id
    sub_id="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("id",""))' "$notary_json" 2>/dev/null || true)"
    echo "Error: Notarization status for ${label} was '${status}' (expected Accepted)." >&2
    if [[ -n "$sub_id" ]]; then
      xcrun notarytool log "$sub_id" "${notary_args[@]}" >&2 || true
    fi
    exit 1
  fi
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
  codesign_bin "$FS_APPEX" "$FS_ENTITLEMENTS"

  # 5c. Privileged XPC Helper daemon
  codesign_bin "$HELPER_BIN" "$HELPER_ENTITLEMENTS"

  # 5d. Bundled CLI executable (`aft`) and distinct `AfterTalkGUI` binary if present
  codesign_bin "$STAGED_AFT_BIN"
  if [[ -f "${STAGE_APP}/Contents/MacOS/AfterTalkGUI" ]]; then
    codesign_bin "${STAGE_APP}/Contents/MacOS/AfterTalkGUI"
  fi

  # 5e. Outer AfterTalk.app bundle last (NEVER --deep)
  codesign_bin "$STAGE_APP" "$APP_ENTITLEMENTS"

  echo "==> Verifying strict code signature and FSKit entitlements..."
  codesign --verify --deep --strict --verbose=2 "$STAGE_APP"
  codesign --display --entitlements - "$FS_APPEX" \
    | grep -q "com.apple.developer.fskit.fsmodule"

run_syspolicy_check() {
  local mode="$1"
  local target="$2"
  if ! command -v syspolicy_check >/dev/null 2>&1; then
    return 0
  fi
  local out_file="${WORK_DIR}/syspolicy-${mode}.txt"
  local rc=0
  syspolicy_check "$mode" "$target" >"$out_file" 2>&1 || rc=$?
  cat "$out_file"
  if [[ "$rc" -eq 0 ]]; then
    return 0
  fi
  # Virtualized GitHub Actions macOS 26 runners can fail XProtect scanning with
  # exit 70 ("Internal Xprotect Error"). Allow continuing ONLY when that is the
  # sole fatal error reported; fail hard on any real signature, entitlement, or
  # notarization ticket error.
  if grep -q "Internal Xprotect Error" "$out_file"; then
    local fatal_count xprotect_count
    fatal_count="$(grep -c "Severity: Fatal" "$out_file" || true)"
    xprotect_count="$(grep -c "Internal Xprotect Error" "$out_file" || true)"
    if [[ "$fatal_count" -gt 0 && "$fatal_count" -eq "$xprotect_count" ]]; then
      echo "Warning: Ignoring virtualized macOS runner 'Internal Xprotect Error' (exit ${rc}); continuing with notarytool, stapler, and spctl verification." >&2
      return 0
    fi
  fi
  return "$rc"
}

  # 5f. Notarize and staple AfterTalk.app BEFORE building the .dmg so the app bundle itself
  #     carries a stapled notarization ticket (required by `syspolicy_check distribution` and
  #     offline Gatekeeper verification after dragging AfterTalk.app out of the .dmg).
  if [[ "$SKIP_NOTARIZE" == "0" ]]; then
    if command -v syspolicy_check >/dev/null 2>&1; then
      echo "==> Running pre-notarization syspolicy_check on AfterTalk.app..."
      run_syspolicy_check notary-submission "$STAGE_APP"
    fi

    APP_ZIP="${WORK_DIR}/AfterTalk.zip"
    echo "==> Archiving AfterTalk.app for notarization..."
    ditto -c -k --keepParent "$STAGE_APP" "$APP_ZIP"
    submit_to_notary "$APP_ZIP" "AfterTalk.app"
    rm -f "$APP_ZIP"

    echo "==> Stapling notarization ticket to AfterTalk.app..."
    xcrun stapler staple "$STAGE_APP"
    xcrun stapler validate "$STAGE_APP"
  fi
else
  echo "==> Skipping Developer ID signing (--unsigned mode); refreshing ad-hoc signatures for Apple Silicon..."
  # install_name_tool and strip invalidate the linker's ad-hoc code signatures on arm64;
  # re-apply ad-hoc signatures strictly inside-out so the unsigned app & bundled `aft` CLI execute cleanly.
  if [[ -d "${STAGE_APP}/Contents/Frameworks" ]]; then
    while IFS= read -r -d '' nested; do
      codesign --force --sign - "$nested"
    done < <(find "${STAGE_APP}/Contents/Frameworks" -type d \( -name '*.xpc' -o -name '*.app' \) -print0)
    while IFS= read -r -d '' helper_bin; do
      codesign --force --sign - "$helper_bin"
    done < <(find "${STAGE_APP}/Contents/Frameworks" -type f -name 'Autoupdate' -print0)
    while IFS= read -r -d '' fw; do
      codesign --force --sign - "$fw"
    done < <(find "${STAGE_APP}/Contents/Frameworks" -maxdepth 2 \( -name '*.dylib' -o -name '*.framework' \) -print0)
  fi
  codesign --force --sign - "$FS_APPEX"
  codesign --force --sign - "$HELPER_BIN"
  codesign --force --sign - "$STAGED_AFT_BIN"
  if [[ -f "${STAGE_APP}/Contents/MacOS/AfterTalkGUI" ]]; then
    codesign --force --sign - "${STAGE_APP}/Contents/MacOS/AfterTalkGUI"
  fi
  codesign --force --sign - "$STAGE_APP"
fi

# ---------------------------------------------------------------------------
# 6. Package into a clean versioned .dmg with /Applications symlink
# ---------------------------------------------------------------------------
DMG_STAGE="${WORK_DIR}/dmg-root"
mkdir -p "$DMG_STAGE"
ditto "$STAGE_APP" "${DMG_STAGE}/AfterTalk.app"
ln -s /Applications "${DMG_STAGE}/Applications"

DMG_STAGE_MB="$(du -sm "$DMG_STAGE" | awk '{print $1}')"
DMG_SIZE_MB="$((DMG_STAGE_MB + 64))"
echo "==> Creating disk image ${DMG_NAME} (staged=${DMG_STAGE_MB} MB, image headroom=${DMG_SIZE_MB} MB)..."
rm -f "$DMG_PATH"
hdiutil create \
  -volname "AfterTalk ${VERSION}" \
  -srcfolder "$DMG_STAGE" \
  -size "${DMG_SIZE_MB}m" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

# ---------------------------------------------------------------------------
# 7. Sign, Notarize, and Staple the .dmg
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
    submit_to_notary "$DMG_PATH" "$DMG_NAME"

    echo "==> Stapling notarization ticket to ${DMG_NAME}..."
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"

    echo "==> Verifying Gatekeeper acceptance on ${DMG_NAME}..."
    spctl --assess --type open --context context:primary-signature -vvv "$DMG_PATH"
  else
    echo "==> Skipping notarization and stapling (--skip-notarize)."
  fi
fi

# ---------------------------------------------------------------------------
# 8. Automated Pre-Release DMG Smoke Tests (mounts DMG read-only)
# ---------------------------------------------------------------------------
echo "==> Running automated DMG smoke tests on ${DMG_NAME}..."
MOUNT_DIR="${WORK_DIR}/dmg-mount"
mkdir -p "$MOUNT_DIR"
hdiutil attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MOUNT_DIR" >/dev/null
ACTIVE_MOUNT_DIR="$MOUNT_DIR"

MOUNTED_APP="${MOUNT_DIR}/AfterTalk.app"
if [[ ! -d "$MOUNTED_APP" ]]; then
  echo "Error: Mounted DMG missing AfterTalk.app at ${MOUNTED_APP}" >&2
  exit 1
fi

# 8a. Execute bundled `aft --version` directly from the mounted DMG to catch dyld / @rpath / AMFI errors.
HOST_ARCH="$(uname -m)"
if [[ "$ARCH" == "universal" || "$ARCH" == "$HOST_ARCH" ]]; then
  echo "==> Smoke test: executing mounted AfterTalk.app/Contents/MacOS/aft --version..."
  aft_ver_out="$("${MOUNTED_APP}/Contents/MacOS/aft" --version)"
  echo "  aft --version output: ${aft_ver_out}"
  if [[ "$aft_ver_out" != "$FULL_VERSION" ]]; then
    echo "Error: Expected bundled aft --version to print '${FULL_VERSION}', got '${aft_ver_out}'." >&2
    exit 1
  fi
else
  echo "==> Skipping host execution of aft --version (built ${ARCH} on ${HOST_ARCH} host)."
fi

# 8b. Verify all 4 bundled Mach-O binaries have clean LC_RPATHs (zero Xcode/Developer paths).
echo "==> Smoke test: auditing LC_RPATH entries in mounted AfterTalk.app..."
verify_binary_rpaths "${MOUNTED_APP}/Contents/MacOS/AfterTalk" "@executable_path/../Frameworks" "AfterTalk"
verify_binary_rpaths "${MOUNTED_APP}/Contents/MacOS/aft" "@executable_path/../Frameworks" "aft"
verify_binary_rpaths "${MOUNTED_APP}/Contents/MacOS/AfterTalkHelper" "@executable_path/../Frameworks" "AfterTalkHelper"
verify_binary_rpaths "${MOUNTED_APP}/Contents/Extensions/AfterTalkFS.appex/Contents/MacOS/AfterTalkFS" "@executable_path/../../../../Frameworks" "AfterTalkFS"

# 8c. Signed & notarized distribution checks inside the mounted DMG.
if [[ "$UNSIGNED" == "0" ]]; then
  echo "==> Smoke test: verifying strict code signature & embedded provisioning profiles..."
  codesign --verify --deep --strict --verbose=2 "$MOUNTED_APP"

  for prof in \
    "${MOUNTED_APP}/Contents/embedded.provisionprofile" \
    "${MOUNTED_APP}/Contents/Extensions/AfterTalkFS.appex/Contents/embedded.provisionprofile"; do
    if [[ ! -s "$prof" ]]; then
      echo "Error: Required embedded provisioning profile missing or empty: ${prof}" >&2
      exit 1
    fi
    echo "  OK: Embedded profile present: ${prof#"${MOUNT_DIR}/"}"
  done

  if [[ "$SKIP_NOTARIZE" == "0" ]]; then
    echo "==> Smoke test: validating stapled ticket, spctl, and syspolicy_check on mounted AfterTalk.app..."
    xcrun stapler validate "$MOUNTED_APP"
    spctl --assess --type execute -vvv "$MOUNTED_APP"
    run_syspolicy_check distribution "$MOUNTED_APP"
  fi
fi

hdiutil detach "$MOUNT_DIR" -quiet
ACTIVE_MOUNT_DIR=""
echo "==> All DMG smoke tests passed!"

# ---------------------------------------------------------------------------
# 9. Write SHA-256 checksum
# ---------------------------------------------------------------------------
(cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
echo "==> macOS package ready:"
ls -lh "$DMG_PATH"
cat "${OUT_DIR}/${DMG_NAME}.sha256"

#!/usr/bin/env bash
#
# validate-release-packaging.sh — Lightweight verification harness for AfterTalk
# release packaging scripts, GitHub Actions release workflow, .deb control/postinst
# generation, WASM packaging, macOS entitlements rendering, and PKGBUILD-bin alignment.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aftertalk-release-validate.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "==> 1. Checking shell script syntax (bash -n & shellcheck if available)..."
SCRIPTS=(
  "scripts/package-macos.sh"
  "scripts/package-linux.sh"
  "scripts/package-wasm.sh"
  "scripts/build-arch-repo.sh"
  "scripts/validate-release-packaging.sh"
)
for s in "${SCRIPTS[@]}"; do
  bash -n "${ROOT_DIR}/${s}"
  echo "  OK: bash -n ${s}"
  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S warning "${ROOT_DIR}/${s}"
    echo "  OK: shellcheck ${s}"
  fi
done

echo "==> 2. Running existing Arch packaging checks..."
"${ROOT_DIR}/packaging/arch/validate-packaging.sh"

echo "==> 3. Validating .github/workflows/release.yml YAML syntax and required jobs/secrets..."
WORKFLOW_PATH="${ROOT_DIR}/.github/workflows/release.yml"
if python3 -c "import yaml" 2>/dev/null; then
  python3 - "$WORKFLOW_PATH" <<'PY'
import sys, yaml
with open(sys.argv[1], "r", encoding="utf-8") as f:
    doc = yaml.safe_load(f)
assert isinstance(doc, dict), "Workflow YAML must parse to a mapping"
jobs = doc.get("jobs", {})
for req_job in ("prepare", "macos-dmg", "linux-packages", "wasm-embed", "github-release", "apt-repo", "arch-repo", "homebrew-cask"):
    assert req_job in jobs, f"Missing required job: {req_job}"
runners = [item["runner"] for item in jobs["linux-packages"]["strategy"]["matrix"]["include"]]
assert "ubuntu-24.04" in runners and "ubuntu-24.04-arm" in runners, f"Unexpected Linux runners: {runners}"
linux_container = jobs["linux-packages"].get("container", "")
assert "bookworm" in str(linux_container), f"linux-packages must build in Debian 12 bookworm container for glibc 2.36 portability: {linux_container!r}"
macos_steps = jobs["macos-dmg"]["steps"]
assert any(
    step.get("if") == "always()"
    and "delete-keychain" in step.get("run", "")
    and "aftertalk-app.provisionprofile" in step.get("run", "")
    and "aftertalk-fs.provisionprofile" in step.get("run", "")
    for step in macos_steps
), "macos-dmg must clean up temporary keychain and provisioning profiles with if: always()"
text = open(sys.argv[1], "r", encoding="utf-8").read()
assert "aftertalk-cli_*.deb" in text, "release.yml must upload and publish aftertalk-cli_*.deb"
for secret in (
    "MACOS_CERT_P12",
    "MACOS_CERT_PASSWORD",
    "MACOS_APP_PROVISION_PROFILE",
    "MACOS_FS_PROVISION_PROFILE",
    "APPLE_NOTARY_KEY_P8",
    "APPLE_NOTARY_KEY_ID",
    "APPLE_NOTARY_ISSUER_ID",
    "APPLE_TEAM_ID",
):
    assert secret in text, f"Missing expected secret reference: {secret}"
print("  OK: release.yml parsed via PyYAML and verified.")
PY
elif command -v ruby >/dev/null 2>&1; then
  ruby -ryaml -e '
    path = ARGV[0]
    doc = YAML.safe_load(File.read(path), aliases: true)
    raise "Workflow YAML must parse to a Hash" unless doc.is_a?(Hash)
    jobs = doc["jobs"] || {}
    %w[prepare macos-dmg linux-packages wasm-embed github-release apt-repo arch-repo homebrew-cask].each do |j|
      raise "Missing required job: #{j}" unless jobs.key?(j)
    end
    runners = jobs["linux-packages"]["strategy"]["matrix"]["include"].map { |i| i["runner"] }
    raise "Unexpected Linux runners: #{runners}" unless runners.include?("ubuntu-24.04") && runners.include?("ubuntu-24.04-arm")
    linux_container = jobs["linux-packages"]["container"].to_s
    raise "linux-packages must build in Debian 12 bookworm container: #{linux_container}" unless linux_container.include?("bookworm")
    macos_steps = jobs["macos-dmg"]["steps"]
    has_cleanup = macos_steps.any? { |s| s["if"] == "always()" && s["run"].to_s.include?("delete-keychain") && s["run"].to_s.include?("aftertalk-app.provisionprofile") && s["run"].to_s.include?("aftertalk-fs.provisionprofile") }
    raise "macos-dmg must clean up temporary keychain and provisioning profiles with if: always()" unless has_cleanup
    text = File.read(path)
    raise "release.yml must upload and publish aftertalk-cli_*.deb" unless text.include?("aftertalk-cli_*.deb")
    %w[MACOS_CERT_P12 MACOS_CERT_PASSWORD MACOS_APP_PROVISION_PROFILE MACOS_FS_PROVISION_PROFILE APPLE_NOTARY_KEY_P8 APPLE_NOTARY_KEY_ID APPLE_NOTARY_ISSUER_ID APPLE_TEAM_ID].each do |sec|
      raise "Missing expected secret reference: #{sec}" unless text.include?(sec)
    end
    puts "  OK: release.yml parsed via Ruby Psych YAML and verified."
  ' "$WORKFLOW_PATH"
else
  echo "Error: Neither PyYAML nor ruby is available to validate YAML syntax." >&2
  exit 1
fi

echo "==> 3b. Verifying build numbers..."
previous=0
for version in 1.0.9 1.1.0-alpha.3 1.1.0-beta.1 1.1.0-beta.29 v1.1.0-rc 1.1.0-rc.1 1.1.0 1.1.1 1.2.0 2.0.0; do
  number="$("${ROOT_DIR}/scripts/build-number.sh" "$version")"
  if (( number <= previous )); then
    echo "FAIL: build number ${number} of ${version} is not above ${previous}" >&2
    exit 1
  fi
  previous="$number"
done
for version in 1.2.100 1.2.0-rc.30 1.2.0-test.1 1.2; do
  if "${ROOT_DIR}/scripts/build-number.sh" "$version" >/dev/null 2>&1; then
    echo "FAIL: ${version} has a build number" >&2
    exit 1
  fi
done
echo "  OK: a newer version has a higher build number."

echo "==> 4. Verifying macOS packaging dry-run, entitlements expansion & fail-fast profile guard..."
"${ROOT_DIR}/scripts/package-macos.sh" \
  --dry-run \
  --version v1.2.3 \
  --team-id ZJ9GEQ36AH \
  --out-dir "${WORK_DIR}/macos-out"

if [[ "$(uname -s)" == "Darwin" ]]; then
  # Signed mode MUST fail fast before building if provisioning profiles are missing.
  if "${ROOT_DIR}/scripts/package-macos.sh" \
    --version v1.2.3 \
    --sign-identity "Developer ID Application: Test" \
    --skip-notarize \
    --out-dir "${WORK_DIR}/macos-failfast" >/dev/null 2>&1; then
    echo "FAIL: package-macos.sh should fail fast when provisioning profiles are missing in signed mode" >&2
    exit 1
  fi
  echo "  OK: package-macos.sh fails fast in signed mode without provisioning profiles."
fi

echo "==> 5. Verifying Linux .tar.gz, .deb (desktop & headless CLI), --static-swift-stdlib, and PKGBUILD-bin alignment..."
# Verify package-linux.sh defaults to --static-swift-stdlib and exposes opt-out / --cli-only flags
if ! grep -Fq "STATIC_SWIFT_STDLIB=1" "${ROOT_DIR}/scripts/package-linux.sh"; then
  echo "FAIL: scripts/package-linux.sh must default to STATIC_SWIFT_STDLIB=1" >&2
  exit 1
fi
for req_flag in "--static-swift-stdlib" "--dynamic-swift-stdlib" "--cli-only"; do
  if ! grep -Fq -- "$req_flag" "${ROOT_DIR}/scripts/package-linux.sh"; then
    echo "FAIL: scripts/package-linux.sh missing expected flag ${req_flag}" >&2
    exit 1
  fi
done

MOCK_BIN="${WORK_DIR}/mock-bin"
mkdir -p "${MOCK_BIN}/AfterTalk_AfterTalkGUI.resources/Fonts"
printf '#!/bin/sh\necho aft\n' > "${MOCK_BIN}/aft"
printf '#!/bin/sh\necho AfterTalkGUI\n' > "${MOCK_BIN}/AfterTalkGUI"
printf 'mock-font\n' > "${MOCK_BIN}/AfterTalk_AfterTalkGUI.resources/Fonts/Charcoal.ttf"
chmod 755 "${MOCK_BIN}/aft" "${MOCK_BIN}/AfterTalkGUI"

MOCK_CLI_BIN="${WORK_DIR}/mock-cli-only-bin"
mkdir -p "$MOCK_CLI_BIN"
printf '#!/bin/sh\necho aft\n' > "${MOCK_CLI_BIN}/aft"
chmod 755 "${MOCK_CLI_BIN}/aft"

# GitHub renames files with a '~' in the name, so a pre-release has it only inside the package.
prerelease_stage="${WORK_DIR}/linux-stage-prerelease"
prerelease_log="$("${ROOT_DIR}/scripts/package-linux.sh" --version "v1.2.3-beta.1" --arch x86_64 \
  --bin-dir "$MOCK_BIN" --skip-build --stage-only --stage-dir "$prerelease_stage" \
  --out-dir "${WORK_DIR}/linux-out-prerelease")"
if ! grep -Fxq "Version: 1.2.3~beta.1" "${prerelease_stage}/deb/DEBIAN/control"; then
  echo "FAIL: A pre-release .deb must sort before the final version" >&2
  exit 1
fi
if grep -Eq '[^ ]*~[^ ]*\.deb' <<<"$prerelease_log"; then
  echo "FAIL: A .deb file name must not contain '~'" >&2
  exit 1
fi

TEST_VER="1.2.3"
for arch_pair in "x86_64:amd64" "aarch64:arm64"; do
  arch="${arch_pair%%:*}"
  deb_arch="${arch_pair##*:}"
  out_dir="${WORK_DIR}/linux-out-${arch}"
  stage_dir="${WORK_DIR}/linux-stage-${arch}"

  "${ROOT_DIR}/scripts/package-linux.sh" \
    --version "v${TEST_VER}" \
    --arch "$arch" \
    --bin-dir "$MOCK_BIN" \
    --skip-build \
    --stage-only \
    --stage-dir "$stage_dir" \
    --out-dir "$out_dir"

  tar_file="${out_dir}/AfterTalk-${TEST_VER}-linux-${arch}.tar.gz"
  cli_tar_file="${out_dir}/AfterTalk-CLI-${TEST_VER}-linux-${arch}.tar.gz"
  if [[ ! -f "$tar_file" ]]; then
    echo "FAIL: Missing expected desktop tarball ${tar_file}" >&2
    exit 1
  fi
  if [[ ! -f "$cli_tar_file" ]]; then
    echo "FAIL: Missing expected headless CLI tarball ${cli_tar_file}" >&2
    exit 1
  fi

  # Verify desktop tarball contents & PKGBUILD-bin expected layout
  tar_entries="$(tar -tzf "$tar_file")"
  for expected in \
    "AfterTalk-${TEST_VER}-linux-${arch}/bin/aft" \
    "AfterTalk-${TEST_VER}-linux-${arch}/bin/AfterTalkGUI" \
    "AfterTalk-${TEST_VER}-linux-${arch}/share/aftertalk/AfterTalk_AfterTalkGUI.resources/Fonts/Charcoal.ttf" \
    "AfterTalk-${TEST_VER}-linux-${arch}/share/applications/aftertalk.desktop" \
    "AfterTalk-${TEST_VER}-linux-${arch}/share/icons/hicolor/16x16/apps/aftertalk.png" \
    "AfterTalk-${TEST_VER}-linux-${arch}/share/icons/hicolor/32x32/apps/aftertalk.png" \
    "AfterTalk-${TEST_VER}-linux-${arch}/share/icons/hicolor/128x128/apps/aftertalk.png" \
    "AfterTalk-${TEST_VER}-linux-${arch}/share/icons/hicolor/256x256/apps/aftertalk.png" \
    "AfterTalk-${TEST_VER}-linux-${arch}/share/icons/hicolor/512x512/apps/aftertalk.png" \
    "AfterTalk-${TEST_VER}-linux-${arch}/README.md" \
    "AfterTalk-${TEST_VER}-linux-${arch}/LICENSE"; do
    if ! printf '%s\n' "$tar_entries" | grep -Fxq "$expected"; then
      echo "FAIL: Tarball ${tar_file} missing entry: ${expected}" >&2
      exit 1
    fi
  done

  # Verify headless CLI tarball contents (zero GUI files)
  cli_tar_entries="$(tar -tzf "$cli_tar_file")"
  for expected in \
    "AfterTalk-CLI-${TEST_VER}-linux-${arch}/bin/aft" \
    "AfterTalk-CLI-${TEST_VER}-linux-${arch}/README.md" \
    "AfterTalk-CLI-${TEST_VER}-linux-${arch}/LICENSE"; do
    if ! printf '%s\n' "$cli_tar_entries" | grep -Fxq "$expected"; then
      echo "FAIL: CLI tarball ${cli_tar_file} missing entry: ${expected}" >&2
      exit 1
    fi
  done
  if printf '%s\n' "$cli_tar_entries" | grep -Eq 'AfterTalkGUI|\.desktop|icons/'; then
    echo "FAIL: CLI tarball ${cli_tar_file} unexpectedly contains GUI files!" >&2
    exit 1
  fi

  # Verify desktop .deb DEBIAN/control & DEBIAN/postinst metadata
  control_file="${stage_dir}/deb/DEBIAN/control"
  postinst_file="${stage_dir}/deb/DEBIAN/postinst"
  for needle in \
    "Package: aftertalk" \
    "Version: ${TEST_VER}" \
    "Architecture: ${deb_arch}" \
    "libgl1, libpng16-16t64 | libpng16-16, fuse3" \
    "libgles2, ghostscript, cups-client, xdg-utils"; do
    if ! grep -Fq "$needle" "$control_file"; then
      echo "FAIL: ${control_file} missing '${needle}'" >&2
      exit 1
    fi
  done

  # Most Debian and Ubuntu versions have no SDL3 package, so the .deb brings its own library.
  if grep -Fq "libsdl3" "$control_file"; then
    echo "FAIL: ${control_file} depends on an SDL3 package" >&2
    exit 1
  fi

  if [[ ! -x "$postinst_file" ]]; then
    echo "FAIL: ${postinst_file} is not executable" >&2
    exit 1
  fi
  if ! grep -Fq "setcap cap_net_raw,cap_net_bind_service=p /usr/bin/aft /usr/bin/AfterTalkGUI" "$postinst_file"; then
    echo "FAIL: ${postinst_file} missing setcap command" >&2
    exit 1
  fi
  if ! grep -Fq "|| true" "$postinst_file"; then
    echo "FAIL: ${postinst_file} missing graceful || true fallback" >&2
    exit 1
  fi
  sh -n "$postinst_file"
  sh -n "${stage_dir}/deb/DEBIAN/postrm"

  # Verify headless CLI .deb DEBIAN/control & DEBIAN/postinst (ZERO GUI deps!)
  cli_control_file="${stage_dir}/deb-cli/DEBIAN/control"
  cli_postinst_file="${stage_dir}/deb-cli/DEBIAN/postinst"
  for needle in \
    "Package: aftertalk-cli" \
    "Version: ${TEST_VER}" \
    "Architecture: ${deb_arch}" \
    "Depends: libc6 (>= 2.36)" \
    "Recommends: fuse3, ghostscript, cups-client"; do
    if ! grep -Fq "$needle" "$cli_control_file"; then
      echo "FAIL: ${cli_control_file} missing '${needle}'" >&2
      exit 1
    fi
  done
  if grep -Eq 'libsdl3|libgl1|libpng' "$cli_control_file"; then
    echo "FAIL: ${cli_control_file} must have ZERO GUI dependencies!" >&2
    exit 1
  fi
  if [[ ! -x "${stage_dir}/deb-cli/usr/bin/aft" ]]; then
    echo "FAIL: ${stage_dir}/deb-cli/usr/bin/aft missing or not executable" >&2
    exit 1
  fi
  if [[ -e "${stage_dir}/deb-cli/usr/bin/AfterTalkGUI" ]]; then
    echo "FAIL: Headless CLI .deb must not install AfterTalkGUI" >&2
    exit 1
  fi
  if [[ ! -x "$cli_postinst_file" ]]; then
    echo "FAIL: ${cli_postinst_file} is not executable" >&2
    exit 1
  fi
  if ! grep -Fq "setcap cap_net_raw,cap_net_bind_service=p /usr/bin/aft" "$cli_postinst_file"; then
    echo "FAIL: ${cli_postinst_file} missing setcap command for /usr/bin/aft" >&2
    exit 1
  fi
  if grep -Fq "AfterTalkGUI" "$cli_postinst_file"; then
    echo "FAIL: ${cli_postinst_file} must not reference AfterTalkGUI" >&2
    exit 1
  fi
  if ! grep -Fq "|| true" "$cli_postinst_file"; then
    echo "FAIL: ${cli_postinst_file} missing graceful || true fallback" >&2
    exit 1
  fi
  sh -n "$cli_postinst_file"

  # Verify --cli-only mode works with NO AfterTalkGUI binary/resources present
  cli_only_out="${WORK_DIR}/linux-cli-only-out-${arch}"
  cli_only_stage="${WORK_DIR}/linux-cli-only-stage-${arch}"
  "${ROOT_DIR}/scripts/package-linux.sh" \
    --cli-only \
    --version "v${TEST_VER}" \
    --arch "$arch" \
    --bin-dir "$MOCK_CLI_BIN" \
    --skip-build \
    --stage-only \
    --stage-dir "$cli_only_stage" \
    --out-dir "$cli_only_out"

  if [[ ! -f "${cli_only_out}/AfterTalk-CLI-${TEST_VER}-linux-${arch}.tar.gz" ]]; then
    echo "FAIL: --cli-only mode did not emit CLI tarball for ${arch}" >&2
    exit 1
  fi
  if [[ -f "${cli_only_out}/AfterTalk-${TEST_VER}-linux-${arch}.tar.gz" ]]; then
    echo "FAIL: --cli-only mode unexpectedly emitted desktop tarball for ${arch}" >&2
    exit 1
  fi
  if [[ ! -f "${cli_only_stage}/deb-cli/DEBIAN/control" ]] || [[ -d "${cli_only_stage}/deb" ]]; then
    echo "FAIL: --cli-only mode staged unexpected .deb tree for ${arch}" >&2
    exit 1
  fi
  echo "  OK: Linux ${arch} (desktop + headless CLI .tar.gz/.deb & --cli-only) verified."
done

# Verify PKGBUILD-bin URL pattern and extraction root match scripts/package-linux.sh 100%
python3 - "${ROOT_DIR}/packaging/arch/PKGBUILD-bin" <<'PY'
import sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
expected = [
    'source_x86_64=("AfterTalk-${pkgver}-linux-x86_64.tar.gz::${url}/releases/download/v${pkgver}/AfterTalk-${pkgver}-linux-x86_64.tar.gz")',
    'source_aarch64=("AfterTalk-${pkgver}-linux-aarch64.tar.gz::${url}/releases/download/v${pkgver}/AfterTalk-${pkgver}-linux-aarch64.tar.gz")',
    'local root="${srcdir}/AfterTalk-${pkgver}-linux-${CARCH}"',
]
for item in expected:
    assert item in text, f"PKGBUILD-bin alignment mismatch: missing {item!r}"
print("  OK: packaging/arch/PKGBUILD-bin matches AfterTalk-<version>-linux-<arch>.tar.gz 100%.")
PY

echo "==> 6. Verifying WASM packaging script..."
printf '\0asm\x01\x00\x00\x00' > "${WORK_DIR}/mock.wasm"
"${ROOT_DIR}/scripts/package-wasm.sh" \
  --version "v${TEST_VER}" \
  --skip-build \
  --wasm-input "${WORK_DIR}/mock.wasm" \
  --out-dir "${WORK_DIR}/wasm-out"

if [[ ! -f "${WORK_DIR}/wasm-out/AfterTalkEmbed-${TEST_VER}.wasm" ]] || [[ ! -f "${WORK_DIR}/wasm-out/AfterTalkEmbed-${TEST_VER}.wasm.sha256" ]]; then
  echo "FAIL: WASM output or checksum missing." >&2
  exit 1
fi
echo "  OK: WASM output and SHA-256 checksum verified."

echo "==> All release packaging checks passed!"

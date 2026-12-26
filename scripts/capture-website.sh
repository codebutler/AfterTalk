#!/usr/bin/env bash
# Capture the same demo scenes in each Platinum appearance on macOS.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
echo "Scratch images and build output in $out"
swift build --product AfterTalkGUI > "$out/build.log" 2>&1
gui="$(swift build --show-bin-path)/AfterTalkGUI"
for mode in light dark; do
  dest="website/public/gui/$mode"
  mkdir -p "$dest"
  capture() {
    local suite="$1" work="$out/$mode-$1"
    shift
    # Keep personal servers and preferences out of the demo.
    mkdir -p "$work/home"
    env CFFIXED_USER_HOME="$work/home" HOME="$work/home" AFTERTALK_CAPTURE_DIR="$work" "AFTERTALK_${suite}_CAPTURE=1" \
      "$gui" "--$mode" > "$work.log" 2>&1
    # NativeWindowHost surrounds each window with 28 points of lavender.
    # The hero Finder is 566 points wide before padding.
    if [[ "$suite" == HERO ]]; then
      width="$(sips -g pixelWidth "$work/hero-finder.png" | awk '/pixelWidth/ {print $2}')"
      inset=$((56 * width / 622))
    fi
    for scene in "$@"; do
      local file="$work/$scene.png"
      width="$(sips -g pixelWidth "$file" | awk '/pixelWidth/ {print $2}')"
      height="$(sips -g pixelHeight "$file" | awk '/pixelHeight/ {print $2}')"
      sips -c "$((height-inset))" "$((width-inset))" "$file" --out "$dest/$scene.png" >/dev/null
    done
  }
  capture HERO hero-finder hero-chooser
  capture ANA chooser-printers chooser-remote-control chooser-zones
  capture SETUP_WIZARD 01-wizard-welcome 04-wizard-file-sharing 06-wizard-retro-proxy
  capture SETTINGS_NAV 02-finder 04-appleshare 06-macip 07-mcp 08-netboot 09-peers 10-printing 12a-router-ports 13-time
  capture ARAP arap-settings-active
  capture PPC 02-program-linking-dictionary
done

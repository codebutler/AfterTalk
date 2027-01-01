## Summary
<!-- What does this change, and why? -->

## Testing
<!-- What did you run or try, with which Mac or emulator, and what was the result? -->
- [ ] `swift build` and `swift test` pass

## Screenshots / Media
<!-- Before and after pictures of anything that looks different. If nothing does, write:
Screenshots / Media: N/A (no UI changes or visual bug fix). -->

<details>
<summary>Full checklist, for coding agents and larger changes</summary>

<!--
REQUIRED for:
1. Any PR touching Sources/AfterTalkGUI/, Packages/SwiftImGui/, icons, themes, layout, dialogs, or web dashboards (e.g. docs/test-matrix/).
   Capture with `./scripts/capture-readme-screenshots.sh qa`, `AFTERTALK_CAPTURE_DIR=...`, or live VM captures.
2. Any crash or bug fix PR with a host GUI or Classic Mac VM visual symptom:
   Include clearly labeled **Before** and **After** image(s) and/or video/GIF showing the crash/bug reproducing before the fix and the fixed working behavior after the fix (e.g., via `scripts/vm-lab/aft-vm-lab screenshot`, `AFTERTALK_CAPTURE_DIR`, or screen recording).

Embed files directly via `gh pr create --attach '<path>#<alt text>'` (or `gh pr edit --attach`).
From a Claude cloud session, see "Pictures in pull requests from a cloud session" in docs/testing/SCREENSHOTS.md.
For purely non-UI / headless PRs with no visual symptom, write:
Screenshots / Media: N/A (no UI changes or visual bug fix).
-->

- [ ] Shared logic lives in library targets under `Sources/` (no duplicated protocol, transport, parsing, or inspection logic across CLI, GUI, and MCP)
- [ ] `Sources/AfterTalkMCP` and `Tests/AfterTalkMCPTests` updated if new user-facing features, transports, services, decoders, or GUI screens were added (or N/A)
- [ ] `project.yml` updated and verified locally with `xcodegen generate` if files/targets/settings changed (`AfterTalk.xcodeproj/` is gitignored and never committed)
- [ ] Documentation updated: `docs/REFERENCE.md` reflects all changed CLI commands/flags (verified against `Sources/AfterTalkCLI/`), protocols, packaging, and project structure, while `README.md` stays concise (~120–200 lines) and human-readable (if user-facing features, CLI commands, transports, or screens changed; or N/A)
- [ ] README/docs screenshots in `docs/screenshots/` updated as **Light & Dark Platinum pairs** (`--light` / `--dark`) from an isolated clean `$HOME` (zero private data), with **modern native Wayland only** (Sway + `grim`, never X11/XWayland/XFCE) for Linux desktop captures and unchanged Classic Mac captures from `docs/test-matrix/artifacts/` (or N/A)
- [ ] Visually inspected screenshots/videos (if UI changed or visual/VM bug/crash fix)
- [ ] Crash/bug fix PR includes **Before** and **After** image(s) or video demonstrating the fix (or explains why visual evidence is N/A)
- [ ] UI changes strictly follow Classic Mac OS 8/9 Platinum HIG (no colored accent bars, pastel/tinted banners, pill badges/chips, colored category headings, toast stacks, or activity-feed cards)
- [ ] Structured formats (HTML, XML, CSS, URLs, HTTP, MIME, JSON, SQL, wire protocols) use real spec-compliant parsers/tokenizers — no fragile regex chains
- [ ] Protocol and file format code names the specification or finding it follows, with the exact section where the format or a quirk would surprise a reader

</details>

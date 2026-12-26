## Summary
<!-- Briefly describe what this PR changes and why. -->

## Screenshots
<!--
REQUIRED for any PR touching Apps/AfterTalkGUI/, SwiftImGui/, Apps/AfterTalk/, icons, themes, or layout.
Capture screenshots with `./scripts/capture-readme-screenshots.sh qa` (or `AFTERTALK_CAPTURE_DIR=...`)
and embed them directly via `gh pr create --attach '<path>#<alt text>'` (or `gh pr edit --attach`).
For non-UI PRs, write: Screenshots: N/A (no UI changes).
-->

## Verification
- [ ] `swift build` and `swift test` pass
- [ ] Shared logic lives in `Libraries/` (no duplicated protocol, transport, parsing, or inspection logic across CLI, GUI, and MCP)
- [ ] `Libraries/AfterTalkMCP` and `Tests/AfterTalkMCPTests` updated if new user-facing features, transports, services, decoders, or GUI screens were added (or N/A)
- [ ] `project.yml` updated and verified locally with `xcodegen generate` if files/targets/settings changed (`AfterTalk.xcodeproj/` is gitignored and never committed)
- [ ] `README.md` updated (if user-facing features, CLI commands, transports, or screens changed)
- [ ] Visually inspected screenshots (if UI changed)
- [ ] UI changes strictly follow Classic Mac OS 8/9 Platinum HIG (no colored accent bars, pastel/tinted banners, pill badges/chips, colored category headings, toast stacks, or activity-feed cards)
- [ ] Structured formats (HTML, XML, CSS, URLs, HTTP, MIME, JSON, SQL, wire protocols) use real spec-compliant parsers/tokenizers — no fragile regex chains
- [ ] Protocol, codec, framing, state-machine, and file-format code includes extensive doc comments and inline comments citing authoritative spec sections at all three levels (types, functions/methods/properties, and non-trivial inline logic)

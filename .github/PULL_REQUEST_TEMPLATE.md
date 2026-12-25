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
- [ ] Xcode project regenerated (`xcodegen generate`) and built if `project.yml` changed
- [ ] `README.md` updated (if user-facing features, CLI commands, transports, or screens changed)
- [ ] Visually inspected screenshots (if UI changed)
- [ ] Structured formats (HTML, XML, CSS, URLs, HTTP, MIME, JSON, SQL, wire protocols) use real spec-compliant parsers/tokenizers — no fragile regex chains
- [ ] Protocol, codec, framing, state-machine, and file-format code includes extensive doc comments and inline comments citing authoritative spec sections at all three levels (types, functions/methods/properties, and non-trivial inline logic)

# Documentation Index for AfterTalk

## Critical Workflow Rules

### Real End-to-End Verification - REQUIRED Before Closing Any Ticket
**CRITICAL**: **REAL LIVE END-TO-END TESTING** is **MANDATORY** before **ANY** feature, bridge, router, protocol, emulator, Web Demo, or UI ticket is considered done, before a feature/fix PR is merged, or before a GitHub issue is closed.

#### What DOES NOT Count as Real Testing (NEVER Sufficient)
- **In-process Swift tests (`swift test`)** — unit/regression checks ONLY, **NEVER** real end-to-end verification.
- **Mock clients/servers, simulated Classic Macs, simulated Apple Internet Routers, virtual in-memory wire/frame taps, or loopback `RawFrameDevice` actors** — unit/regression tests ONLY, **NEVER** real end-to-end verification, **even if they speak real IEEE 802.3 / EtherTalk / LLAP / AARP / DDP / AFP / PAP / NBP / ZIP / RTMP bytes!**
- **Compiling (`swift build`), spec audits, or binary reverse-engineering alone** — necessary prerequisites, **NEVER** proof that a ticket is complete.
- Never claim an in-process simulation or `swift test` suite is "real end-to-end verification" or "live tested".

#### What IS Required (REAL LIVE TESTING)
1. **Classic Mac / AppleTalk / Router / P2P / AFP / PAP / NetBoot / Proxy / Compatibility tickets** (System 6, System 7, Mac OS 8/9, Mac OS X, Apple IIgs/IIe, A/UX 3.1.1, bridges, routers, printers, Retro Proxy, ARAP, etc.):
   - **MUST** actually boot a **real headless Classic Mac VM** (QEMU via `scripts/vm-lab/`, headless Snow in Linux Docker via `scripts/vm-lab/snow-docker/`, GSport/KEGS, or real hardware) talking over **real sockets / UDP / LToUDP / EtherTalk** to **real compiled `aft` process(es)**.
   - **MUST** exercise the actual end-user workflow (Chooser, Finder mount, read/write, print, ping, P2P, etc.) and capture real proof (VM screenshots + logs, packet traces, or test-matrix results).
   - Spec audits, binary reverse-engineering, and in-process Swift wire/loopback tests alone do **not** complete the ticket.
2. **Web Demo / WASI tickets**:
   - **MUST** actually serve the built Web Demo (`AfterTalkEmbed.wasm`) and verify live in a **real headless browser** (Playwright/Chromium) against the booted browser Classic Mac(s), verifying the actual rendered UI and behavior end-to-end and capturing real browser screenshots and console proof.
3. **Desktop GUI / UX tickets**:
   - **MUST** render and visually inspect real 2× Retina headless offscreen Metal screenshots (Light & Dark Platinum) of every affected screen, window, dialog, and interactive state.
4. **OS / Daemon / Service / CLI / MCP tickets** (AirPrint, FUSE, FSKit, Backups, serial/TashTalk, CLI, MCP, etc.):
   - **MUST** run **real compiled binaries/daemons** end-to-end against real filesystems, real OS APIs, and real sockets — never solely mocked or in-process unit tests.
   - For isolated live macOS testing (FSKit, `SMAppService`, `scripts/install-daemon.sh`, `AfterTalkHelper` XPC, signed `AfterTalk.app`) inside a dedicated macOS UTM VM via `utmctl`, SSH, and UTM's AppleScript `UTM Input Automation Suite` (`UTMi`), see [`docs/testing/MACOS_VM_TESTING.md`](docs/testing/MACOS_VM_TESTING.md).

#### Strictly Offline Testing — NEVER Connect VMs or Test Harnesses to Internet Nodes
- **NEVER** connect Classic Mac VMs, local test daemons, AURP/GlobalTalk tests, Network Map scenarios, or chat/app evaluations to live servers or nodes across the internet (no public GlobalTalk routers, no public Nostr relays, no public internet chat servers).
- Always run multi-VM and multi-hop scenarios on isolated local `127.0.0.1` loopback hubs (`scripts/vm-lab/l2_hub.py`), local loopback Nostr relays, and disposable CoW `qcow2` overlays.
- Multi-user chat room / group protocol testing **MUST** use **at least 3 simultaneous Classic Mac VMs** on the isolated loopback hub (not just 2 Macs 1-on-1).

#### Hard Rule When Real Live Testing Was NOT Executed (Blocked or Pending)
- **NEVER** close the GitHub issue (`Closes #N` / `Fixes #N` is strictly forbidden — use `Part of #N` or `Refs #N` instead).
- **NEVER** enable auto-merge or mark the ticket done.
- Keep the PR in **Draft** and **explicitly report `"Not live-tested yet"`** (along with the blocker) to the user.
- **NEVER** advertise the target or feature as verified or supported in `README.md`, `website/`, or the Compatibility Matrix until the live end-to-end run passes.

### Log File Analysis - ALWAYS Use Subagent
**IMPORTANT**: When analyzing log files (*.log, debug output, packet captures, etc.):
1. **NEVER** read large log files directly into the primary context
2. **ALWAYS** spawn a Task agent (subagent_type: "general-purpose") to analyze log files
3. The subagent should extract only the relevant findings (errors, patterns, specific lines)
4. Return a concise summary to the primary context

Example prompt for the subagent:
```
Analyze the log file at /path/to/file.log. Look for:
- Errors or failures
- [specific pattern you're investigating]
Return only the relevant lines and a brief summary of findings.
```

### Protocol Implementation - ALWAYS Consult Documentation First
**IMPORTANT**: When implementing or debugging protocol features (AFP, ASP, ATP, ADSP, PAP, etc.):
1. **NEVER** guess how a protocol works based on general knowledge
2. **ALWAYS** read the relevant spec in `docs/` before writing code
3. **ALWAYS** spawn a Task agent to research documentation (spec files are large)

Quick reference for which spec to consult:
- **AFP commands/responses**: `docs/specs/appletalk/Inside_AppleTalk_Second_Edition_1990_Chapter13_AppleTalk_Filing_Protocol.txt`, `docs/specs/appletalk/AppleTalk_Filing_Protocol_Version_2.1.txt`, and `docs/reverse-engineering/06-afp-appleshare.md` (UAMs, `FPChangePassword`, Attention flags, shutdown cadence, `FastRelString`)
- **ASP session/write flow**: `docs/specs/appletalk/Inside_AppleTalk_Second_Edition_1990_Chapter11_AppleTalk_Session_Protocol.txt` and `docs/reverse-engineering/09-appletalk-core-aurp.md` (`.XPP` tickle/write quirks)
- **ATP / ADSP / AARP / DDP / AURP**: `docs/specs/appletalk/Inside_AppleTalk_Second_Edition_1990_Chapter*.txt` (Chapters 2–10) and `docs/reverse-engineering/09-appletalk-core-aurp.md`
- **AfterTalk P2P AppleTalk Protocol (Nostr/Trystero signaling, WebRTC DataChannels, `"ctrl"`/`"ddp"` framing, network remapping, isolation invariants)**: `docs/P2P_PROTOCOL.md`
- **Apple Network Assistant (ANA 3.6–4.0) & ARD 1.0–1.2 (`NetCommander`)**: `docs/reverse-engineering/01-ana-ard.md`
- **TimeLord, InterPoll, MacIP (`IPGATEWAY`) & Apple Internet Router**: `docs/reverse-engineering/02-timelord-interpoll-macip.md`
- **ARAP 1.0/2.0, MNP4/AR2 & Stock CCL Scripts**: `docs/reverse-engineering/03-arap.md`
- **PPC Toolbox (ADSP), Classic Apple Events & Mac OS 9 `eppc://` (TCP 3031)**: `docs/reverse-engineering/04-ppc-eppc.md`
- **Classic Printers (ImageWriter II/LQ, DeskWriter, GrayShare/StyleWriter, LaserWriter 8, LPR)**: `docs/reverse-engineering/05-printers.md`
- **Classic Mac NetBoot 1.0/2.0 (BSDP/TFTP/`.LANDisk`) & Mac OS 9 SLPv1/v2**: `docs/reverse-engineering/07-netboot-slp.md`
- **StuffIt Classic/5 (Methods 13/15), MacBinary, BinHex & Disk Copy 4.2/6.x (NDIF)**: `docs/reverse-engineering/08-archives-media.md`
- **System `dcmp 0–3`, ResourceFork, QuickDraw PICT, Sound `snd `, `styl`, Classic Icons**: `docs/reverse-engineering/10-utilities-dcmp-media.md`
- **Master Binary Verification Index & Diff Matrix**: `docs/reverse-engineering/INDEX.md` and `docs/reverse-engineering/DIFF_VS_AFTERTALK.md`

### Undocumented & Classic Mac OS Protocols - Decompile Original Binaries First
**IMPORTANT**: Whenever a Classic Mac OS protocol, driver, or wire format is undocumented, partially documented, or suspected of having OS-specific quirks (e.g., Apple Network Assistant, PPC Toolbox / `eppc://`, ARAP / Remote Access, Color StyleWriter / GrayShare, ImageWriter / DeskWriter drivers, NetBoot, File Sharing, Network Browser SLP, TimeLord, MacIP, StuffIt, Disk Copy, `dcmp`):
1. **NEVER** invent clean-room/placeholder wire protocols, guess undocumented fields, or rely solely on black-box packet sniffing when the original Classic Mac OS binary is available.
2. **ALWAYS** check `docs/reverse-engineering/` first, and if a protocol or quirk is not yet documented there, decompile and inspect the original Classic Mac OS 68k/PPC/Mach-O binary (system extension, control panel, driver, shared library, or resource `CODE`/`DRVR`/`PDEF`/`dcmp`/PEF fragment extracted from local System 7.x / Mac OS 8.x / Mac OS 9.x / OS X disk images) **before** sniffing or writing protocol code, to confirm exact wire structs, opcodes, auth transforms, padding, and state machines.
3. **THEN** cross-verify the implementation against live packet captures and real Classic Mac OS VMs in QEMU.
4. **NEVER** merge, close the tracking issue, or advertise an implementation as interoperable if its wire format has not been verified against authoritative specifications/the original binary **and** tested live end-to-end against the real target; any unverified prototype **MUST** remain a Draft PR using `Part of #N` / `Refs #N` (never `Closes #N` / `Fixes #N`).
5. **NEVER treat mock-agent loopback tests as proof of Classic Mac wire compatibility.** Tests written against your own mock client/server prove internal codec round-trip consistency only — they will happily pass on completely invented wire formats (as happened with `"ANA1"`, `'PBLK'`/`'PEND'`, ARAP `0x16 0x10 0x02`, ImageWriter ASCII status, and Mac OS 9's 16-byte inner-SHA1 HMAC bug). Every protocol PR **MUST** include a **Protocol Verification Proof** section in the PR description citing:
   - Exact authoritative spec sections and/or `docs/reverse-engineering/*.md` binary findings (OS/app version, filename, SHA-256, resource/fragment ID, function symbol/offset), **and**
   - Live end-to-end packet capture / emulator / hardware interop results against the real guest OS (e.g., `Mac7` / `Mac9`, Snow, GSport/KEGS, or real hardware) — required before exiting Draft, enabling auto-merge, or closing the issue (see [Real End-to-End Verification - REQUIRED Before Closing Any Ticket](#real-end-to-end-verification---required-before-closing-any-ticket)).
6. **Cite binary findings** in your 3-level protocol doc comments (e.g., exact Classic Mac OS version, extension/driver filename, fragment/resource ID, function symbol or offset).
7. **NEVER commit copyrighted Apple/third-party binaries, ROMs, disk images, or raw Ghidra dumps to git.** Keep all extracted binaries, `.gpr` Ghidra projects, and raw disassembly dumps outside the repo in `~/AfterTalkRE/`. Commit **only** clean-room markdown analysis specs and diff tables under `docs/reverse-engineering/`.

**Local reverse-engineering workflow on macOS:**
- **Sandboxed Ghidra 11.3.2 in Docker (Preferred — avoids macOS Gatekeeper popups & isolates analysis):** Run `analyzeHeadless` via `~/AfterTalkRE/scripts/ghidra_headless.sh` (`docker run --rm --platform linux/amd64 --network=none -v <ghidra>:/opt/ghidra:ro -v ~/AfterTalkRE:~/AfterTalkRE aftertalk-ghidra:11.3.2`). Cap concurrent Ghidra containers to at most **3** (`MAXMEM=3G`).
- **68k Classic Mac A-line traps (`0xA000..0xAFFF`):** Always pass `-processor "68000:BE:32:mac"` (with `-preScript SeedMac68k.py`) for 68k `CODE`/`DRVR`/`RDEV`/`PDEF`/`INIT`/`cdev`/`dcmp` resources; PowerPC PEF (`Joy!peff`) and OS X Mach-O binaries are auto-detected.
- **Archive/resource extraction:** `~/AfterTalkRE/scripts/mac_unpack.py` (MacBinary, AppleDouble, Resource Fork + `CODE 0`/`cfrg 0`, NDIF `bcem`/ADC to raw `.img`, `hmount`/`hcopy -m`), `unar`, `hdiutil attach -readonly -nobrowse`, `derez`, `otool`, `nm`, `r2`.
- **Apple Headers:** Universal Interfaces 3.4.2 C/R headers extracted at `~/AfterTalkRE/headers/UniversalInterfaces3.4.2/`.
- **Vintage software discovery (`macintoshgarden.org`):** `macintoshgarden.org` is deindexed from Google search — do not rely on Google/web search to check Macintosh Garden; browse/search `https://macintoshgarden.org` directly locally (e.g. via `agent-browser`, respecting normal site behavior and never bypassing any anti-bot/CAPTCHA gate). Keep all downloaded vintage archives strictly outside git in `~/AfterTalkRE/`.

### Protocol & Codec Documentation - Extensive Spec Citations at All Levels
**IMPORTANT**: Every protocol, wire-format, codec, framing, state-machine, or file-format implementation (AppleTalk, DDP, LLAP, AARP, NBP, ZIP, RTMP, AEP, ATP, ASP, ADSP, AFP, PAP, LPR, SLP, TimeLord, SNTP, MacBinary, BinHex, StuffIt, HFS, PICT, `snd`, `styl`, HTTP, TLS, STARTTLS, TashTalk, etc.) **MUST** extensively document *what* it is doing and *why*, citing the exact section of the authoritative specification whenever a spec exists (e.g., *Inside AppleTalk, 2nd Ed.* chapter/section/figure/table/page, *AFP 2.1* page/section, *Inside Macintosh* volume/chapter/page, RFC number & section, Netatalk/CAP/TashTalk reference, Apple Technical Note, or verified Classic Mac OS binary/extension analysis).

Documentation is mandatory at **all three levels**:
1. **Top-level types** (`struct`, `class`, `actor`, `enum`, `protocol`): `///` doc comments explaining the type's role in the protocol, wire layout or state model, and exact spec citation(s).
2. **Functions, methods, and properties**: `///` doc comments covering semantics, wire encoding/decoding rules, invariants, error/edge conditions, and exact spec section(s).
3. **Inline comments inside function bodies**: explanatory comments immediately above non-trivial logic blocks, byte offsets, bitmasks/flags, state transitions, timers/retransmissions, sequence arithmetic, and Classic Mac OS / vendor interop quirks, citing the specific spec rule or quirk.

### Code Quality - Use Real Parsers for Structured Formats (No Fragile Regex Hacks)
**IMPORTANT**: Do not parse, rewrite, or sanitize structured formats with chains of regular expressions.
1. **NEVER** use regex chains to parse, rewrite, or sanitize structured or grammar-defined formats — including HTML, XML, CSS, URLs, HTTP headers, MIME, JSON, SQL, or binary/text wire protocols.
2. **ALWAYS** use a real, spec-compliant parser or tokenizer (a vetted Swift package or a proper lexer, state machine, or DOM parser).
3. **Regexes are acceptable ONLY** for trivial, bounded lexical patterns (e.g., matching a fixed token or validating a simple identifier), never for nested or grammar-defined formats.

### Swift Concurrency - NEVER Block the Cooperative Thread Pool with POSIX / Subprocess I/O
**IMPORTANT**: Swift's cooperative thread pool is width-limited to CPU core count (and strictly enforced under `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` and 3-core CI runners). Blocking even a handful of cooperative threads causes pool starvation and deadlocks.
1. **NEVER** invoke synchronous blocking POSIX, DNS, terminal, or subprocess calls directly inside `async` functions, `actor` methods, `Task`, or `Task.detached` (note: `Task.detached` still executes on Swift's cooperative executor!):
   - Blocking socket/FD calls: `read`, `write`, `recv`, `recvfrom`, `recvmsg`, `send`, `sendto`, `sendmsg`, `accept`, `connect`, `poll`, `select`, `kevent`, `epoll_wait`, `waitpid`, `getaddrinfo`, `usleep`, `sleep`
   - Blocking Foundation/stdio calls: `Process.waitUntilExit()`, `FileHandle.readDataToEndOfFile()`, `FileHandle.availableData`, `readLine()`, `LineNoise.getLine()`, `DispatchSemaphore.wait()`
2. **ALWAYS** move blocking or event-driven I/O off the cooperative executor using one of:
   - **`O_NONBLOCK` + `DispatchSource.makeReadSource`** on a dedicated serial `DispatchQueue` (closing the FD strictly inside `setCancelHandler`), matching `UnixSocketBridge.swift`, `SerialPort.swift`, and `RawFrameSource.swift`
   - **SwiftNIO `EventLoop`** (`NIOPosix`) for TCP/UDP network servers and clients
   - **Dedicated non-cooperative `DispatchQueue`** (e.g., `DispatchQueue(label: ...)` or `DispatchQueue.global(qos: ...)`) bridged back via `withCheckedContinuation` / `withCheckedThrowingContinuation` for inherently blocking C/Foundation APIs (`getaddrinfo`, `Process.waitUntilExit`, `STDIN` reads, `SCM_RIGHTS`)
3. Verify networking and concurrency changes under `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test`.

### Xcode Project Changes - NEVER Edit or Commit .xcodeproj
**IMPORTANT**: `project.yml` is the source of truth for the Xcode project. `AfterTalk.xcodeproj/` is **gitignored** and generated locally with XcodeGen so parallel PRs never conflict on `project.pbxproj`.
1. **NEVER** edit `AfterTalk.xcodeproj/project.pbxproj` directly and **NEVER** commit `AfterTalk.xcodeproj/` to git
2. **ALWAYS** edit `project.yml` to add files, targets, build settings, etc.
3. **ALWAYS** run `xcodegen generate` locally after cloning or modifying `project.yml` before opening Xcode or running `xcodebuild`

```bash
# Generate / regenerate AfterTalk.xcodeproj from project.yml
xcodegen generate
```

### Verify Your Work - ALWAYS Test End-to-End After Changes
**IMPORTANT**: Every non-docs change **MUST** pass both build/unit-test checks and the required **REAL LIVE** end-to-end verification in [Real End-to-End Verification - REQUIRED Before Closing Any Ticket](#real-end-to-end-verification---required-before-closing-any-ticket) before you mark a ticket done, enable auto-merge, or close an issue:
1. **Build and run unit tests first**: `swift build` and `swift test` (unit/regression checks ONLY — in-process Swift tests, mocks, and virtual wire/frame simulations **NEVER** count as real live verification).
2. **Run real live end-to-end verification** for the target surface (real headless Classic Mac VM talking over real sockets to compiled `aft`, live headless Playwright/Chromium browser against the served Web Demo, 2× Retina headless offscreen Metal Light & Dark GUI screenshots, or real compiled daemon/CLI/MCP binaries against real filesystems/OS APIs/sockets) and capture real proof (screenshots, logs, packet traces, or test-matrix output). If real live testing was not executed, keep the PR in **Draft**, use `Part of #N` / `Refs #N` (never `Closes #N` / `Fixes #N`), do not enable auto-merge, and explicitly report **"Not live-tested yet"** to the user.
3. **ALWAYS redirect verbose command/test output to a file** - debug output will destroy context.
4. **Use a subagent to analyze test output** if debugging is needed.

```bash
# CORRECT - redirect to file, check exit status
.build/debug/aft --log-level debug afp connect ... \
  > /tmp/test.log 2>&1 && echo "SUCCESS" || echo "FAILED"

# Then examine log file if needed
grep -i "error\|fail\|timeout" /tmp/test.log
```

### Shared Libraries First - NEVER Duplicate Logic Across CLI, GUI, and MCP
**IMPORTANT**: Business logic, protocol codecs, transport opening, NBP/PAP/SLP/Bonjour resolution, AFP probing, resource fork/DTDB inspection, and service management **MUST** live in shared library targets under `Sources/`, never copy-pasted across frontends.
1. **NEVER** duplicate protocol, transport, parsing, or inspection logic across `Sources/AfterTalkCLI/`, `Sources/AfterTalkGUI/`, and `Sources/AfterTalkMCP/`.
2. **ALWAYS** place reusable logic in the appropriate shared library target under `Sources/` (returning pure `Sendable` / `Codable` models, free of `SwiftImGui` or `ArgumentParser` dependencies) so CLI, GUI, and MCP stay thin adapters over a single implementation.
3. Keep library targets under `Sources/` used by `AfterTalkEmbed` (WASI) free of non-WASI dependencies (`#if !os(WASI)` where needed).

### CLI, GUI & MCP Feature Parity - ALWAYS Expose New Features Across All Frontends
**IMPORTANT**: When implementing a new user-facing protocol feature, transport, service, archive/media decoder, or `aft` CLI subcommand:
1. **GUI parity**: Check whether it belongs in `AfterTalkGUI` (for example, `aft talk` diagnostics in `AppleTalkToolsScreen`, services in `SettingsScreen` / `ToolbarScreen`, AFP operations in `FileBrowserScreen` / dialogs) and expose it in the GUI in the same PR unless the user or issue explicitly scopes it to CLI-only.
2. **MCP parity (`Sources/AfterTalkMCP`)**: Expose the new capability in `AfterTalkMCP` in the same PR — extending existing generalized surfaces first (`TransportSpec`, `FileTarget`, `talk_probe`, `service_*` daemon kinds, `mac_*` decoders, or `GUIStateTree` / `GUIActions` in `Sources/AfterTalkGUI/MCP/` for GUI windows) rather than adding redundant one-off tools, and add tests in `Tests/AfterTalkMCPTests/`.
3. When adding a GUI feature, also add a demo seed / capture step in `Sources/AfterTalkGUI/Utilities/ScreenshotCapture/` so it is covered by screenshot QA.

### Commit Messages & PR Titles - ALWAYS Use Conventional Commits
**IMPORTANT**: Every git commit message and every GitHub Pull Request title **MUST** follow the [Conventional Commits](https://www.conventionalcommits.org/) specification (`<type>[optional scope]: <lowercase summary>`):
- **Allowed types**: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`, `revert`
- **Optional scope**: concise subsystem or package name, e.g., `gui`, `cli`, `afp`, `appletalk`, `pap`, `ana`, `mcp`, `website`, `fskit`, `telemetry`, `updates`, `release`, `screenshots`
- **Summary**: imperative mood, lowercase start, no trailing period, concise (≤ 72 characters for the header)
- **PR titles matter**: PRs are squash-merged, so the PR title becomes the commit message on `main` and is checked automatically by `.github/workflows/pr-title.yml`.

```text
feat(gui): add Resource Fork preview tab for sound resources
fix(afp): handle empty reply bitmap in FPGetFileDirParms
docs(website): overhaul compatibility matrix and CLI reference
ci: upgrade Linux CI containers to Swift 6.4.4
chore: prune stale screenshot fixtures
```

### Checks That Run on `main` Only
On a pull request the macOS job compiles everything but runs only the tests of the Mac-only code it changes, and the emulated Macs run only when `classic/`, `scripts/vm-lab/live_*` or their workflow change. `main` runs all of them after the merge.
1. **Before you merge or turn on auto-merge, look for an open issue with the label `main-broken`** (`.github/workflows/main-health.yml` opens one when `main` fails, and closes it when `main` passes again). Fix that break before anything else merges.
2. **Changing what a Classic Mac sees on the network?** Start the emulated Macs for your branch by hand: `gh api -X POST repos/codebutler/AfterTalk/actions/workflows/classic-mac.yml/dispatches -f ref=<branch>`.
3. Keep the names of the required checks. Don't move the Linux tests, the website build or the title check off pull requests.

### Pull Requests - ALWAYS Include Screenshots / Media for UI Changes & Bug/Crash Fixes
**IMPORTANT**: Every PR that touches GUI/visual code (`Sources/AfterTalkGUI/`, `Packages/SwiftImGui/`, icons, themes, layout, dialogs, web dashboards such as `docs/test-matrix/`) **OR** fixes a crash or user-visible/VM-reproducible bug:
1. **UI / visual changes**: **MUST** capture and visually inspect screenshots (and/or short screen-recording videos/GIFs for animations, interactions, or multi-step flows) of every affected window/state (using `./scripts/capture-readme-screenshots.sh qa`, `AFTERTALK_CAPTURE_DIR=/tmp/shots .build/debug/AfterTalkGUI`, or live VM captures) before opening or merging the PR.
   - **100% Headless Offscreen Metal by default on macOS**: Setting `AFTERTALK_CAPTURE_DIR` (non-empty) or `AFTERTALK_IDLE_PURITY_CHECK=1` automatically runs `AfterTalkGUI` **100% headlessly via offscreen Metal** at 2× Retina scale (`NSApplication.ActivationPolicy.prohibited`, zero `NSWindow`s, no Dock icon, no menu bar takeover, no focus steal). Agents **MUST NEVER** pass `AFTERTALK_VISIBLE_CAPTURE=1` or open visible GUI windows on the host desktop without explicit user permission.
2. **Crash & bug fix PRs (Before & After proof)**: **MUST** include **Before** and **After** visual evidence (screenshots and/or video/GIF) demonstrating the bug/crash reproducing before the fix and the working behavior after the fix:
   - Covers host GUI crashes/glitches (`AfterTalkGUI` / `AfterTalk`) as well as Classic Mac VM interop crashes and bugs (e.g. Mac OS bomb / Bus Error dialogs, mangled IE rendering, stalled PrintMonitor / Chooser dialogs, broken icons — capture via `scripts/vm-lab/aft-vm-lab screenshot` / QMP `screendump`, `AFTERTALK_CAPTURE_DIR`, or screen recording).
   - Clearly label **Before** and **After** (for example, `### Before` / `### After` or a side-by-side Markdown table) so reviewers can immediately verify the fix.
   - If a bug fix is strictly headless/protocol-only with no GUI or Classic Mac visual symptom, explicitly state why visual media does not apply (`Screenshots / Media: N/A (headless protocol/test-only fix with no visual symptom)`) and include concise before/after terminal or test output instead.
3. **Embed directly in GitHub**: **MUST** show the actual images/videos in the PR description — do NOT leave text-only notes, unattached filenames, or local `/tmp/...` paths.
   - **On a Mac**: `gh pr create --attach '<path>#<alt text>'` (or `gh pr edit <num> --attach '<path>#<alt text>'`).
   - **In a Claude cloud session**, where `--attach` does not work: follow "Pictures in pull requests from a cloud session" in `docs/testing/SCREENSHOTS.md`. In short: commit the pictures to `pr-media/`, remove them in the next commit, and embed them by commit SHA. Keep the whole address **under 140 characters**, because longer picture links are turned into plain text. Read the description back afterwards.
4. **Purely non-UI, non-bug-fix PRs** (e.g., docs-only, CI config, internal refactors): must explicitly note `Screenshots / Media: N/A (no UI changes or visual bug fix)` in the PR description.

### Documentation & Screenshots — Keep In Sync
**IMPORTANT**: AfterTalk maintains three synced documentation surfaces: the concise human-facing front door (`README.md`), the dense technical/CLI/protocol reference (`docs/REFERENCE.md`), and the public Astro/Starlight documentation site (`website/src/content/docs/docs/` + paired Light/Dark screenshots in `website/public/gui/{light,dark}/`). Every PR that adds or modifies user-facing features, CLI commands/flags, MCP tools, transports, protocols, services, GUI screens/dialogs/shortcuts, platforms, or library targets **MUST** update all applicable surfaces in the **same PR**:
1. **Keep `README.md` concise and human-readable (~150–200 lines max, leading with file sharing)**:
   - **Every PR that adds a new top-level capability, protocol, transport, service, or GUI tool MUST update `README.md` (including the `## All features & reference guides` table, keeping `README.md` concise), `docs/REFERENCE.md`, AND the matching website doc pages.**
   - **NEVER** dump walls of CLI flags, protocol tables, or low-level specs back into `README.md`.
   - Also update `README.md` whenever installation steps, featured workflows, or showcase links/screenshots change.
2. **Keep `docs/REFERENCE.md` complete and accurate**:
   - Put exhaustive CLI, REPL, protocol, packaging, and project structure details in `docs/REFERENCE.md`.
   - **MUST** verify every CLI command and flag documented in `README.md`, `docs/REFERENCE.md`, and `website/src/content/docs/docs/cli.md` matches the actual `ArgumentParser` definitions in `Sources/AfterTalkCLI/`.
3. **Keep the Starlight website docs (`website/src/content/docs/docs/`) and screenshots (`website/public/gui/{light,dark}/`) in sync**:
   - **Every PR that adds or changes a user-facing GUI screen, dialog, toolbar, previewer, service, transport, protocol feature, CLI command/flag, or MCP tool MUST update the corresponding page(s) in `website/src/content/docs/docs/`** (`start.md`, `install.mdx`, `transports.md`, `compatibility.mdx`, `troubleshooting.md`, `file-sharing.md`, `printing.md`, `remote.md`, `linking.md`, `retro-proxy.md`, `peers.md`, `routing.md`, `dial-in.md`, `time.md`, `netboot.md`, `network-tools.md`, `customization.md`, `cli.md`, `mcp.md`, `embed.md`) and `website/src/navigation.mjs` if adding a new page.
   - **Paired Light & Dark GUI screenshots (PR `--attach` alone is NOT enough):** Attaching screenshots to a GitHub PR description via `--attach` does **not** update the live website. Any PR that adds or changes an already-documented GUI window, dialog, toolbar, previewer, icon (`Sources/AfterTalkGUI/Resources/Icons/`), or shared Platinum widget (`Packages/SwiftImGui/`, `DialogButtonBar`, `Settings*Tab` sweeps) **MUST** also refresh the affected committed `website/public/gui/{light,dark}/*.png` (and `website/public/icons/*.png` when icons change) in the **same PR** — using `./scripts/generate-screenshot-review.sh --sync-website` (add `--with-wasm` whenever Browser `/admin/` is affected; also refresh the 4 hero composites headlessly via `./scripts/capture-macos-hero-vm.sh --reuse-vm-captures` and `./scripts/test-wayland-headless.sh --docker --hero` when main window / toolbar / Peers Activity / Remote Control chrome changes) — and embed any new screenshots in the relevant website guide.
   - **Verify before pushing:** Run `cd website && bun run build && bun run check` (removing `website/dist` and `website/node_modules` if untracked before committing) so links, frontmatter, and assets are guaranteed clean.
4. **Keep `docs/screenshots/` clean and theme-paired**:
   - Every `AfterTalkGUI` screenshot in `docs/screenshots/` **MUST** be paired in **both Light and Dark Platinum** (`--light` / `--dark`), captured with an isolated clean `$HOME` (no personal servers, IPs, or usernames), and embedded in `README.md` with a theme-aware `<picture>` element.
   - **NEVER fake screenshots or synthesize third-party app windows**: Never paint fake UTM, QEMU, macOS, or third-party app chrome/titlebars, and never present synthetic mock/placeholder framebuffers as real Classic Mac screens.
   - **Compositing real captured windows is allowed**: Composite macOS desktop hero screenshots (`docs/screenshots/aftertalk-action.png` and `aftertalk-action-dark.png`) **MUST** use only **real captured `AfterTalkGUI` windows** — AfterTalk's own Platinum Remote Control window displaying a genuine Classic Mac OS desktop capture alongside Platinum Finder, Chooser, Floating Toolbar, and Get Info — composited cleanly onto a Light/Dark desktop backdrop and menu bar with natural drop shadows.
   - Keep real Classic Mac OS captures unchanged from `docs/test-matrix/artifacts/`.
   - **Modern native Wayland only for Linux screenshots (NEVER X11)**: Every Linux desktop screenshot used in `README.md`, documentation, or PRs **MUST** be captured on a **modern native Wayland** compositor (`SDL_VIDEODRIVER=wayland`, Sway + `grim` via `./scripts/test-wayland-headless.sh`) — **never** X11, XWayland, or XFCE/Xvfb.
   - **Full capture playbook**: See `docs/testing/SCREENSHOTS.md` for exact recipes and pitfalls covering headless offscreen Metal (`AFTERTALK_FORCE_ACTIVE=1`), macOS UTM VM Finder captures (`SSH_ASKPASS_REQUIRE=force` + `open -a Terminal`), Ubuntu 24.04 Nautilus/Wayland Docker Sway (`ADW_DEBUG_COLOR_SCHEME`, FUSE 3 mounted sidebar volume, `G_RESOURCE_OVERLAYS`), headless QEMU Classic Mac OS 9.2.2 captures, and website verification.
   - **Full-app interactive screenshot review tool**: Run `./scripts/generate-screenshot-review.sh --output /tmp/aftertalk-screenshot-review` (or `--icons-only` for fast Light/Dark Platinum icon plates; add `--open` to view) to regenerate the offline `aftertalk-screenshot-review.html` viewer across all 200+ Light & Dark 2× Retina screens and Icons plates headlessly. Never commit its generated HTML or output directories to git.
5. Non-user-facing PRs (internal refactors, test-only changes, bug fixes with no user-visible behavior change) do not need `README.md`, `docs/REFERENCE.md`, or `website/` doc updates.

### User-Facing Branding — Never Expose "AfterTalkGUI"
**IMPORTANT**: Never display `"AfterTalkGUI"` in any user-facing UI, CLI help/output, MCP tool/resource/error text, packaging description, README, or website copy — always refer to the app as `"AfterTalk"` (or `"the AfterTalk desktop app"` when distinguishing from the headless CLI/MCP). Keep `"AfterTalkGUI"` strictly for internal SwiftPM target names, source paths (`Sources/AfterTalkGUI/`), resource bundle names, `UserDefaults` keys, and existing `Application Support/AfterTalkGUI/` storage paths. For app icon, menu bar template icon, favicon, and derived icon regeneration rules, see [`docs/ICONS.md`](docs/ICONS.md).

### Classic Mac OS 8/9 Platinum Visual Design Rules (HIG)
**IMPORTANT**: `AfterTalkGUI` must strictly follow period-authentic **Mac OS 8/9 Appearance Manager / Platinum HIG** — never modern web or Electron styling.
1. **NEVER use modern web / Tailwind / Bootstrap / Material / Electron UI idioms**:
   - No colored left accent bars, no pastel or semantic tinted callout banners, no rounded pill badges/chips, no colored category headings, no modern notification/toast stacks, and no modern activity-feed cards.
2. **Communicate status and severity the Classic Mac way**:
   - Use **classic Mac icons** (Note / Caution / Stop / AppleShare / classic 16×16 or 32×32 icons) and crisp black Charcoal/Geneva text on standard beveled Platinum chrome (`#DDDDDD` surfaces, CDEF 21 window headers/placards, `#FFFFFF` beveled list/text wells, `#000000` text).
3. **Restrict the Appearance Manager accent color to authentic Mac OS 8/9 uses**:
   - Use it strictly for selection highlights, progress bars, focus rings, and active bevel accents — **never** for background fills or colored headings.
4. **Match real Mac OS 8.5–9 system conventions**:
   - Follow Finder, Chooser, Get Info, Control Panels, and AppleShare IP 6.x patterns: multi-column Geneva lists with beveled headers, classic group boxes, tab wells, right-aligned Charcoal field labels, and standard dialog button bars.
5. **Enforce during screenshot inspection**:
   - When visually inspecting PR screenshots, explicitly check for and reject any non-Platinum or modern-web styling before opening or merging.
6. **Settings Tabs — Layout, No Live-Status Footers & Monitor/Activity Separation**:
   - **Settings tabs are for configuration only** — **NEVER** place live-status, active-session, listening-port, or packet/request-counter footers at the bottom of Settings tabs (`Sources/AfterTalkGUI/Screens/Settings/Settings*Tab.swift`). Live metrics, runtime lists, queues, leases, and logs belong exclusively in each service's dedicated Classic Mac OS 9 Monitor/Activity window (with a concise status subtitle and `Activity…` / `Show …` button in the top `ServiceHeaderBar` — e.g. `Mounted Volumes`, `AppleShare Activity`, `Printers`, `AppleTalk Tools`, `Retro Proxy Log`, `NetBoot Activity`, `ARAP Activity`, `MCP Activity`).
   - Place scrolling tables/lists (`Shared Volumes`, `NetBoot Images`, `Ports`, `AURP Tunnels`, etc.) at the bottom of Settings panes so they stretch naturally to fill remaining vertical height; put multi-field add/edit editors in `PopupModal`s (`List -> Add.../Edit... -> Modal`) rather than sprawling inline forms.
7. **Inline UI Text Delimiters**:
   - Always use commas (`", "`) as inline UI text delimiters in labels, status bars, subtitles, tooltips, inspector details, and table cells — **never** middots (`" · "`) or bullets (`" • "`) as inline separators (no mixing commas and middots).
8. **Consistent Dialog & Modal Footers (`DialogButtonBar`)**:
   - **No horizontal `Separator()` above the bottom button bar** on standard dialogs and modals (authentic Classic Mac OS 8/9 HIG; reserve the full-bleed etched bottom navigation strip strictly for multi-step **Setup Assistant**). Keep internal dividers only between distinct body sections.
   - Always use `DialogButtonBar` (uniform `12pt` top spacing, `12pt` inter-button spacing, automatic `3pt` default-button ring clearance) and uniform `12pt` dialog `WindowPadding` (`Window(style: .dialog)` and `PopupModal` set it).
   - Use `Window(style: .dialog)` or `PopupModal` (with pinned min/max width) for non-resizable forms so there is never dead empty space below buttons.
   - Every dismissible modal (`PopupModal` / dialog) must display a working top-left Platinum close box (`[ ]`).
9. **Remote Management & Browser `/admin/` Rules**:
   - **NEVER** use the term `"air-gapped"` anywhere in Remote Management UI copy.
   - Keep Direct LAN WebSocket (`wss://`) **completely hidden from Browser `/admin/`** (browsers block `ws://` via Mixed Content on HTTPS origins and reject self-signed `wss://` with no JS certificate-pinning API; Browser `/admin/` is P2P WebRTC only). On native macOS/Linux, use automatic **TOFU** (`TrustCertificateDialog` with `View Certificate...`), never manual TLS fingerprint entry.
   - Simplify admin pairing copy to `"Admin Key:"` (accepting pasted `aftertalk://admin/...` deep links silently).

### One way to make each UI element
**IMPORTANT**: Each element below has one shared implementation, which owns its look and behavior. Use it, and change it there when it needs to look or act differently. **NEVER** draw a second version. `Tests/AfterTalkGUITests/OneWayTests.swift` fails the build for other ways to make them.

| Element | Use | Owns |
|---------|-----|------|
| Tooltip | `.tooltip("...")` on a widget, `Tooltip.show(_:at:)` for something drawn on a `Canvas` | Pale yellow style, padding, maximum width and wrapping, placement, and no tooltips in a window without focus |
| Window, dialog | `Window(style:)`; `PopupModal` for a dialog inside a window | Title bar, close box, 12pt dialog padding, fixed or resizable size |
| Alert (question, warning, error) | `Alert`, shown by `AlertWindow` or `AlertModal` | Icon, button order, Cancel as the default next to a risky action |
| Dialog buttons | `DialogButtonBar` with `DialogButton`s | Spacing, default ring, Return and Escape |
| Small button (banner, Quick Look title bar) | `CompactButton` | Geneva label, height, smallest width, spacing |
| Banner | `PlatinumBanner` | Etched strip, icon, text, buttons at the right |
| Toolbar button, segmented switch, stepper | `PlatinumBevelButton`, `SegmentedControl` | Bevels, pressed and disabled looks, icon or short text, arrow and menu |
| List with columns | `ListTable` with `ListTableRow` | Header, sorting, row height, selection and stripes |
| List without columns | `PlainList`, with `PlainListIcon` before the text | Geneva rows, spacing, a highlight that reaches the border, the text for an empty list |
| Buttons below a list | `ListButtonBar` | Add..., Edit..., Remove in this order at the left, others at the right |
| Text field | `InputText`, `InputTextMultiline`, with `hint:` for the gray text | Well, focus ring, placeholder |
| Text to read and copy | `SelectableText`; `HighlightedTextView` for code | Drag, double click and Shift-click to select, Cmd+C, Cmd+A, right-click menu with Copy, so no Copy button |
| Label and value | `FieldLabel`, `LabelValueRow` | Small Charcoal label, right-aligned, Geneva value |
| Error under a field | `ErrorText` | Small Stop icon with black Geneva text |
| Emoji | `EmojiButton` with an `EmojiInput` beside a text field. Text needs nothing: all `AppFonts` have the pictures | Palette, search, putting the picked one at the cursor, `:tada:` |
| Status light | `StatusDot`, or `StatusDot.draw` on a `Canvas` | Pixel shape and colors |
| Menu bar | `Screens/AppMenuBar.swift`, once for the Mac and the web demo | Items, shortcuts, check marks, what is enabled |
| Menu in a window | `Menu` and `MenuItem` | Highlight, separators, submenus |
| Tabs | `PlatinumTabView` | Tab shape and pane |
| Text cut to a width | `TextFit` | The ellipsis, at the end or in the middle |
| Color as one number | `IM_COL32`; `UI.blendedU32` to mix two | Byte order |

### Linux GUI & Headless Wayland Testing (Sway)
To build `AfterTalkGUI` on Linux and verify native Wayland multi-window (`SDL_VIDEODRIVER=wayland`, `xdg_shell`, zero-config Sway auto-floating for fixed-size windows, overflowing `xdg_popup` menus, and a live `grim` compositor screenshot):

```bash
# On macOS (runs Ubuntu 24.04 + Swift 6.4 + cached SDL3 + headless Sway in Docker):
./scripts/test-wayland-headless.sh --docker --out /tmp/wayland-sway-multiwindow.png

# Directly on Linux (with SDL3, sway, grim, Mesa installed):
./scripts/test-wayland-headless.sh --out /tmp/wayland-sway-multiwindow.png
```

GitHub Actions runs this automatically on every PR in the `Linux GUI & Headless Wayland (Sway)` job and uploads the `grim` capture as the `wayland-sway-screenshot` artifact.

### Swift Installation on Linux - Agent MUST Install If Missing
**CRITICAL**: If Swift is not installed or the wrong version is present:
1. **DO NOT** tell the user Swift needs to be installed - **INSTALL IT YOURSELF**
2. **DO NOT** use apt/apt-get - Swift is not available via apt
3. **MUST** install Swift **6.4 or higher** - older versions WILL NOT WORK
4. Follow the exact steps in "Installing Swift on Linux" below

---

## Build Requirements

- **Swift 6.4+** required (CI builds with 6.4.4; 6.2 fails with strict-memory-safety errors)
- **macOS**: Native build with Swift 6.4 toolchain (or the Xcode that includes it)
- **Linux**: Swift 6.4+ (Ubuntu 22.04 or later)
  - EtherTalk requires root privileges for raw packet access (AF_PACKET sockets)

### Installing Basic Utilities on Linux (Cloud Environments)

**AGENT INSTRUCTIONS**: Some cloud environments (e.g., Claude Code cloud) may be missing basic Unix utilities. If `grep`, `head`, `tail`, etc. are not found, install them:

```bash
apt-get update && apt-get install -y coreutils grep
```

- `coreutils` provides: `head`, `tail`, `cat`, `ls`, `cp`, `mv`, `wc`, etc.
- `grep` provides: `grep`

### Installing Swift on Linux

**AGENT INSTRUCTIONS**: If `swift --version` shows Swift is missing or < 6.4, run these commands yourself:

```bash
# Download Swift 6.4.4 (Ubuntu 24.04 x86_64)
cd /tmp
curl -LO https://download.swift.org/swift-6.4.4-release/ubuntu2404/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE-ubuntu24.04.tar.gz
tar xzf swift-6.4.4-RELEASE-ubuntu24.04.tar.gz
export PATH=/tmp/swift-6.4.4-RELEASE-ubuntu24.04/usr/bin:"$PATH"
swift --version  # MUST show 6.4.x
```

**CRITICAL**: The version number in the URL and path **MUST be 6.4.x or later** (e.g., 6.4.4, the version CI uses). Older versions do not build the project.

**For other platforms**: https://www.swift.org/install/linux/

### Building the Project

```bash
swift build              # Debug build
swift build -c release   # Release build
swift test               # Run tests
```

The binary will be at `.build/debug/aft` (or `.build/release/aft`).

---

## CLI Command Structure

```
aft [--log-level debug] <command> [subcommand] [options]
```

**Commands:**
- `talk` - AppleTalk network operations
  - `discover` - Discover servers via NBP
  - `resolve <address>` - Resolve AppleTalk address to MAC via AARP
- `afp` - AFP client & server operations
  - `connect` - Connect to an AFP server (supports `--password-stdin` or `AFTERTALK_PASSWORD`)
  - `serve` - Serve a local directory over EtherTalk/ASP AFP 2.x (`Sources/AFPServer`)

**Additional macOS targets:**
- `AfterTalkGUI` - Classic Mac OS Platinum Finder/Chooser GUI (`SwiftImGui` + Metal)
- `AfterTalk` / `AfterTalkFS` / `AfterTalkHelper` - Native macOS SwiftUI app, FSKit extension, and privileged XPC helper daemon (XcodeGen via `project.yml`)

---

## Transport Protocols and Testing

The `aft` CLI supports the following transport protocols:

### 1. TCP/DSI (Default)
AFP over TCP/IP using DSI (Data Stream Interface) on port 548.

```bash
.build/debug/aft afp connect --host <server-ip> --user <username> --password-stdin
```

**Status**: Fully working

### 2. EtherTalk (Raw Ethernet)
Raw AppleTalk frames over Ethernet using BPF. Communicates directly with Classic Mac systems.

```bash
# Always discover servers first to get current addresses
.build/debug/aft talk discover
# Example output: Mac7:AFPServer:* (65280.226.254)

# Connect using discovered address
.build/debug/aft afp connect --transport ethertalk --interface vmenet0 \
  --host <address-from-discover> --user <username> --password-stdin
```

**Status**: Fully working

**Note**: vmenet virtual interfaces don't require elevated privileges. Physical interfaces may need sudo.

### Test Servers

| Server | Transport | Notes |
|--------|-----------|-------|
| Mac7 | EtherTalk | Local test VM (supply credentials via `AFTERTALK_PASSWORD` or `--password-stdin`) |
| Mac9 | EtherTalk, TCP | Local test VM (supply credentials via `AFTERTALK_PASSWORD` or `--password-stdin`) |

### Common Test Commands

```bash
# Discover available servers
.build/debug/aft talk discover

# Test connection with directory listing (redirect output!)
.build/debug/aft --log-level debug afp connect \
  --transport ethertalk --interface vmenet0 \
  --host <address> --user <username> --command "ls" \
  > /tmp/test.log 2>&1 && echo "SUCCESS" || echo "FAILED"

# Test file operations
.build/debug/aft afp connect --transport ethertalk --interface vmenet0 \
  --host <address> --user <username> \
  --command "get SomeFile.txt /tmp/downloaded.txt"

.build/debug/aft afp connect --transport ethertalk --interface vmenet0 \
  --host <address> --user <username> \
  --command "put /tmp/local.txt RemoteFile.txt"
```

### Analyzing Debug Logs

```bash
grep -i "error\|fail\|timeout" /tmp/test.log
grep -c "enumerate" /tmp/test.log          # Count enumerate packets
grep "ATP\|TReq\|TResp" /tmp/test.log | head -20  # ATP transaction flow
```

---

## FSKit Extension (macOS Finder Integration)

The FSKit extension (`AfterTalkFS`) provides native Finder integration for AFP volumes. For isolated live testing inside a dedicated macOS UTM VM (without disturbing the host's `/Applications/AfterTalk.app` or `/Library/LaunchDaemons/`), see [`docs/testing/MACOS_VM_TESTING.md`](docs/testing/MACOS_VM_TESTING.md).

### Architecture

The FSKit extension (`AfterTalkFS.appex`) cannot make network connections directly due to sandbox restrictions. It communicates via XPC to `AfterTalkHelper`, which runs as a **launchd daemon** in the system namespace.

```
FSKit Extension (fskitd namespace) ──XPC──> AfterTalkHelper (system daemon) ──TCP──> AFP Server
```

**Why daemon, not agent?** FSKit extensions run under `fskitd` which is in the system/global bootstrap namespace. Launchd agents (user namespace) are invisible to fskitd. Only daemons in `/Library/LaunchDaemons/` are accessible.

### Prerequisites
1. **AfterTalkHelper daemon must be running** - installed via `scripts/install-daemon.sh`
2. **Extension must be enabled** in System Settings

### Build and Install

```bash
# Generate the Xcode project from project.yml (AfterTalk.xcodeproj is gitignored)
xcodegen generate

# Build
xcodebuild -project AfterTalk.xcodeproj -scheme AfterTalk -configuration Debug build

# Install
rm -rf /Applications/AfterTalk.app
cp -R ~/Library/Developer/Xcode/DerivedData/AfterTalk-*/Build/Products/Debug/AfterTalk.app /Applications/

# Reset extension registration
pkill -9 fskit_agent
pluginkit -a /Applications/AfterTalk.app/Contents/Extensions/AfterTalkFS.appex
```

### Enable Extension (REQUIRED after every build)

**CRITICAL**: After installing a new build, you MUST toggle the extension off then on in:
**System Settings > General > Login Items & Extensions > File System Extensions**

The extension UUID changes with each build. Mount will fail with "File system named aft not found" until this is done.

### Mount Command

```bash
mkdir -p /tmp/afpmount
# NOTE: If you get "Stale NFS file handle", use a different path (e.g., /tmp/afp2)

# Connect directly to AFP server (helper daemon handles the connection; credentials read from Keychain)
mount -F -t aft "aft://<username>@<server-ip>:548/" /tmp/afpmount
open /tmp/afpmount
umount /tmp/afpmount
```

### Troubleshooting

| Error | Fix |
|-------|-----|
| `File system named aft not found` | Toggle extension off/on in System Settings |
| `invalid file system` | **Use a different mount point path** (e.g., `/tmp/afp2` instead of `/tmp/afpmount`) - stale mount points cause this |
| `Resource busy` | `sudo pkill -9 fskitd` |
| `NIOConnectionError` | Launch AfterTalk.app |
| `Stale NFS file handle` | Use different mount point |
| `Couldn't communicate with helper` | Daemon not running or XPC issue - check daemon status |
| `extensionKit.errorDomain error 2` | Extension blocked by system policy or crashing - check crash logs |

```bash
# Nuclear reset
sudo pkill -9 fskitd
pkill -9 fskit_agent
# Then toggle extension in System Settings
```

### FSKit Extension Crash Logs

**CRITICAL**: When the extension fails silently, CHECK CRASH LOGS FIRST:

```bash
# List recent FSKit extension crashes
ls -lt ~/Library/Logs/DiagnosticReports/ | grep -i aftertalk | head -5

# View most recent crash (look for "faultingThread" and stack trace)
head -100 ~/Library/Logs/DiagnosticReports/AfterTalkFS-*.ips | tail -1
```

**Common crash causes:**
- `LoggingSystem.bootstrap` called twice → assertion failure
- XPC connection issues → check daemon is running as root

### Extension Registration Checks

```bash
# Check if extension is registered with pluginkit
pluginkit -m -v | grep -i aftertalk
pluginkit -m -p com.apple.fskit.fsmodule

# Check if extension is blocked by system policy
spctl --assess -vvv /Applications/AfterTalk.app/Contents/Extensions/AfterTalkFS.appex
# If "rejected" → clear quarantine:
sudo xattr -rd com.apple.quarantine /Applications/AfterTalk.app
```

### XPC Helper Daemon

The FSKit extension communicates with AfterTalkHelper via XPC. The helper must run as a **launchd daemon** (not agent) because fskitd runs in the system namespace.

```bash
# Check daemon status
sudo launchctl list com.codebutler.aftertalk.helper
ps aux | grep AfterTalkHelper  # Should show running as root

# Check daemon plist exists
ls -la /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist

# Restart daemon
sudo launchctl unload /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist
sudo launchctl load /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist
```

### Full Reset Procedure

When mount completely fails:

```bash
# 1. Kill all related processes
sudo pkill -9 AfterTalkHelper
sudo pkill -9 fskitd
pkill -9 fskit_agent

# 2. Reinstall app
sudo rm -rf /Applications/AfterTalk.app
sudo cp -R ~/Library/Developer/Xcode/DerivedData/AfterTalk-*/Build/Products/Debug/AfterTalk.app /Applications/
sudo xattr -rd com.apple.quarantine /Applications/AfterTalk.app

# 3. Re-register extension
pluginkit -a /Applications/AfterTalk.app/Contents/Extensions/AfterTalkFS.appex

# 4. Reload daemon
sudo launchctl unload /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist 2>/dev/null
sudo launchctl load /Library/LaunchDaemons/com.codebutler.aftertalk.helper.plist

# 5. Toggle extension in System Settings → General → Login Items & Extensions → File System Extensions

# 6. Test mount
mount -F -t aft "aft://<username>@<server-ip>:548/" /tmp/afptest
```

### FSKit Implementation Notes

1. **xattrs**: Don't implement `supportedXattrNames(for:)` - let FSKit call `xattrs(of:)` instead
2. **AFP Bitmap**: Must include `.parentDirID` or `openFork` fails with "object not found"
3. **FinderInfo**: Only report in `xattrs(of:)` if non-nil; throw `ENOATTR` if missing
4. **Debugging**: Use `logger.fault()`, view with: `/bin/bash -c 'log show --predicate "subsystem == \"com.aftertalk.fs\"" --last 30s'`
5. **Auto-reconnection**: Connection errors trigger automatic reconnect; open forks are cleared

---

## Protocol Implementation Notes (Hard-Won Knowledge)

These bugs were discovered by comparing packets byte-for-byte against working Mac OS 9 traffic.

### AFP Version String Format
- **Classic AppleTalk** (System 7-9): `"AFPVersion 2.1"`
- **DSI/TCP** (Mac OS 9 TCP/IP): `"AFP2.1"`

**Critical**: Use the **exact string the server advertises** in FPLogin.

### ATP Control Byte (TReq)
- Correct: `ctrl = 0x60` (TReq + XO)
- Wrong: `ctrl = 0x70` (TReq + XO + EOM)

EOM bit is only for TResp packets, not TReq.

### ASP Sequence Numbers
Start at 0, not 1. Use post-increment.

### 2-Way Randnum Password Encryption
The password key must be **shifted left one bit** before use as DES key:

```swift
// 68000 LSL instruction
for i in 0..<keyBytes.count {
    keyBytes[i] = keyBytes[i] << 1
}
```

Example: `"password"` → `70 61 73 73 77 6f 72 64` → `e0 c2 e6 e6 ee de e4 c8`

Regular Randnum Exchange does NOT shift - only 2-Way Randnum.

### ASP Write Flow
- AsyncStream for WriteContinue requests (event-driven, no polling)
- TaskGroup with two tasks: one handles WriteContinue, other waits for response
- BPF has 1ms read timeout providing natural pacing
- BPF errors are permanent failures - exit loop, don't retry

---

## Documentation Index

### AppleTalk/AFP Specs
| Topic | File |
|-------|------|
| Protocol overview | `docs/specs/appletalk/Introduction_to_AppleTalk.txt` |
| AFP commands | `docs/specs/appletalk/Inside_AppleTalk_Second_Edition_1990_Chapter13_AppleTalk_Filing_Protocol.txt` |
| AFP 2.1 extensions | `docs/specs/appletalk/AppleTalk_Filing_Protocol_Version_2.1.txt` |
| ASP sessions | `docs/specs/appletalk/Inside_AppleTalk_Second_Edition_1990_Chapter11_AppleTalk_Session_Protocol.txt` |
| ATP transactions | `docs/specs/appletalk/Inside_AppleTalk_Second_Edition_1990_Chapter09_AppleTalk_Transaction_Protocol.txt` |
| NBP name lookup | `docs/specs/appletalk/Inside_AppleTalk_Second_Edition_1990_Chapter07_Name_Binding_Protocol.txt` |
| EtherTalk/AARP | `docs/specs/appletalk/Inside_AppleTalk_Second_Edition_1990_Chapter02_AppleTalk_Address_Resolution_Protocol.txt` / `Chapter03` |

### Inside Macintosh (Driver Development)
| Topic | File |
|-------|------|
| Device drivers | `docs/specs/inside-macintosh/Devices/Device_Manager.txt` |
| LAP Manager | `docs/specs/inside-macintosh/Networking/LAP_Manager.txt` |
| Open Transport | `docs/specs/inside-macintosh/NetworkingOT/NetworkingOpenTransport.txt` |
| Memory Manager | `docs/specs/inside-macintosh/Memory/Memory_Manager.txt` |

---

## SwiftImGui Declarative UI Framework

### Architecture
- SwiftImGui wraps Dear ImGui with a SwiftUI-inspired declarative API
- `Screen` protocol (like SwiftUI's `View`) — implement `@UIBuilder var body: Void`
- `@UIBuilder` is closure-based: `buildExpression` renders components immediately when the closure is evaluated
- Container components (`Window`, `Child`, `PopupModal`) store `() -> Void` closures, evaluate them at render time between Begin/End — this is what makes modifiers work correctly
- Pre-modifiers (`.styleColor`) work because the builder renders the FINAL `ModifiedComponent`, not the unwrapped base
- `.render()` is only called on top-level `Screen` instances in main.swift — never on individual components

### Coding Rules for App Code
- **FOLLOW** [Classic Mac OS 8/9 Platinum Visual Design Rules (HIG)](#classic-mac-os-89-platinum-visual-design-rules-hig) — period-authentic Appearance Manager chrome only, never modern web/Electron styling
- **NEVER** call `ImGui.` APIs directly — always use the declarative component wrapper (`Canvas` for custom `ImDrawList` pixel rendering)
- **NEVER** use `imgui_` helper functions — use `TextDisabled`, `TextWrapped` components
- **NEVER** call `.render()` on a UIComponent — if you think you need it, you're in the wrong context
- **NEVER** make a component a free function to avoid `.render()` — always use a struct conforming to `UIComponent` or `Screen`
- **NEVER** conditionally insert transient status/feedback text rows into forms or Settings tabs (causes layout shift); use fixed-width in-place button confirmation (e.g. `"Copied!###id"`) or the existing pane header subtitle
- All screens and dialogs should conform to `Screen` protocol
- Layout is explicit single-pass ImGui: items stack vertically by default; use `SameLine(spacing:)` (or `FormGrid` / `DialogButtonBar`) for horizontal placement
- Attach window geometry (`size:`, `position:`, `minSize:`, `maxSize:`, `contentSize:`) directly on `Window(...)` / `PopupModal(...)`
- For hit testing, use `TapArea` — it handles window occlusion automatically via InvisibleButton
- For popup triggers, use `OpenPopupTrigger(name, trigger: $binding)`

### How Components Render (IMPORTANT)
- Components render **only** inside `@UIBuilder` closures — `buildExpression` calls `.render()` automatically
- If your code is imperative, **make it a `@UIBuilder` function**: `@UIBuilder func foo() -> Void { }`
- If a `@UIBuilder` context doesn't exist, **create one** — don't add `.render()`
- Top-level `Screen` instances in main.swift are the ONLY place `.render()` is called directly
- New components are structs conforming to `UIComponent` — never free functions

### Common Mistakes (DO NOT REPEAT)
```swift
// WRONG: calling .render() on a component
Button("OK") { ... }.render()

// WRONG: using Raw {} for code that has declarative equivalents
Raw { ImGui.Spacing(); ImGui.Separator() }

// WRONG: using ImGui API directly
ImGui.TextUnformatted("hello", nil)

// WRONG: making a component a free function
func Icon(...) { IconRenderer.drawIcon(...) }

// CORRECT: component inside @UIBuilder body
@UIBuilder var body: Void {
    Button("OK") { ... }
    Spacing()
    Separator()
    Text("hello")
    Icon(for: item, size: 32, cache: cache)  // struct UIComponent
}

// CORRECT: imperative method becomes @UIBuilder
@UIBuilder func renderControls() -> Void {
    Text("Label:").alignTextToFramePadding()
    SameLine(spacing: 8)
    InputText("##field", text: $value)
}
```

### Input Handling
- `TapArea` handles occlusion automatically — never use `IsMouseClicked` for custom hit testing
- `IsItemHovered + IsMouseDoubleClicked` after Selectable/Button is safe (item-scoped)
- Use `.onDoubleClicked {}` modifier for double-click on widgets
- Keyboard shortcuts must be gated on `IsWindowFocused(RootAndChildWindows)`
- Scroll wheel viewport fix: `imgui_impl_osx.mm` updates mouse position/viewport in scroll handler

### Component Quick Reference

| ImGui API | SwiftImGui Component |
|-----------|---------------------|
| `ImGui.Begin/End` | `Window(name, open:, flags:) { }` |
| `ImGui.BeginChild/EndChild` | `Child(id, size:, childFlags:) { }` |
| `ImGui.BeginPopupModal/EndPopup` | `PopupModal(name, flags:) { }` |
| `ImGui.Button` | `Button(label, size:) { action }` |
| `ImGui.TextUnformatted` | `Text(string)` |
| `ImGui.TextWrapped` | `TextWrapped(string)` |
| `ImGui.TextDisabled` | `TextDisabled(string)` |
| `ImGui.InputText` | `InputText(id, text: $binding)` |
| `ImGui.Separator` | `Separator()` |
| `ImGui.Spacing` | `Spacing()` |
| `ImGui.SameLine` | `SameLine(offsetFromStartX:, spacing:)` |
| `ImGui.Dummy` | `Dummy(size:)` |
| `ImGui.SetCursorPosX/Y` | `SetCursorPosX(x)` / `SetCursorPosY(y)` |
| `ImGui.SetCursorPos` | `SetCursorPos(pos)` |
| `ImGui.SetNextWindowSize` | `Window(name, size:, sizeCondition:) { }` |
| Custom `ImDrawList` drawing | `Canvas(width:, height:) { dl, rect in }` |
| `ImGui.SetNextItemWidth` | `SetNextItemWidth(width)` |
| `ImGui.BeginDisabled/EndDisabled` | `BeginDisabled(cond) { }` |
| `ImGui.BeginGroup/EndGroup` | `Group { }` |
| `ImGui.Image` | `Image(textureID:, size:)` |
| `ImGui.ProgressBar` | `ProgressBar(fraction:, size:)` |
| `ImGui.RadioButton` | `RadioButtonInt(label, value: $binding, buttonValue:)` |
| `ImGui.Checkbox` | `Checkbox(label, value: $binding)` |
| `ImGui.OpenPopup` | `OpenPopupTrigger(name, trigger: $binding)` |
| `ImGui.CloseCurrentPopup` | `CloseCurrentPopup()` |
| `ImGui.GetContentRegionAvail` | `ContentRegion { avail in }` |
| `ImGui.SetWindowFocus` | `SetWindowFocus(name)` |
| `ImGui.PushStyleColor/Pop` | `.styleColor(idx, color)` modifier |
| `ImGui.PushStyleVar/Pop` | `.styleVar(idx, val)` modifier |
| `ImGui.BeginTooltip` / `SetTooltip` | `.tooltip(string)` modifier (or `Tooltip.show` on a `Canvas`) |
| Custom hit testing | `TapArea(id, size:) { }.onTap { }.onDoubleTap { }` |
| `ImGui.Combo` | `Combo(id, currentItem: $binding, items:)` |

### Platform Fixes (Hard-Won Knowledge)
- **Window shadows**: Viewport windows need `window.hasShadow = YES` in `imgui_impl_osx.mm` (borderless NSWindows don't get shadows by default)
- **Scroll wheel routing**: `imgui_impl_osx.mm` scroll handler must update mouse position and viewport before dispatching wheel events, or scrolls go to wrong viewport
- **Get Info windows**: Use `NoResize` flag to prevent Platinum WDEF grow box/scroll gutters on dialog windows

---

In every new session, start with "🫡" so I know you read these instructions.

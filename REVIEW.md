# Review instructions

These instructions apply to code reviews only. Project-wide rules live in `AGENTS.md`.

AfterTalk parses decades-old network protocols, disk images and archives, and runs servers, a privileged helper and a remote admin channel. Treat every pull request as both a correctness review and a security review.

## What Important means here

Mark a finding Important when it would:

- crash, hang or exhaust memory from bytes that came off the network, a serial line or a file
- lose or corrupt user data, including resource forks, Finder info, type and creator codes, and a write interrupted by a disconnect
- let someone read, write or run something they should not
- expose a password, key, invite code or personal data
- break interoperability with a real Classic Mac OS client or server
- block Swift's cooperative thread pool, deadlock, or race on shared state

Style, naming and refactoring suggestions are Nit at most.

## Security checks

Untrusted input: packets, HTTP and HTML fetched by the Retro Proxy, archives, disk images, resource forks, P2P signaling, and MCP tool arguments.

- **Parsing:** lengths, offsets and counts from input are bounds-checked before slicing, allocating or looping. Integer conversions and arithmetic on them cannot trap. Decompression, recursion and reassembly have limits.
- **Paths:** file names from AFP clients, archives, TFTP and remote file transfers cannot escape the shared volume, output folder or `allowed_browse_roots`, including through `..`, `:` and `/` translation, or symlinks.
- **Authentication:** guest, read-only and admin access are enforced on the server for every operation, not only at login or in the interface. Secret comparisons are constant-time, and admin invites stay single-use.
- **Exposure:** a new listener states which address it binds to. Anything reachable beyond localhost by default needs a reason in the pull request.
- **Privileged helper:** `Sources/AfterTalkHelper` runs as root. Check who can call each XPC method and what the arguments can reach.
- **MCP:** tools that change files, send input or control a Mac go through the existing approval flow.
- **Subprocesses:** arguments are passed as an array, never built into a shell string.
- **Secrets:** nothing sensitive reaches logs, crash reports, telemetry, command-line arguments or committed files.
- **P2P and routing:** the isolation rules in section 7 of `docs/P2P_PROTOCOL.md` still hold.
- **GitHub Actions:** untrusted pull request text is not interpolated into a script, permissions are minimal, and fork code never runs with secrets.

Classic protocols require weak cryptography such as DES and cleartext passwords. Do not report its presence where the protocol calls for it. Do report it when it is used for something new, chosen when a stronger method was available, or enabled without the user knowing.

## Correctness checks

- A wire format change cites its specification or a finding in `docs/reverse-engineering/`. A mock client and server agreeing with each other does not prove compatibility.
- Bug fixes come with a test that would fail without the fix.
- Logic shared by the CLI, desktop app and MCP server lives in one library target.

## Evidence

Give the `file:line` and the input or sequence of events that triggers each Important finding. If you cannot describe a trigger, leave the finding out or say what is uncertain.

## Skip

- Vendored code: `Packages/SwiftImGui/Sources/CImGui/imgui/`, `Packages/CLibDataChannel/` and `scripts/wasm/demo/vendor/`, unless the pull request changes how it is built or updated
- Specification text and scans in `docs/specs/`
- Images, fonts and other binary assets
- Anything the compiler or an existing CI check already reports

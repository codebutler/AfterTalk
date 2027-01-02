# AfterTalk P2P AppleTalk Protocol Specification

This document is the implementer-grade wire and architecture specification for **AfterTalk P2P** (`aftertalk.v1`): serverless, end-to-end encrypted AppleTalk peering across the public Internet with full byte-for-byte interoperability between native Swift nodes (`AfterTalkCLI`, `AfterTalkGUI`, `AfterTalkMCP` on macOS/Linux) and browser WebAssembly nodes (`/demo/`).

Every cryptographic derivation, Nostr event envelope, JSON schema, WebRTC DataChannel parameter, DDP framing offset, scheduler rule, and router isolation invariant in this specification is grounded directly in the reference implementations:

| Layer | Native Swift (`Sources/`) | Browser / WASI (`scripts/wasm/demo/`, `Sources/AfterTalkGUI/WASI/`) |
| --- | --- | --- |
| **Keys, signed and sealed messages, records** | `Sources/HybridCrypto/`, `Sources/CPostQuantum/` | `scripts/wasm/crypto/hybrid.mjs` |
| **Identity, Bech32, BIP-340** | `Sources/AppleTalkP2P/P2PIdentity.swift`, `P2PIdentity+PeerCode.swift` | `scripts/wasm/demo/p2p-crypto.mjs`, `scripts/wasm/crypto/bech32.mjs`, `scripts/wasm/crypto/nostr.mjs` |
| **Trust Store & AFP Share ACLs** | `Sources/AppleTalkP2P/TrustStore.swift`, `Sources/AFPServer/AFPServerConfig.swift`, `Sources/AFPServer/AFPServerTransport.swift` | `Sources/AppleTalkP2P/TrustStore.swift` (compiled into WASI) |
| **Nostr / Trystero Signaling** | `Sources/AppleTalkP2P/SignalingModels.swift`, `Sources/AppleTalkP2P/P2PMessages.swift`, `Sources/AppleTalkP2P/TrysteroSignaling.swift` | `scripts/wasm/demo/p2p-nostr.mjs`, `scripts/wasm/demo/p2p-crypto.mjs` |
| **WebRTC DataChannel Transport** | `Sources/AppleTalkP2P/WebRTCDataChannelTransport.swift`, `Sources/AppleTalkP2P/PeerTransportModels.swift`, `Sources/AppleTalkP2P/PeerTransport.swift` | `scripts/wasm/demo/p2p-bridge.mjs` |
| **Bridge, Control Channel & Filter** | `Sources/AppleTalkP2P/P2PAppleTalkBridge.swift` | `Sources/AppleTalkP2P/P2PAppleTalkBridge.swift` (compiled into WASI), `scripts/wasm/demo/p2p-bridge.mjs` |
| **Low-Latency DDP Priority Queue** | `Sources/AppleTalkP2P/P2PGameModeScheduler.swift` | `Sources/AppleTalkP2P/P2PGameModeScheduler.swift` (compiled into WASI) |
| **Network Number Remapping** | `Sources/AppleTalkP2P/NetworkNumberRemapper.swift` | `Sources/AppleTalkP2P/NetworkNumberRemapper.swift` (compiled into WASI) |
| **Orchestration & WASI Bridge** | `Sources/AppleTalkP2P/P2PManager.swift`, `P2PManager+Trust.swift`, `P2PManager+LANBridge.swift` (both builds), `P2PManager+Signaling.swift`, `P2PManager+Links.swift` | the same shared files, `Sources/AppleTalkP2P/P2PManager+Browser.swift`, `Sources/AfterTalkGUI/WASI/WASIVNetBridge.swift`, `Sources/AfterTalkGUI/WASI/WASIVirtualEnvironment.swift`, `scripts/wasm/demo/aftertalk-host.mjs` |
| **Router Exterior Port & Isolation** | `Sources/AppleTalkRouter/AppleTalkRouter+Forwarding.swift`, `Sources/AppleTalkRouter/AppleTalkRouter+Exterior.swift`, `Sources/AppleTalkRouter/RouterConfiguration.swift` | `Sources/AppleTalkRouter/AppleTalkRouter+Forwarding.swift`, `Sources/AppleTalkRouter/AppleTalkRouter+Exterior.swift`, `Sources/AppleTalkRouter/EtherTalkRouterPort.swift` (safe `.softSeed` `wasm0` bridge) |
| **Lobby** | `Sources/AfterTalkChat/Lobby/` | |
| **Golden Vectors & Interop Tests** | `Tests/AppleTalkP2PTests/AppleTalkP2PTests.swift`, `Tests/AppleTalkP2PTests/LiveP2PIntegrationTests.swift`, `Tests/AppleTalkP2PTests/P2PWebDemoWasm0BridgeTests.swift` | `scripts/wasm/demo/p2p-crypto.test.mjs`, `scripts/wasm/demo/p2p-nostr.test.mjs`, `scripts/wasm/demo/p2p-bridge.test.mjs`, `scripts/wasm/demo/verify-p2p-interop.mjs` |

---

## 1. Overview & Design Goals

AfterTalk P2P lets Classic Macs and modern AfterTalk nodes share AppleShare volumes, Classic printers (PAP), Chooser discovery (NBP), Echo probes (AEP), and AppleTalk LAN games (e.g., Marathon, Bolo, Spectre) across NATs and the Internet without central servers, port forwarding, or manual network-number coordination.

Core design goals:

1. **Zero Central Infrastructure (Serverless Signaling):** Rendezvous uses standard public NIP-01 Nostr WebSocket relays (`wss://`), matching Trystero's topic-isolation pattern. Relays see only ephemeral secp256k1 pubkeys, hashed topic tags, and AEAD ciphertexts; they never see IP addresses in public presence cards and cannot read Trust Inbox or SDP payloads.
2. **Pairwise Cryptographic Trust Model:** Every node holds a single persistent 32-byte master seed from which its hybrid signing and encryption keys, Bech32 peer code (`aft1...`), short fingerprint, and default virtual AppleTalk address are deterministically derived. Relationships are strictly pairwise (`Trusted Peer` or opt-in `Public Guest`), with per-peer service permissions, per-share AFP ACLs, and instant session revocation.
3. **DDP-Only Layer-3 Tunneling:** The P2P data plane carries raw AppleTalk Long-Header DDP datagrams (`13..599` bytes per datagram) over an unreliable, unordered WebRTC DataChannel (`"ddp"`), paired with a reliable, ordered JSON control channel (`"ctrl"`). Raw Ethernet broadcast noise (ARP, IPv4, IPv6, mDNS) and TCP/IP traffic are never tunneled over P2P.
4. **Native ↔ Browser Wire Compatibility:** Native Swift nodes use vendored `libdatachannel` (`libjuice` ICE/STUN/TURN + `CNIOBoringSSL` DTLS 1.2 + `usrsctp` SCTP/DCEP), while browser `/demo/` nodes use standard `WebSocket` + `RTCPeerConnection` (with zero Wisp proxy dependency). Both sides execute byte-identical crypto, Nostr framing, SDP glare resolution, and `"ddp"`/`"ctrl"` DataChannel framing.
5. **Post-Quantum Security:** Every signature and every key agreement combines an established elliptic-curve algorithm with a post-quantum one (§2.1), and AfterTalk encrypts its traffic itself instead of relying on DTLS (§4.4). Traffic recorded today therefore stays secret even if a quantum computer breaks elliptic curves later.
6. **Strict Router & GlobalTalk Isolation:** When bridged into `AppleTalkRouter`, `.p2p` exterior ports enforce unconditional exterior-to-exterior isolation (no `.p2p ↔ .p2p`, `.p2p ↔ .aurp`, or `.aurp ↔ .aurp` transit) and restrict LAN bridging strictly to directly connected local segments (`distance == 0 && nextIR == nil`), preventing accidental route leakage or forwarding across external Apple Internet Router / GlobalTalk networks.

---

## 2. Cryptographic Identities, Peer Codes & Trust Model

### 2.1 Persistent Node Identity & Key Derivation (`NodeIdentity`, `NodeKeys`)

All keys of a node are derived from one random **32-byte seed**, so a backup holds a single secret, and yet no two algorithms share a key.

Every key is a **hybrid** of a post-quantum algorithm of NSA's CNSA 2.0 family and an established elliptic-curve one. An attacker has to break both. There is one fixed set of algorithms and no negotiation, so nobody can talk two peers into a weaker one.

| Purpose | Algorithm | Specification |
| --- | --- | --- |
| Signatures | ML-DSA-65 and Ed25519 together | `MLDSA65-Ed25519-SHA512` in draft-ietf-lamps-pq-composite-sigs; FIPS 204; RFC 8032 |
| Key encapsulation | X-Wing: ML-KEM-768 and X25519 together | draft-connolly-cfrg-xwing-kem; FIPS 203; RFC 7748 |
| Encryption | AES-256-GCM | FIPS 197, SP 800-38D |
| Hashes, key derivation | SHA-256, HKDF-SHA256, HMAC-SHA256 | FIPS 180-4, RFC 5869, RFC 2104 |

ML-DSA and ML-KEM come from BoringSSL natively (`CPostQuantum`) and from `@noble/post-quantum` in the browser (`scripts/wasm/crypto/hybrid.mjs`).

- **Native persistence:** `~/.config/aftertalk/p2p_identity.json` (`0o600` permissions):
  ```json
  { "version": 1, "seedHex": "<64-lowercase-hex-chars>" }
  ```
  The file is created with these permissions, never widened afterwards. If it exists but cannot be read or decoded, the node reports the error and leaves the file alone; it must not replace the identity with a new one.
- **Browser persistence:** the seed is stored in IndexedDB (`DemoPersistenceStore` key `p2pIdentitySeedHex`). The page's JavaScript owns the keys and does all signing and encryption. The WebAssembly app only learns peer IDs.

Derivations from `seed` (32 bytes), where `derive(name) = HKDF-SHA256(IKM = seed, salt = "aftertalk.identity.v2", info = name, L = 32)`:

| Derived Artifact | Algorithm / Specification | Format / Range |
| --- | --- | --- |
| **ML-DSA-65 key** | `derive("mldsa65")` as the seed ξ of FIPS 204 algorithm 1 | 1952-byte public key |
| **Ed25519 key** | `derive("ed25519")` as the private key of RFC 8032 §5.1 | 32-byte public key |
| **X-Wing key** | `derive("xwing")` as the X-Wing seed | 1216-byte public key |
| **Relay key for the key card** (§3.2.1) | `derive("nostr-key-card")` as a secp256k1 secret key | 32 bytes |
| **Key bundle** | `ML-DSA-65 public key \|\| Ed25519 public key \|\| X-Wing public key` | 3200 bytes |
| **Canonical `peerID`** | `lowercase_hex(SHA256("aftertalk.peer-id.v2" \|\| bundle))` | 64 lowercase ASCII hex chars |
| **Short Fingerprint** | `H = SHA256(ID bytes)`; `UPPER_HEX(H[0..1]) + "-" + UPPER_HEX(H[2..3])` | `XXXX-XXXX` (e.g., `BBE8-1F10`) |
| **Default Virtual Network** | `H = SHA256("aftertalk.net.v1:" \|\| ID bytes)`; `10000 + (UInt16_BE(H[0..1]) % 55000)` | `UInt16` in `10000...64999` |
| **Default Virtual Node** | `H = SHA256("aftertalk.node.v1:" \|\| ID bytes)`; `1 + (H[0] % 253)` | `UInt8` in `1...253` |
| **Browser Default Display Name** | Strip non-hex ASCII chars from `fingerprint`, uppercase, take first 4 hex chars right-padded with `'0'` → `"AfterTalk-<4HEX>"` | `14` ASCII bytes (e.g., `AfterTalk-BBE8`; fits 31-byte NBP/AFP limit) |

The `peerID` is a hash of all public keys. Whoever knows it can check which keys belong to the peer, wherever they came from, and nobody can exchange one of them.

#### Cross-Language Golden Vector (`seed = 0x07 × 32`)

Verified identically in `Tests/AppleTalkP2PTests/` and `scripts/wasm/demo/p2p-crypto.test.mjs`:

- `seedHex`: `0707070707070707070707070707070707070707070707070707070707070707`
- `peerID`: `2906c0c1af3820f658a56acfa75c0c00891c669ad8ea68ad64adcfb025cf42f2`
- `peerCode`: `aft1qy5sdsxp4uuzpajc544vlf6upsqgj8rxntvw569dvjkulvp9eap0ycd95my`
- `fingerprint`: `BBE8-1F10`
- `defaultBrowserDisplayName`: `AfterTalk-BBE8`
- `defaultVirtualNetwork`: `44559`

### 2.2 Bech32 Peer Codes (`aft1...`) & Invite URIs

- **Encoding:** Standard BIP-173 Bech32 (NOT Bech32m; constant `1`), HRP `"aft"`, alphabet `qpzry9x8gf2tvdw0s3jn54khce6mua7l`, generator polynomial `[0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]`, 8-to-5 bit grouping with zero padding, 6-character checksum.
- **Payload (33 bytes):** the format byte `0x01`, then the 32 bytes of the `peerID`. The code has no room for the keys themselves (3200 bytes). A node that has only the code gets them from the peer's key card (§3.2.1).
- **Accepted Inputs in `parsePeerReference`:**
  1. Bech32 peer code (`aft1...`) or the 64-char hex `peerID`.
  2. Shareable Peer URI: `aftertalk://peer/aft1...`
  3. Single-Use Invite URI: `aftertalk://peer/aft1...?invite=<token>[&name=<displayName>]`
     - `token`: 16 cryptographically random bytes encoded as 32 lowercase hex chars (`OneTimeInviteToken`).
     - Default expiration: `7 days` (`604,800 s`; configurable via `aft p2p invite --expires-hours`).
     - Single-use: consumed and deleted from `TrustStore` immediately upon matching an incoming `trust_request`.

### 2.3 Passphrase-Protected Identity Backup (`.aftkey`)

Exported via `NodeIdentity.exportEncryptedBackup(passphrase:)` (GUI default filename `AfterTalk-Identity.aftkey`; CLI `aft p2p export --out <file> --passphrase-stdin` / `aft p2p import <file> --passphrase-stdin`):

```json
{
  "ciphertextHex": "<120-hex-chars: 12B nonce || 32B ciphertext || 16B GCM tag>",
  "fingerprint": "BBE8-1F10",
  "iterations": 100000,
  "kdf": "pbkdf2-hmac-sha256",
  "saltHex": "<32-hex-chars: 16 random salt bytes>",
  "version": 1
}
```

- **KDF:** RFC 2898 §5.2 PBKDF2-HMAC-SHA256 (`100,000` iterations on export; import clamps `iterations` to `1...1_000_000`), 16-byte random salt, 32-byte derived AES key.
- **Cipher:** AES-256-GCM (`AES.GCM.seal(seed, using: key)` with empty AAD), storing `sealed.combined` (`12B random nonce || 32B encrypted seed || 16B auth tag`) as lowercase hex.
- **Import validation:** Requires `version == 1`; wrong passphrase or tampered tag throws `P2PIdentityError.wrongBackupPassphrase`.

### 2.4 Trust Store, Roles, Permissions & AFP Share ACLs (`TrustStore`)

Persisted atomically at `~/.config/aftertalk/p2p_trust.json` (`version: 2`) with `0o600` permissions, containing `trustedPeers`, `pendingRequests`, `blockedPeers`, `inviteTokens`, `ignoredCooldownUntil`, `inboxMarks` (handled inbox messages, Section 3.4) and `peerKeys` (the key bundles of trusted and requested peers, checked against their IDs on every start). A file of another version or that cannot be decoded is kept as `p2p_trust.json.unreadable`.

#### Visibility & Request Privacy

| Enum | Raw Value | Semantics |
| --- | --- | --- |
| `PeerVisibility.unlisted` | `"unlisted"` | Never publishes to the public Directory. Fully active for Peer Codes, Invite URIs, and existing Trusted Peers. |
| `PeerVisibility.discoverable` | `"discoverable"` | Publishes signed Directory card with `accessMode = "approval"`. Strangers must request approval. |
| `PeerVisibility.publicOpen` | `"public"` | Publishes signed Directory card with `accessMode = "public"`. Strangers may connect immediately as restricted Public Guests. |
| `RequestPrivacyPolicy.directoryAndCodes` | `"directory_and_codes"` | Accepts incoming Trust Requests from Directory and Peer Codes. |
| `RequestPrivacyPolicy.codesAndInvitesOnly` | `"codes_only"` | Accepts Trust Requests made with a Peer Code or Invite Link. A Peer Code holds only the peer ID, which a Directory card also shows, so the node acts as `unlisted` whatever its visibility (`P2PNodeConfig.effectiveVisibility`): it publishes no Directory card and admits no Public Guests. It also ignores Trust Requests that say they come from the Directory (`viaDirectory`, Section 3.4), which only an old card can cause. Someone who learned the peer ID elsewhere can still ask. |
| `RequestPrivacyPolicy.paused` | `"paused"` | Silently ignores new non-invite, non-mutual incoming Trust Requests. |

#### Roles & Permissions (`PeerPermissions` → `PortForwardingPolicy`)

AfterTalk defines two distinct P2P peer roles:

1. **Trusted Peer (`TrustedPeerRecord` / `AFPSessionOrigin.p2pTrusted`):**
   - Explicitly approved (manually, via valid single-use `inviteToken`, or via mutual outgoing+incoming request shortcut).
   - `PeerPermissions` fields:
     - `allowAppleShare: Bool` (default `true`)
     - `allowPrinting: Bool` (default `false`)
     - `allowRouterBridge: Bool` (default `false`) — attaches a `P2PRouterPort` to `AppleTalkRouter` (`allowLocalLANBridge = true`).
   - Per-share overrides: `shareOverrides: [String: AFPShareAccessLevel]` (`"hidden"`, `"read_only"`, `"read_write"`).
2. **Public Guest (`AFPSessionOrigin.p2pPublicGuest`):**
   - Ephemeral session permitted only while the host's `visibility == .publicOpen` and the peer is not blocked.
   - Fixed permissions (`PeerPermissions.publicGuest`): `allowAppleShare = true`, `allowPrinting = false`, `allowRouterBridge = false` (`PortForwardingPolicy.publicGuest` always forces `allowLocalLANBridge = false` and `isPublicGuest = true`).
   - At most **16** guests are served at once. A guest whose link is not up within **60 seconds** is dropped. All guests are disconnected when visibility changes from Public. A connected guest that becomes a Trusted Peer gets a new session, because permissions, bridging and AFP origin are fixed when a session starts.
   - A node that visits a Public peer without being Public itself serves nothing to that peer: only answers to its own requests come in.

#### Incoming Trust Request Disposition Order (`TrustStore.recordIncomingRequest`)

1. **Blocked (`blockedPeers`):** return `.ignored` immediately.
2. **Already Trusted (`trustedPeers`):** return `.alreadyTrusted` (host re-sends `trust_accepted` to heal out-of-sync state).
3. **24-Hour Ignore Cooldown (`ignoredCooldownUntil[peerID] > now`):** return `.ignored` (default cooldown `86,400 s` set by `ignoreIncoming`).
4. **Valid One-Time Invite Token:** purge expired tokens; if `inviteToken` matches an active `OneTimeInviteToken`, consume token, promote peer to `trustedPeers` with `presetPermissions` & `presetShareOverrides`, and return `.autoApprovedByInvite`.
5. **Mutual Request Shortcut:** if an `.outgoing` request already exists for `peerID`, remove it, promote peer with `outgoing.draftPermissions`, and return `.autoApprovedByInvite`.
6. **Paused Policy (`privacyPolicy == .paused`):** return `.ignored`.
   **Codes Only (`privacyPolicy == .codesAndInvitesOnly`) with `viaDirectory`:** return `.ignored`.
7. **Deduplicated Queue:** at most one `.incoming` request per `peerID` (refreshes metadata if already queued) and at most **100** in total (the oldest is dropped); return `.queued`.

#### Effective AFP Share Access Resolution (`TrustStore.effectiveShareAccess`)

Verified P2P peers (`AFPSessionOrigin.isVerifiedP2PPeer == true`) are authenticated cryptographically by their hybrid signatures and channel keys (§4.4), so `AFPServerCore` always permits password-free Guest (`"No User Authent"`) UAM login for them in `ASPGetStatus` / `FPGetSrvrInfo` and `FPLogin` even when local LAN `allowGuest == false`. Per-volume visibility and write enforcement are resolved dynamically:

| Origin | `AFPP2PAudience` (`defaultAudience`) | Per-Peer `shareOverrides[name]` | Underlying `volumeReadOnly == true` | Effective `AFPShareAccessLevel` |
| --- | --- | --- | --- | --- |
| `.localLAN` | Any | N/A | `false` / `true` | `read_write` / `read_only` |
| `.p2pTrusted` (`allowAppleShare == false`) | Any | Any | Any | `hidden` |
| `.p2pTrusted` (`allowAppleShare == true`) | Any | Set (`hidden` / `read_only` / `read_write`) | Clamps `read_write` → `read_only` | Override (clamped) |
| `.p2pTrusted` (`allowAppleShare == true`) | `local_only` | `nil` | Any | `hidden` |
| `.p2pTrusted` (`allowAppleShare == true`) | `trusted_ro` or `public_ro` | `nil` | Any | `read_only` |
| `.p2pTrusted` (`allowAppleShare == true`) | `trusted_rw` | `nil` | `false` / `true` | `read_write` / `read_only` |
| `.p2pPublicGuest` (blocked) | Any | N/A | Any | `hidden` |
| `.p2pPublicGuest` (not blocked) | `public_ro` | N/A | Any | `read_only` |
| `.p2pPublicGuest` (not blocked) | `local_only` / `trusted_ro` / `trusted_rw` | N/A | Any | `hidden` |

**Instant Revocation:** Calling `revokePeer`, `blockPeer`, turning off `allowAppleShare`, or downgrading a share override to `.hidden` invokes `AFPServerCore.disconnectPeer(peerID:)` immediately so no open AFP sessions or fork handles linger.

---

## 3. Signaling Layer (Trystero / Nostr Relays)

### 3.0 Protocol Version (`P2PProtocol.version`, `P2P_PROTOCOL_VERSION`)

The P2P protocol has **one version number, currently `4`**. Directory cards, inbox messages, pairwise signals and manual pairing codes all carry it. Two peers work together only if their numbers are **equal**: there is no negotiation, and no side speaks an older format. A peer on another version is reported to the user instead of being ignored:

| What this side sees | What it does |
| --- | --- |
| A Directory card with another version (§3.3) | Lists the peer as *Incompatible* and refuses to connect or send a Trust Request. |
| An inbox message with another version (§3.4) | Drops it and answers with a version notice (§3.4.1). |
| A pairwise signal with another version (§3.5) | Drops it, shows the trusted peer as *Incompatible*, and answers with a version notice. |
| A manual pairing code with another version, or none (§3.6) | Refuses it with an error and saves no Trust Request. |
| A version notice for something it sent (§3.4.1) | Tells the user, shows the peer as *Incompatible*, and ends a guest visit. |

A number outside `1...65535` is not a version, and the message is ignored like any other unreadable one.

The lower number is the outdated side, so the user is told either that the peer needs to update or that their own AfterTalk does. Only validly signed messages count.

**Raise the number** with every change that a peer on the previous version could misread: signaling payloads, key agreement, control messages (§5) or DataChannel framing. The test `P2PProtocolVersionTests.formats` fails when a signaling or control format changes and the number does not.

**Frozen formats.** These are how versions recognise each other, so they must stay readable in every later version:

1. the topics (§3.1), key cards (§3.2.1), and signed and sealed messages with their labels (§3.2);
2. `version` and `timestamp` in the payload of a Directory card, inbox message and pairwise signal, and `kind` in that of an inbox message;
3. the version notice (§3.4.1);
4. `version` and `peerId` of a manual pairing code (§3.6).

**Before version 4** peers used other keys, topics and formats, without post-quantum algorithms. Versions 3 and 4 cannot find each other at all, so there is no message about it. Peers and admin clients have to be paired again.

### 3.1 Relay Pool & Outer NIP-01 Event Envelope

- **Default Relays (`TrysteroTopics.defaultRelays`):**
  - `wss://relay.damus.io`
  - `wss://nos.lol`
  - `wss://relay.primal.net`
- **Transport:**
  - Native (`NostrRelayPool` in `TrysteroSignaling.swift`): SwiftNIO + NIOSSL (`wss://` TLS with ALPN `["http/1.1"]`, 6-second connect timeout, 1 MiB max WebSocket frame, 15-second reconnect sweep).
  - Browser (`NostrRelayPool` in `p2p-nostr.mjs`): standard browser `WebSocket`, exponential reconnect backoff (`2 s` base, `×2` up to `15 s` max).
- **Verification:** Relays are not trusted. A receiver recomputes the event `id` and checks the BIP-340 signature **before** it records the ID as seen, so a relay cannot suppress a genuine event by sending a forged one with the same ID. A WebSocket message is limited to **1 MiB** in total, across all its fragments.
- **Ended subscriptions:** A relay can end a subscription with `["CLOSED", <id>, <reason>]` (NIP-01) and stay connected. The node subscribes again after 30 seconds, and after twice as long each further time, up to 8 minutes.
- **Dead connections:** A relay connection that has been silent for 30 seconds gets a WebSocket Ping (RFC 6455 §5.5.2). It is closed, and opened again, after three silent periods in a row.
- **Deduplication:** Multi-relay fan-in deduplicates by NIP-01 event `id` using a bounded FIFO ring of **4,096** event IDs (`seenEventIDs` / `_seenIds`). Locally published event IDs are pre-recorded to suppress self-echo.
- **Outer Nostr Identity (Metadata Unlinkability):** Each `NostrRelayPool` generates a fresh **ephemeral 32-byte secp256k1 secret key** in memory at startup. Outer NIP-01 events are signed with **BIP-340 secp256k1 Schnorr** (`Secp256k1Schnorr` in Swift / `bip340Sign` in JS) so relays accept the events without ever seeing the node's persistent identity. The key card alone is signed with a fixed relay key (§3.2.1). This signature is no part of AfterTalk's security: whoever could forge it could only put more unreadable events on a relay.

#### NIP-01 Event Kinds & Subscription Frames

| Kind | NIP Classification | Tags | Used For |
| --- | --- | --- | --- |
| **`20000`** | Ephemeral (relays forward live only, do not store) | `[["t","<topicTag>"]]` | Public Directory presence cards, `public_hello`, version notices, all pairwise WebRTC SDP and bye signals |
| **`30078`** | NIP-33 Parameterized Replaceable (retained by relays for offline delivery) | `[["t","<topicTag>"],["d","<16-hex-random>"]]`, for a key card `["d","<topicTag>"]` | Sealed Trust Inbox `trust_request`, `trust_accepted`, `trust_revoked`; key cards |

- **NIP-01 Canonical ID Commitment:**
  `id = lowercase_hex(SHA256(UTF8([0, "<pubkeyHex>", <created_at>, <kind>, <tags>, "<content>"])))`
- **Publish Frame:** `["EVENT", {"id":"...","pubkey":"...","created_at":...,"kind":...,"tags":[...],"content":"...","sig":"..."}]`
- **Subscribe Frame:**
  `["REQ", "aft-<topicTag[0..12]>", {"kinds":[20000,30078],"#t":["<topicTag>"][,"since":<unixSec>]}]`
- **Unsubscribe Frame:** `["CLOSE", "aft-<topicTag[0..12]>"]`

#### Topic Tag Derivation (`TrysteroTopics`)

All `#t` topic tags are lowercase 64-char SHA-256 hex digests:

| Channel | Topic Seed | Default Subscription `since` |
| --- | --- | --- |
| **App Identifier** | `"aftertalk.v1"` | — |
| **Public Directory** | `SHA256("aftertalk.directory.v2")` | `now - 540` (9 minutes) |
| **Personal Trust Inbox** | `SHA256("aftertalk.inbox.v2:" + peerID.lowercased())` | `now - 604800` (7 days, for offline delivery) |
| **Pairwise Signaling** | `SHA256("aftertalk.pair.v2:" + min(a, b) + ":" + max(a, b))` (lowercase hex `peerID`s) | omitted (live ephemeral signals) |
| **Key Card** (§3.2.1) | `SHA256("aftertalk.keycard.v2:" + peerID.lowercased())` | omitted |
| **Remote Admin** (§10.2) | `SHA256("aftertalk.admin.v2:" + daemonPeerID)` | a few seconds ago |

### 3.2 Signed & Sealed Messages (`SignedMessage`, `SealedMessage`)

Directory cards, inbox messages, pairwise signals, manual pairing codes and admin offers (§10.2) share one format. Implementation: `Sources/HybridCrypto/SignedMessage.swift` and `scripts/wasm/crypto/hybrid.mjs`.

**Labels.** Every message is made for one purpose and is refused as any other:

| Label | Message |
| --- | --- |
| `aftertalk.directory.v2` | Directory card (§3.3) |
| `aftertalk.inbox.v2` | Inbox message (§3.4) |
| `aftertalk.signal.v2` | Pairwise signal (§3.5) |
| `aftertalk.pairing-code.v2` | Manual pairing code of the Web Demo (§3.6) |
| `aftertalk.admin-signal.v2` | Admin offer or answer (§10.2) |

**Signed message:**

```text
frame     = hasKeys (1B, 0 or 1) || [sender's key bundle (3200B)] || nonce (8B, big-endian) || signature (3373B) || payload
signed    = recipient ID (32B, zeros for everybody) || sender ID (32B) || nonce || payload
signature = ML-DSA-65 signature (3309B) || Ed25519 signature (64B)
```

- Both signatures are over `"CompositeAlgorithmSignatures2025" || "COMPSIG-MLDSA65-Ed25519-SHA512" || len(label) (1B) || label || SHA512(signed)`. ML-DSA additionally uses `"COMPSIG-MLDSA65-Ed25519-SHA512"` as its context string. Both must verify.
- The payload is UTF-8 JSON. It is checked as the bytes that were sent, and parsed afterwards, so two implementations cannot disagree about what was signed.
- The signature names the recipient, so a recipient cannot pass a message on to somebody else as if it were addressed to them.
- The keys are included where the receiver may not know them yet. If the receiver does know the sender, the included keys must be the same.
- `SHA256(signed)` names the message, both for replay detection and in answers.

**Sealed message.** All but the Directory card are also encrypted to the recipient. Nobody else can see who the sender is, or link two messages of one sender:

```text
1. (ct, ss) = X-Wing.Encapsulate(recipient's X-Wing key)          ct 1120B, ss 32B
2. key      = HKDF-SHA256(IKM = ss, salt = SHA256(ct || recipient's X-Wing key),
                          info = UTF8(label + "|") || recipient ID, L = 32)
3. sealed   = 0x01 || ct || AES-256-GCM(key, nonce = 12 zero bytes, frame) || tag (16B)
```

Each key encrypts exactly one message, so the nonce can be constant. The leading `0x01` names the format.

**Relay content** is the Base64 of the frame or the sealed message, about 9 KB for a Directory card and 11 KB for an inbox message.

**Proof of work.** To deter spam without central rate limits, messages that a stranger can send unasked need a SHA-256 proof of work, similar to NIP-13:

- **Condition:** `leadingZeroBits(SHA256(SHA256(UTF8(label) || recipient ID || sender ID || payload) || nonce)) >= difficulty`
- **Default mining difficulty:** `12` leading zero bits (~4,096 hashes; configurable via `P2PNodeConfig.powDifficulty` / `--pow`).
- **Verification threshold:** Receivers enforce `min(config.powDifficulty, 8)` bits on Directory cards, `trust_request` and `public_hello`, before they check the much slower signature.
- **Exemptions:** `trust_accepted`, `trust_revoked`, version notices and pairwise signals. A `trust_request` with an `inviteToken` is **not** exempt: a receiver cannot know whether the token is valid before it has done the work of checking the message.

#### 3.2.1 Key Cards (`KeyCard`)

A Peer Code contains only the peer's ID. The keys are on the relays, so that a Trust Request can be sent to a peer that is offline:

```text
key     = HKDF-SHA256(IKM = ID bytes, salt = "aftertalk.key-card.v2", info = "content", L = 32)
content = Base64(nonce (12B, random) || AES-256-GCM(key, nonce, bundle) || tag)
```

- **Topic:** `SHA256("aftertalk.keycard.v2:" + peerID)`. The card is a replaceable event of **kind `30078`** with the topic as its `d` tag, signed with the relay key derived from the seed (§2.1). A relay therefore keeps one card per node.
- **Publishing:** after each new relay connection, and every hour.
- **Privacy:** a relay sees neither the ID nor the keys, unless it knows the Peer Code. An unlisted node publishes a key card too, since only those with its Peer Code can find it.
- **Reading:** anybody can publish to the topic. A receiver accepts a card only if the hash of its keys is the ID that it asked for, so a relay or a stranger can withhold the keys but not replace them.
- **Waiting:** a Trust Request or a link to a peer whose keys are not known yet is kept, shown as not sent, and goes out as soon as the card arrives. The subscription stays open, so the card may also be published later.

A node also learns keys from Directory cards and inbox messages, which carry them. It stores the keys of trusted and requested peers (§2.4).

### 3.3 Public Directory Presence (`DirectoryCard`)

A signed message (§3.2) to everybody, with the sender's keys and proof of work, not sealed, inside NIP-01 **kind `20000`** on `directoryTopicHash`. **NEVER contains IP addresses, ports, or SDP.** **NEVER published when `visibility == .unlisted` or `privacyPolicy == .codesAndInvitesOnly`.** Its payload:

```json
{
  "version": 4,
  "displayName": "Alice's Quadra",
  "zoneName": "Alice's Quadra",
  "note": "Retro games & System 7 files",
  "accessMode": "approval",
  "services": ["AppleShare"],
  "timestamp": 1735387200
}
```

- **`version`:** the sender's protocol version (§3.0).
- **Sender:** the signing keys, not a field of the payload.
- **Field bounds:** `displayName` truncated to `48` chars, `zoneName` to `32` chars, `note` to `96` chars; `accessMode` is `"approval"` (`discoverable`) or `"public"` (`publicOpen`).
- **Receiver validation:** proof of work, signature, `version` from `1` to `65535`, `|now - timestamp| <= 300` seconds, not self, not blocked.
- **Presence cadence & cache:**
  - Published immediately on start and every **180 seconds**.
  - Cached cards expire after **540 seconds** (`directoryTTLSeconds`) and are capped at **500 entries** (oldest `seenAt` evicted).
  - **Late-joiner instant discovery:** Because kind `20000` is ephemeral, when a visible node sees a previously unseen peer appear on the Directory topic, it immediately re-publishes its own presence card (rate-limited to at most once per `500 ms`, deferring one reply if within cooldown).

### 3.4 Sealed Trust Inbox (`InboxMessage`)

A signed message with the sender's keys, sealed to the recipient (§3.2), on `inboxTag(recipientPeerID)`. Uses NIP-01 **kind `30078`** (retained for offline delivery) for `trust_request`, `trust_accepted`, and `trust_revoked`, and **kind `20000`** (ephemeral) for `public_hello` and version notices. Its payload:

```json
{
  "version": 4,
  "kind": "trust_request",
  "displayName": "Bob's PowerBook",
  "zoneName": "Studio",
  "note": "Hey, met you on MacChat!",
  "inviteToken": null,
  "viaDirectory": true,
  "timestamp": 1735387200
}
```

- **`kind` values (`TrustInboxKind`):**
  - `"trust_request"` — request mutual trust (optionally carrying a single-use `inviteToken` for auto-approval).
  - `"trust_accepted"` — recipient approved the request; triggers pairwise topic subscription and WebRTC connection. Without a relay, or without the peer's keys, it waits like a `trust_request`, and `trust_revoked` does too. The waiting ones are kept in the trust store (`unsentNotices`), so they also go out after a restart, until a relay answers `["OK", <event id>, true, ...]` (NIP-01). It undoes a Disconnect (§3.5) only if this node had asked for it, with a waiting request or an invite.
  - `"trust_revoked"` — sender revoked or blocked the peer; triggers immediate session teardown.
  - `"public_hello"` — announces a Public Guest intent to a host advertising `visibility == .publicOpen` (and not `privacyPolicy == .codesAndInvitesOnly`).
- **Field bounds:** `displayName` max `48` chars, `zoneName` max `32` chars, `note` max `140` chars.
- **`viaDirectory`** (optional, `false` if absent): the sender picked the recipient from the public Directory instead of using a Peer Code or Invite Link.
- **Receiver validation:** the seal opens; proof of work and signature are valid for the receiver's own ID; `version` is the receiver's own (§3.0); the timestamp is at most **7 days** old (the inbox retention; **300 seconds** for the ephemeral kinds) and at most **300 seconds** in the future.
- **Once only:** Relays keep inbox messages and deliver them again on every subscription. A receiver remembers what it has handled, across restarts, and ignores a message that it has seen or that is older than the newest one handled from the same peer. Otherwise an old `trust_accepted` could undo a later revocation. An unasked `trust_accepted` or `trust_revoked` from a peer that is neither trusted nor asked changes nothing, and is remembered only until the next restart or the next saved change.

#### 3.4.1 Version Notice

The answer to an inbox message or pairwise signal in another protocol version, so that its sender learns why nothing happens. It is an inbox message with `kind` = `"unsupported_version"`, the version of the peer that sends the notice, and empty names, published as NIP-01 **kind `20000`** (ephemeral).

- **Sending:** at most one notice per peer in **10 seconds** and **20 per minute** in total. None goes to blocked peers or in answer to a notice.
- **Receiving:** `version` differs from the receiver's own, and the message is valid as above. A notice that is delivered again is ignored. It has an effect only if the receiver has a Trust Request waiting for that peer, is visiting it as a guest, or trusts it. Requests and trust are kept, since either side may update.
- **Privacy:** a notice tells whoever knows a node's Peer Code that the node is online.

### 3.5 Pairwise WebRTC Matchmaking Signaling (`PairwiseSignal`)

A signed message sealed to the peer (§3.2), without keys, on `pairwiseTopicHash(peerA, peerB)` as NIP-01 **kind `20000`** (ephemeral). Its payload:

```json
{
  "version": 4,
  "kind": "offer",
  "sessionNonce": "<16-hex random per-attempt nonce>",
  "sdp": "v=0\r\no=- ... a=fingerprint:sha-256 ...",
  "keyExchange": "<Base64>",
  "timestamp": 1735387200
}
```

| Field | Type | Description |
| --- | --- | --- |
| `version` | `Int` | Sender's protocol version (§3.0). A signal with another version is not processed further. |
| `kind` | `String` | `"offer"`, `"answer"` or `"bye"` |
| `sessionNonce` | `String` | 16-char lowercase hex identifier binding an answer to one negotiation attempt |
| `sdp` | `String?` | RFC 8866 / RFC 8841 WebRTC SDP with all ICE candidates (`"offer"`, `"answer"`) |
| `keyExchange` | `String?` | Offer: a one-time X-Wing public key (1216 bytes). Answer: an X-Wing ciphertext for it (1120 bytes). See §4.4. |
| `offerHash` | `String?` | Answer: `SHA256(signed)` of the offer that it answers (32 bytes). An answer to another offer is ignored. |
| `timestamp` | `Int64` | Unix epoch seconds. |

#### Freshness & Replay

A relay could store a signal and send it again later. A receiver therefore:

1. accepts a signal only if `|now - timestamp| <= 300` seconds;
2. remembers each signal it has handled for at least that long, and ignores a second copy;
3. obeys `"bye"` only if its `sessionNonce` is the one of the current session.

A node whose user has disconnected a Trusted Peer makes no offers to it, and answers each of its offers with a `"bye"` for that offer's `sessionNonce`. This ends when the user connects the peer again, or with the next start of the node. Between two tabs of one browser, which find each other over `BroadcastChannel`, the `hello` message lists in `refused` the peer IDs that its user has disconnected, and those tabs end the link too.

Peer clocks must agree to within five minutes, as for Directory cards.

#### Glare Resolution (Simultaneous Offer Tie-Breaker)

When both peers send an `"offer"` simultaneously, both native Swift (`P2PManager+Signaling.swift`) and browser JS (`p2p-bridge.mjs`) apply the deterministic **Perfect Negotiation polite/impolite** rule (`TrysteroTopics.isInitiator`):

```text
isInitiator(localPeerID, remotePeerID) := localPeerID.lowercased() > remotePeerID.lowercased()
```

- **Impolite peer (`isInitiator == true`, lexicographically higher `peerID`):** Keeps its pending offer/PeerConnection, ignores the polite peer's offer, and re-publishes its own `localOfferSDP` if ICE gathering has already completed.
- **Polite peer (`isInitiator == false`, lexicographically lower `peerID`):** Closes its superseded pending `PeerConnection`, removes any stale session, accepts the initiator's SDP offer, gathers ICE, and publishes `"answer"` with the initiator's `sessionNonce`.
- **Late offers:** Relays do not keep the order of events, so the polite peer's superseded offer can arrive after its answer. The offerer ignores an offer whose `timestamp` is not later than that of the answer it has accepted from the same peer.

### 3.6 Pairing Codes for Tests (Web Demo)

The web demo's own tests connect two browsers without a relay: one makes an offer code, the other answers with an answer code. Only the page's test interface (`window.afterTalkDemo.p2p`) makes and takes these codes. The app refuses them, because it has no place to show the answer. A code is `aftertalk-offer:` or `aftertalk-answer:` and the unpadded Base64url (RFC 4648 §5) of

```json
{ "version": 4, "peerId": "<64-hex sender ID>", "message": "<Base64 of a signed message, label aftertalk.pairing-code.v2>" }
```

The signed message brings the sender's keys. Its payload has `sdp`, `keyExchange` and, in an answer, `offerHash`, as in §3.5. An offer is for everybody, because the sender cannot know yet who will read it; an answer is for the sender of the offer. The codes are not encrypted, so they show the IP addresses in the SDP to whoever sees them. The connection itself is protected as in §4.4.

`version` and `peerId` stand outside the signature only so that a code from another version can be refused with a useful message.

---

## 4. Transport Layer (WebRTC DataChannels, ICE / STUN / TURN & Native ↔ Browser Interop)

Live Internet P2P tunnels do **not** use a custom UDP crypto framing protocol. Both native and browser peers run **standard RFC-compliant WebRTC DataChannels**:

- **RFC 8866 / RFC 8841:** SDP Offer/Answer for SCTP-over-DTLS DataChannels
- **RFC 8445 / RFC 5389 / RFC 5766:** ICE connectivity checks, STUN reflexive discovery, and TURN relay fallback
- **RFC 6347 / RFC 8827:** DTLS 1.2 authenticated by SDP `a=fingerprint:sha-256` (ECDSA certificate)
- **RFC 4960 / RFC 8831 / RFC 8832:** SCTP over DTLS + DataChannel Establishment Protocol (DCEP)

AfterTalk encrypts both channels itself (§4.4) inside of this. DTLS uses classical key agreement, so AfterTalk treats it only as WebRTC's required framing and does not depend on it for security.

### 4.1 Native Transport (`WebRTCDataChannelTransport`)

Backed by vendored `libdatachannel` (`CLibDataChannel`, wrapping `libjuice` + `CNIOBoringSSL` + `usrsctp`):

- **`rtcConfiguration`:**
  - `certificateType = RTC_CERTIFICATE_ECDSA`
  - `iceTransportPolicy = RTC_TRANSPORT_POLICY_RELAY` when `TURNServerConfig.relayOnly == true`, otherwise `RTC_TRANSPORT_POLICY_ALL`
  - `enableIceTcp = false`, `enableIceUdpMux = false`
  - `disableAutoNegotiation = true` (explicit offer/answer control)
  - `maxMessageSize = 262_144` (256 KiB SCTP max message size; DDP records are at most 623 bytes and never require SCTP fragmentation)
- **Default ICE Servers:**
  - STUN (when `enableSTUN == true && !turnConfig.relayOnly`): `stun:stun.l.google.com:19302`, `stun:stun.cloudflare.com:3478`
  - Optional TURN (`TURNServerConfig`): `turn:<username>:<password>@<host>:<port>` with user name and password percent-encoded (RFC 3986 §3.2.1) (or `turn:<host>:<port>`, default port `3478`). With `relayOnly = true`, the offer and answer name only the relay's address, every candidate pair goes through the relay, and connectivity checks that arrive any other way are ignored (`relay_only`, a local change to libjuice, see `Packages/CLibDataChannel/VENDORED.md`). So the peer never sees this node's IP address, and without a reachable relay there is no connection.
- **The peer's candidates (`RemoteCandidates`):** Of a peer's SDP, a native node keeps at most 30 candidates with an IP address and a port number. Of host names it keeps only the `<UUID>.local` names with which browsers hide local addresses, at most 4, and none with `relayOnly`. Other names are never looked up.
- **Vanilla ICE Gathering Window:** Waits until `RTC_GATHERING_COMPLETE` or `gatherTimeoutMs` (`2500 ms` with STUN enabled; `800 ms` when `--no-stun` / localhost testing), then fetches the gathered SDP via `rtcGetLocalDescription`.
- **Connection State & Relay Detection:**
  - Reports `.connectedDirect(latencyMs:)` or `.connectedRelayed(latencyMs:)` once `"ddp"` opens, inspecting `rtcGetSelectedCandidatePair` for `"typ relay"` (or `turnConfig.relayOnly`).
  - Transitions to `.natBlockedTurnNeeded` on `RTC_FAILED` / `RTC_ICE_FAILED` if no TURN server is configured.
  - On Darwin, `P2PManager` runs an `NWPathMonitor` and calls `restartAllTransports()` when the active interface signature changes (e.g., Wi-Fi roam or sleep/wake).
- **Reconnection:** A failed link to a Trusted Peer gets 10 seconds to recover. It is then replaced by a fresh offer, with pauses that double from 10 seconds up to 5 minutes. A peer that is still waiting for an answer sends its stored offer again for at most 60 seconds, after which its ICE candidates are stale and it creates a new one. Relays do not store offers, so a link to a Trusted Peer whose offer stays unanswered for 60 seconds is replaced by a fresh offer with the same growing pauses, and an offer made while no relay was connected is replaced as soon as one is.
- **Concurrency Safety:** All C callbacks resolve the owning actor via an integer-handle registry (`WebRTCCallbackRegistry`, never dereferencing raw `void*`), and all synchronous `rtc*` setup/teardown calls execute on a dedicated serial `DispatchQueue` (`com.codebutler.aftertalk.p2p.webrtc.ops`) off Swift's cooperative thread pool.

### 4.2 WebRTC DataChannel Parameters (`"ddp"` and `"ctrl"`)

The offerer opens two DCEP-negotiated DataChannels:

| Channel Label | Ordered | Reliability | Binary / Payload | Pre-Open Queue (Native) | Purpose |
| --- | --- | --- | --- | --- | --- |
| **`"ddp"`** | `false` (`unordered = true`) | Unreliable, `maxRetransmits = 0` (PR-SCTP) | Encrypted record (§4.4) | Up to `32` frames | Raw Long-Header AppleTalk DDP datagrams (`13..599` bytes) |
| **`"ctrl"`** | `true` (`unordered = false`) | Reliable (`unreliable = false`) | Encrypted record (§4.4) with UTF-8 JSON | Up to `64` messages | `P2PControlMessage` handshake, route sync, capabilities, teardown |

A native node closes the connection when more than **8 MiB** or **4096 messages** wait unread, counted over all channels. It drops `"ddp"` records longer than 623 bytes and deletes incoming channels with another label or a repeated one.

What the peer does not take piles up in the sender, so a native node looks at how much is waiting (`rtcGetBufferedAmount`) before it sends. Above **1 MiB**, `"ddp"` loses datagrams and `"admin"` (§10) waits. Above **8 MiB** on `"ctrl"`, which must not lose anything, the node closes the connection.

> **Why unordered + zero retransmits for `"ddp"`?** AppleTalk DDP is a best-effort datagram layer; higher layers (ATP, ASP, PAP, ADSP) implement their own retransmission and sequencing, while real-time LAN games (Marathon, Bolo, Spectre) require immediate delivery without SCTP head-of-line blocking.

### 4.3 Browser WebRTC Bridge & Native ↔ Browser Interop (`scripts/wasm/demo/p2p-bridge.mjs`)

In the browser `/demo/`, `BrowserP2PBridge` connects the in-browser `L2EthernetSwitch` (which hosts `AfterTalkGUI.wasm` on `wasm0` plus any booted browser Classic Mac emulators) directly to native or remote browser peers:

- **Default Browser ICE Servers (`DEFAULT_ICE_SERVERS`):**
  - `stun:stun.l.google.com:19302`, `stun:stun1.l.google.com:19302`
  - Public Metered OpenRelay TURN (`turn:openrelay.metered.ca:80`, `:80?transport=tcp`, `:443?transport=tcp`)
- **Virtual Switch Port & Split-Horizon Loop Prevention:**
  - Each connected peer attaches to `L2EthernetSwitch` as port `p2p:<peerId>` with a deterministic locally-administered virtual MAC `02:AF:<peerID[0..3]>` (or FNV-1a fallback).
  - `_injectingFromPeer` prevents frames injected from a remote peer from reflecting back out to peers.
- **WASI Routed `wasm0` Bridging (`routedLinkMode`, Web Demo Default):**
  - When `aftertalk-host.mjs` connects `BrowserP2PBridge` to `AfterTalkGUI.wasm`, it enables `routedLinkMode` (`enableRoutedLinkMode({ onPeerDDP, onPeerControl })`). Instead of attaching raw peer ports directly onto `L2EthernetSwitch`, `BrowserP2PBridge` forwards raw Long-Header DDP (`"ddp"`) and UTF-8 JSON `P2PControlMessage` (`"ctrl"`) payloads straight into WASI `P2PManager` (`WASIBrowserPeerChannelLink` → `PeerChannelLinkFanout`).
  - During boot (`WASIVirtualEnvironment.boot`), WASI `P2PManager` starts an automatic safe `.softSeed` `AppleTalkRouter` on `wasm0` backed by an `EtherTalkRouterPort` on a dedicated `QueuedFrameDevice` tap with a distinct locally administered Ethernet MAC (`02:AF:7B:...`, preventing self-echo loops with `WASIVirtualEnvironment.node`'s `02:AF:7A:...`). Both AfterTalk's own node and booted System 6.0.8 / System 7.5.5 Classic Mac VMs acquire directly routable Phase 2 addresses inside the seeded `wasm0` cable range (`100...105`) and a unique per-browser zone name (derived from the peer's deterministic retro handle).
  - **Per-peer policy routing inside WASI `P2PManager`:**
    1. **Bridged peers** (same-browser `BroadcastChannel` tabs, explicit manual SDP peers, and Nostr WebRTC Trusted Peers with `allowRouterBridge == true`) attach as live `P2PRouterPort` exterior ports on `wasm0`'s `AppleTalkRouter` — giving booted Classic Macs full ZIP zone discovery, NBP `BrRq → FwdReq → LkUp → LkUp-Reply` browsing, automatic `NetworkNumberRemapper` collision avoidance (even when two browsers boot identical `100-105` LANs), always-on `P2PGameModeScheduler` prioritization, and cross-fabric Network Map routed flow telemetry.
    2. **Host-only standalone peers** (Internet Nostr Public Guests and Trusted Peers with `allowRouterBridge == false`) attach strictly to `P2PAppleTalkService` via `PeerChannelLinkFanout` and are bridged solely to `WASIVirtualEnvironment.node` (`standaloneP2PVirtualMAC = 02:AF:7C:...`), keeping local `wasm0` Classic Mac VMs 100% isolated from unbridged guests while preserving direct Chooser/AFP/WebMCP access to AfterTalk's own services.
- **Standalone JS Mode (Fallback / Unit Tests without WASI Router):**
  - When `routedLinkMode` is `false` (standalone JS harnesses/tests), `BrowserP2PBridge` performs EtherTalk Phase 2 ↔ raw DDP adaptation and proxy AARP directly against `L2EthernetSwitch` (`"ddp"` DataChannel) and sends a minimal `"ctrl"` `hello` JSON message.
- **Optional Same-Browser Multi-Tab Shortcut & Pairing Codes for Tests:**
  - Same-origin tabs also discover each other offline via `BroadcastChannel("aftertalk-demo-p2p-v<version>:<roomName>")` (`hello` / `hello-ack` / `ddp` / `ctrl` / `bye` in `routedLinkMode`, or `eth` in standalone JS mode; 3-second heartbeat, 12-second stale pruning). The channel name contains the protocol version (§3.0), so tabs on different versions are not linked.
  - Pairing codes (`aftertalk-offer:<base64url>` / `aftertalk-answer:<base64url>`) opens standard `"ddp"` + `"ctrl"` DataChannels in `routedLinkMode` (or one `"aftertalk-l2"` channel with Ethernet frames in standalone JS mode) for testing without a relay (§3.6).
- **WASI C-ABI Bridge (`WASIVNetBridge.swift` ↔ `aftertalk-host.mjs`):**
  - WASI → JS imports: `aftertalk_p2p_start`, `aftertalk_p2p_update_config`, `aftertalk_p2p_stop`, `aftertalk_p2p_action` (`send_trust_request`, `connect_public_guest`, `accept_public_guest`, `approve_request`, `connect_trusted`, `revoke_peer`, `disconnect_peer`), `aftertalk_p2p_send_ddp`, `aftertalk_p2p_send_ctrl`.
  - JS → WASI exports: `aftertalk_p2p_set_identity_json`, `aftertalk_p2p_on_state_json` (peers, verified directory cards, per-relay statuses), `aftertalk_p2p_on_inbox_json` (unsealed & signature-verified inbox message delivery into WASI `P2PManager`), `aftertalk_p2p_on_ddp_rx`, `aftertalk_p2p_on_ctrl_rx`.

### 4.4 Encryption of the Channels (`SessionSecrets`, `RecordSealer`, `RecordOpener`)

The key exchange of DTLS 1.2 is classical, and browsers offer no choice. AfterTalk therefore does not rely on DTLS: it encrypts everything on `"ddp"` and `"ctrl"` itself, with keys that offer and answer agree on.

```text
offerer:   creates a one-time X-Wing key pair for this connection, sends the public key in the offer
answerer:  (ct, ss) = X-Wing.Encapsulate(public key), sends ct in the answer
both:      transcript = SHA256("aftertalk.p2p-session.v1" || SHA256(signed offer) || SHA256(signed answer))
           PRK        = HKDF-Extract(salt = transcript, IKM = ss)
           key        = HKDF-Expand(PRK, "aftertalk.session.v1|" + channel + "|" + sender, 32)
```

`channel` is `ddp` or `ctrl`. `sender` is `initiator` for the offerer and `responder` for the answerer, so each channel and direction has its own key.

Each message on a channel is one record:

```text
record = counter (8B, big-endian, from 0) || AES-256-GCM(key, nonce = 0x00000000 || counter, message) || tag (16B)
```

- **Authentication:** both signals are signed with the peers' hybrid keys, and the keys depend on both, so nobody in the middle can take part.
- **Forward secrecy:** the one-time key is forgotten after the answer. Seeds that leak later do not open recorded traffic.
- **`"ddp"`:** records may get lost or overtake each other. A receiver keeps a window of the last 1024 counters, accepts none twice, and drops records that are invalid or older.
- **`"ctrl"`:** the channel is reliable and ordered, so each record must have the next counter. Anything else means interference and closes the connection.
- **No plaintext:** a link without agreed keys carries nothing.
- **Size:** a record is 24 bytes longer than its message, so at most 623 bytes on `"ddp"`.

DTLS stays in place underneath, because WebRTC requires it. The `BroadcastChannel` between two tabs of the same browser is not encrypted: it never leaves the browser.

---

## 5. Control Channel (`"ctrl"`) Wire Protocol

Messages on the ordered, reliable `"ctrl"` WebRTC DataChannel are UTF-8 JSON encodings of Swift's `P2PControlMessage` enum (Swift's standard externally-tagged synthesized `Codable` representation), sent as binary WebRTC DataChannel messages.

### 5.1 Complete `P2PControlMessage` Schema

#### `hello`

Sent immediately by both peers when `"ctrl"` opens. Announces the sender's identity, friendly name, AppleTalk zone, and virtual AppleTalk address.

```json
{
  "hello": {
    "peerID": "ea4a6c63e29c520abef5507b132ec5f9954776aebebe7b92421eea691446d22c",
    "displayName": "Alice's Quadra",
    "zoneName": "Alice's Quadra",
    "virtualNetwork": 44644,
    "localNode": 1
  }
}
```

| Field | Type | Semantics |
| --- | --- | --- |
| `peerID` | `String` | Lowercase 64-char hex peer ID (§2.1) |
| `displayName` | `String` | Human-readable node name |
| `zoneName` | `String` | Node's default AppleTalk zone name (empty string falls back to `"*"`) |
| `virtualNetwork` | `UInt16` | Sender's virtual AppleTalk network (`10000...64999`) |
| `localNode` | `UInt8` | Sender's local AppleTalk node ID (`1` on `P2PRouterPort`; `defaultVirtualNode` in browser) |

#### `routesSync`

Full authoritative replacement of the sender's exported AppleTalk network ranges and zone names (`[P2PRouteAdvertisement]`).

```json
{
  "routesSync": {
    "routes": [
      {
        "networkStart": 100,
        "networkEnd": 105,
        "distance": 1,
        "zones": ["Engineering", "Lab"]
      }
    ]
  }
}
```

| Field (`P2PRouteAdvertisement`) | Type | Semantics |
| --- | --- | --- |
| `networkStart` | `UInt16` | Inclusive start of AppleTalk network range (`1...65279`) |
| `networkEnd` | `UInt16` | Inclusive end of AppleTalk network range (`networkStart == networkEnd` for single-net/virtual net) |
| `distance` | `UInt8` | Exterior hop count (`>= 1`; directly connected local segments export as `distance = 1`) |
| `zones` | `[String]` | AppleTalk zone names mapped to this range |

#### `routesDelta`

Incremental route additions/updates and withdrawals keyed by `networkStart`.

```json
{
  "routesDelta": {
    "added": [
      {
        "networkStart": 200,
        "networkEnd": 200,
        "distance": 1,
        "zones": ["LocalTalk"]
      }
    ],
    "removedStarts": [100]
  }
}
```

| Field | Type | Semantics |
| --- | --- | --- |
| `added` | `[P2PRouteAdvertisement]` | Ranges to upsert (replacing any existing advertisement with matching `networkStart`) |
| `removedStarts` | `[UInt16]` | `networkStart` values of routes to remove before applying `added` |

#### `serviceCapabilities`

Advertises live service permissions granted to the peer.

```json
{
  "serviceCapabilities": {
    "allowAppleShare": true,
    "allowPrinting": false
  }
}
```

#### `keepalive`

Liveness no-op heartbeat frame.

```json
{
  "keepalive": {}
}
```

#### `goodbye`

Graceful teardown notification sent before closing `"ctrl"` and the WebRTC `PeerConnection`.

```json
{
  "goodbye": {}
}
```

#### `lobbyID`

The keys that the sender uses in the Lobby, sent once to a Trusted Peer on each link (§11.1). Both fields are Base64.

```json
{
  "lobbyID": { "keys": "...", "signature": "..." }
}
```

#### `lobby`

One message of the exchange between two nodes that share the Lobby (§11.4), sent only to Trusted Peers. A node without the Lobby ignores it.

```json
{
  "lobby": { "_0": { "received": { "_0": 12 } } }
}
```

#### `lobbyTyping`

The user of the sender starts (`true`) or stops (`false`) writing a Lobby message to the user of the recipient alone (§11.8).

```json
{
  "lobbyTyping": { "_0": true }
}
```

#### `file`

About a file that one of the two users offered the other (§11.9). `_0` of each is the stamp of the message with the offer.

```json
{"file": {"_0": {"get": {"_0": {"time": 1798750000000, "run": {"author": "...", "number": 7}, "number": 3}, "at": 0, "count": 49152}}}}
```

- `get`: the recipient asks for `count` bytes (1 to 49,152) from `at` on. All of them must be in the file.
- `piece`: the answer, with `at` and the bytes as `_1` in Base64.
- `arrived`: the recipient has checked and saved all of it.
- `ended`: nothing more comes, from either side. `_1` says why: `declined` and `stopped` (by the recipient, who can still change their mind), `withdrawn` (by the sender), `gone` (the sender's file is not there any more or has changed), `notSaved` (the recipient could not write it).

### 5.2 Startup, Sync & Teardown Semantics

1. **Startup (`P2PRouterPort.open`):**
   - Starts concurrent readers on `link.incomingDDP` and `link.incomingControl`.
   - Sends `hello` immediately, followed by `routesSync`:
     - If `policy.allowLocalLANBridge == true` and `AppleTalkRouter` exports one or more eligible directly-connected local routes, `routesSync` advertises those ranges and their filtered zones.
     - Otherwise (standalone or empty local table), `routesSync` advertises a single-network route `[localVirtualNetwork, localVirtualNetwork]` at `distance = 1` with `[localZoneName.isEmpty ? "*" : localZoneName]`.
2. **Routes come only from `routesSync` and `routesDelta`:** `hello` names the peer's virtual network for information. It creates no route.
3. **Runtime Updates:** When local routes change, `AppleTalkRouter` calls `pushExteriorUpdate(_:)` on eligible `.p2p` ports, which triggers `syncLocalRoutesToPeer()` to emit a fresh `routesSync`.
4. **Teardown:** Receiving `goodbye` (or EOF on `incomingDDP`) closes the port and emits `ExteriorPortRoutingEvent.peerDisconnected(portID:)` so `AppleTalkRouter` withdraws all remote routes and zones immediately.

---

## 6. Data Channel (`"ddp"`) Framing & Priority Scheduling

### 6.1 Raw Long-Header DDP Wire Layout (`DDPHelper.buildLongHeader`)

Every binary message on the `"ddp"` DataChannel carries exactly **one** standard AppleTalk Long-Header DDP datagram (*Inside AppleTalk, Second Edition*, Chapter 4, Fig. 4-5, p. 4-14). Short 5-byte DDP headers are never transmitted on `"ddp"`, and receivers parse exclusively with `lapType: 2` (Long DDP).

```text
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|0 0| Hop Cnt |     Datagram Length (10 bits, 13..599)          |  Bytes 0..1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                         DDP Checksum                          |  Bytes 2..3
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                     Destination Network                       |  Bytes 4..5
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                        Source Network                         |  Bytes 6..7
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|   Dest Node   |  Source Node  |  Dest Socket  | Source Socket |  Bytes 8..11
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
| Protocol Type |                DDP Payload ...                |  Byte 12 + Payload
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

| Byte Offset | Field | Size | Details |
| --- | --- | --- | --- |
| `0..1` | `hopAndLength` | 2 bytes (BE) | `((hopCount & 0x0F) << 10) \| (totalLength & 0x03FF)`. Bits 15–14 are always `00`. `totalLength = 13 + payload.count`. |
| `2..3` | `checksum` | 2 bytes (BE) | `0x0000` (no checksum) or 16-bit rotate-left-1 additive checksum over bytes `4..<totalLength` (`0x0000` encoded as `0xFFFF`). |
| `4..5` | `destination.network` | 2 bytes (BE) | `0x0000` = local/unnumbered, `1...65279` = routable, `0xFF00...0xFFFE` = link-local startup range. |
| `6..7` | `source.network` | 2 bytes (BE) | Sender's AppleTalk network number. |
| `8` | `destination.node` | 1 byte | `1...254` unicast, `0xFF` broadcast, `0x00` any router directly connected to target network (e.g., NBP `FwdReq`). |
| `9` | `source.node` | 1 byte | Sender's AppleTalk node ID (`1...254`; `0` and `255` rejected by `DDPWireDoctor`). |
| `10` | `destination.socket` | 1 byte | SAS (`1` RTMP, `2` NIS/NBP, `4` AEP, `6` ZIP) or DAS (`128...254`). |
| `11` | `source.socket` | 1 byte | Sender's DDP socket number. |
| `12` | `protocolType` | 1 byte | `1` RTMP Data, `2` NBP, `3` ATP (ASP/AFP/PAP), `4` AEP, `5` RTMP Req, `6` ZIP, `7` ADSP, `22` (`0x16`) MacIP, `>= 8 && != 22` custom/application. |
| `13..<totalLength` | `payload` | `0...586` bytes | `DDPConstants.maxPayloadSize = 586` bytes → max total DDP wire message is **`599` bytes**, fitting comfortably within a single UDP/DTLS/SCTP packet without fragmentation. |

### 6.2 Always-On Three-Tier Low-Latency DDP Priority Scheduler (`P2PGameModeScheduler`)

Both `P2PRouterPort` and `P2PAppleTalkService` route all outbound DDP datagrams through an always-on bounded three-tier priority queue (`P2PGameModePriorityQueue`, `maxDepth = 256`) so real-time Classic Mac LAN games and AEP latency probes never stall behind bursty NBP/RTMP/ZIP/printer chatter over WAN WebRTC links.

#### Classification Precedence (`P2PGameModeClassifier.classify`)

Evaluated strictly in order:

| Step | Condition | Assigned `P2PDDPPriority` | Rationale |
| --- | --- | --- | --- |
| **1** | `protocolType` in `{1 (RTMP Data), 5 (RTMP Req), 2 (NBP), 6 (ZIP)}` | `.background` (`2`) | Periodic control-plane & discovery broadcasts |
| **2** | `protocolType == 4` (AEP Echo) | `.realtimeGame` (`0`) | Keeps live round-trip latency/jitter measurements accurate |
| **3** | `source.socket` or `destination.socket` in registered `gameLobbySockets` | `.realtimeGame` (`0`) | Active LAN game lobbies discovered via NBP |
| **4** | `protocolType == 3` (ATP) and `source.socket` or `destination.socket` in `printerSockets` | `.background` (`2`) | Deprioritizes bulk PAP print spooling |
| **5** | `protocolType >= 8 && protocolType != 22` (not MacIP) | `.realtimeGame` (`0`) | Application/custom DDP protocols (Marathon token-ring, Bolo, Spectre, NetTrek, MazeWars+) |
| **6** | All other types (ATP `3` for ASP/AFP, ADSP `7`, MacIP `22`) | `.interactive` (`1`) | Interactive file sharing & session protocols |

#### Dispatch Order, Anti-Starvation & Congestion Shedding

- **Tier Ordering:** `.realtimeGame` (`0`) dequeues before `.interactive` (`1`), which dequeues before `.background` (`2`), with strict FIFO ordering within each tier.
- **Bounded Anti-Starvation (`maxConsecutiveHighPriorityBeforeBackground = 8`):**
  - A counter `consecutiveHigherPriorityDispatches` increments whenever a `.realtimeGame` or `.interactive` packet is dequeued *while `.background` is non-empty* (reset to `0` when `.background` is empty).
  - Once `consecutiveHigherPriorityDispatches >= 8` and `.background` is non-empty, the next dequeue **must** yield 1 `.background` packet, resets the counter to `0`, and increments `stats.backgroundAntiStarvationDispatched`.
  - Guarantees RTMP, NBP, and ZIP keepalives never starve under a saturated AFP transfer or continuous game stream.
- **Congestion Shedding (`count >= maxDepth`, default `256`):**
  - Enqueuing `.realtimeGame`: evicts oldest `.background` (`droppedBackground += 1`), else oldest `.interactive`, else oldest `.realtimeGame`.
  - Enqueuing `.interactive`: evicts oldest `.background` (`droppedBackground += 1`), else drops the new packet (returns `false`).
  - Enqueuing `.background`: immediately drops the new packet (`droppedBackground += 1`, returns `false`).

---

## 7. Network Number Remapping & Routing / Isolation Invariants

### 7.1 Automatic Network Number Remapping (`NetworkNumberRemapper`)

Two friends running independent AppleTalk LANs frequently pick identical cable ranges (e.g., both use `100-105` or `1-10`). `NetworkNumberRemapper` implements RFC 1504-style transparent address translation per peer so Chooser, Zones, AFP, and PAP interoperate with zero manual renumbering.

#### Alias Allocation Algorithm (`updateMappings(remoteRanges:occupiedRanges:)`)

- **Alias pool:** `40000...64999` (`aliasPoolStart = 40000`, `aliasPoolEnd = 64999`), intentionally avoiding common low LAN numbers (`1...9999`) and the link-local Phase 2 startup range (`65280...65534` / `0xFF00...0xFFFE`).
- `claimed` starts with `occupiedRanges` from all other router ports or attached peers.
  1. **Sticky preservation, for all ranges first:** Every advertised `remoteRange` that has an alias which does not overlap `claimed` keeps it, and the alias is added to `claimed`. Only then do the other ranges get one. Otherwise a new network with a low number would take the alias of an older one, and open AFP sessions and print jobs would end. Aliases from the peer's last link count too, for the 10 minutes in which they are reserved for it.
- Then, for each advertised `remoteRange` without an alias:
  2. **Identity preference:** If `remoteRange` itself does not overlap `claimed`, create a 1:1 identity mapping (`localAliasRange == remoteRange`).
  3. **Collision allocation:** Otherwise scan `40000...64999` for the lowest contiguous range of identical width `width = remoteRange.end - remoteRange.start` that does not overlap any range in `claimed` (jumping past each blocker to `blocker.end + 1`). A peer may change its routes as often as it likes, so `claimed` is kept sorted and merged, and no step goes through all of it for each range.
  4. Append the chosen `localAliasRange` to `claimed` so subsequent ranges never collide with it.
  5. If no free range is wide enough, the route gets **no** mapping and is not installed. It must not be passed through unchanged, because its numbers already belong to a local cable or another peer.
- **Per-peer limits:** at most 512 ranges and 8,192 network numbers in total. Ranges containing network 0 are ignored. Of the zones, at most 255 per range (*Inside AppleTalk, 2nd Ed.*, Ch. 8) and 2,048 per peer are kept; empty names and names of more than 128 bytes are left out. A receiver keeps only what is within these limits.
- **Standalone nodes** (Section 7.2) do not know the cables around them, so they never use an identity mapping for `1...9999` or `65000...65535`; these ranges always get an alias.
- **Simultaneous peers:** All `P2PRouterPort`s on one router share a `NetworkAliasRegistry`. It adds every other port's claims to `claimed` and records the new claim under one lock, so two peers that advertise the same range at the same moment never receive the same alias, even before the router has installed either route. When a port closes, its claim stays reserved for the same peer for 10 minutes (§7.3, Invariant 4).

#### Directional Packet Rewriting Rules

When a peer has any non-identity alias (`!alias.isIdentity`):

- **Ingress (`rewriteIngress`, Remote → Local):**
  - Rewrites **DDP `source.network`** (`remoteRange → localAliasRange`).
  - Leaves **DDP `destination.network`** untouched (it already names a host on our local LAN, translated by the remote peer's egress remapper).
  - If `protocolType == 2` (NBP), rewrites the 2-byte network field inside **every** NBP tuple (`BrRq`, `LkUp`, `LkUp-Reply`, `FwdReq`) using `remoteRange → localAliasRange`.
- **Egress (`rewriteEgress`, Local → Remote):**
  - Rewrites **DDP `destination.network`** (`localAliasRange → remoteRange`).
  - Leaves **DDP `source.network`** untouched (it names our local LAN and will be translated into the remote peer's alias space by its ingress remapper).
  - If `protocolType == 2` (NBP), rewrites the 2-byte network field inside **every** NBP tuple using `localAliasRange → remoteRange`.
- **NBP Tuple Walk:** Parses byte 0 (`tupleCount = payload[0] & 0x0F`), skips 2-byte NBP header, and for each tuple rewrites bytes `+0..+1` (`netHi, netLo`), skips `node(1) + socket(1) + enumerator(1)`, then skips the three Pascal length-prefixed strings (`object`, `type`, `zone`).
- **DDP Checksum Recalculation:** If the original datagram had `checksum != 0`, `rebuildDatagram` recomputes the 16-bit Inside AppleTalk Ch. 4 checksum over the rewritten packet; if `checksum == 0`, it remains `0`.

### 7.2 Standalone vs. Router-Bridged Modes & `.softSeed` Safety

| Aspect | Standalone Mode (`P2PAppleTalkService`) | Router-Bridged Mode (`P2PRouterPort` + `AppleTalkRouter`) |
| --- | --- | --- |
| **Activation** | Always active whenever `P2PManager` is running | Hot-plugged dynamically via `router.attachPort(_:)` when a Trusted Peer has `allowRouterBridge == true` (never for Public Guests) |
| **Interface / Role** | Implements `AppleTalkDatagramIO` + `AppleTalkSelfAddressingIO` on `(defaultVirtualNetwork, defaultVirtualNode)` | Implements `RouterPort` with `kind = .p2p`, `isExterior = true`, `isExtended = true`, `supportsMulticast = false`, `seedMode = .nonSeed`, `id = "p2p-<peerID[0..12]>"` |
| **Who can communicate** | Local AfterTalk app's `AFPServerCore`, `AFPClient`, `PAPClient`, `PAPServer`, `NBPBrowseService` ↔ remote P2P peers | Local Classic Macs on EtherTalk / UDP Ethernet / LToUDP / TashTalk / ARAP ports ↔ remote P2P peers (and remote bridged LANs) |
| **Multiplexing / Learning** | Broadcasts (`dest.net == 0 \|\| dest.node == 0xFF`) fan out to all peers; unicasts route by the networks each peer advertised on `"ctrl"`, plus its key-derived virtual network, after remapping, and are dropped when no connected peer owns the network; never learns networks from datagrams | Full Phase 2 RTMP + ZIP + NBP `BrRq`↔`LkUp`↔`FwdReq` routing across local ports and each attached `P2PRouterPort` |

#### The local node on the links to peers

A native node opens sockets on its P2P link through one `AppleTalkSocketHost` (`P2PManager.startAppleTalkNode()`), the only reader of `P2PAppleTalkService`. It needs no network interface, no raw packet access, and no LAN bridge. In a program that runs Peer Sharing, the interface name `p2p` stands for this node (`PeerAppleTalkNode`):

- **File server:** `AFPServerCore` listens on DDP socket `250` of the node, in addition to its other transports (also when it otherwise serves TCP only), and the node answers NBP lookups for `<server>:AFPServer@<zone>`. The server information that it sends to peers does not contain its TCP address.
- **Printers:** `PAPMultiPrinterServer.servePeers` runs the virtual printers on the node as well, each on a free dynamic socket, whenever Peer Sharing and the printers both run.
- **Chooser:** sends NBP `LkUp` for `=:=@*` to all connected peers, whatever zone is selected, and again when a peer connects or leaves, and lists the file servers among the answers, and the printers that AfterTalk has a driver for (PAP printers, and StyleWriters over ADSP). AFP and printer connections open a dynamic socket on the node. The Chooser, saved servers and backups name the peer as well (`p2p:<peer ID>`). A socket opened with such a name sends only to that peer, so a login or a print job never goes to another peer that has the same address later.
- **Permissions:** A peer's permissions cover what it may use here, not what this node uses at the peer. `P2PAppleTalkService` therefore always accepts NBP `LkUp-Reply`, and ATP to a socket from which this node sent the peer an ASP `GetStatus` or `OpenSess` or a PAP `OpenConn` or `SendStatus`. The same goes for ADSP (shared StyleWriters): a socket from which this node sent the peer an Open Connection Request gets the peer's ADSP packets, except new Open Connection Requests.
- **What a peer may not use stays hidden:** `LkUp-Reply` tuples of printers are removed for a peer without `allowPrinting`, and those of file servers for a peer without `allowAppleShare`. Without `allowPrinting`, every datagram to a socket of a printer is dropped, also to one that it opened for a connection. So neither PAP nor ADSP (Color StyleWriter) reaches a printer at a known address, and taking the permission away ends an open job. Public guests never have `allowPrinting`.

`aft daemon` runs the same node while its `p2p` service runs. It offers its `afp_server` volumes by their `p2p_audience` (default `local_only`) and its `print_server` printers. With `transport: {"type": "p2p"}` the printers are on this node only, and need no local AppleTalk network. The services can start in any order. With several `afp_server` services, peers see the one started last. A restart does not count as a new start.

The browser build has its own node (`WASIVirtualEnvironment`), which passes datagrams between the peers and its virtual network.

#### Safe `.softSeed` Probing & Link-Local Startup Range (`0xFF00...0xFFFE`)

When bridging a local LAN to P2P peers, local ports should use `RouterSeedMode.softSeed` so AfterTalk never conflicts with an existing router on the cable:

1. On startup, a `.softSeed` port sends an **RTMP Route Data Request (`0x02`, split-horizon)** and (on extended Ethernet ports) a **ZIP `GetNetInfo` Request with NIL (empty) zone name** across `softSeedProbeTimeout` (default `1200 ms`, re-probing every `min(timeout / 3, 300 ms)`).
2. If an existing seed router answers, the `.softSeed` port adopts its cable range and zones and cancels its fallback timer.
3. If no router answers before the timeout expires, the port asserts its configured seed range/zones and broadcasts RTMP Data.
4. **Startup range (`0xFF00...0xFFFE`, `65280...65534`):** Strictly link-local per *Inside AppleTalk, 2nd Ed.*, Ch. 2/3/4. `AppleTalkRouter` explicitly drops any routed DDP packet whose `destination.network` falls in `0xFF00...0xFFFE` so unseeded startup-range stations are never routed across ports (while direct local replies on the station's own port, such as ZIP `GetNetInfoReply`, are still delivered).

### 7.3 Security & GlobalTalk Isolation Invariants

AfterTalk enforces four defense-in-depth invariants across `AppleTalkRouter`, `P2PRouterPort`, `P2PAppleTalkService`, and `AFPServerCore`:

#### Invariant 1 — Unconditional Exterior-to-Exterior Isolation

All exterior port kinds (`RouterPortKind.isExterior`: `.p2p` and `.aurp`) are **unconditionally isolated from each other**. Neither data packets nor routing/zone advertisements may ever transit:

- `.p2p ↔ .p2p` (Peer A can never reach Peer B through you)
- `.p2p ↔ .aurp` (P2P peers can never reach or leak into an AURP / GlobalTalk tunnel)
- `.aurp ↔ .aurp` (AURP peers never transit through AfterTalk to another AURP peer)

Enforced in both planes:
- **Control plane:** `AppleTalkRouter.exportRoutesAndZones` skips every route where `destIsExterior && srcIsExterior`; `pushExteriorDeletion` returns immediately when `sourcePortIsExterior == true`.
- **Direct requests:** RTMP and ZIP requests that a peer sends to the router itself are answered only from the peer's own networks and those exported to it (`AppleTalkRouter.networksVisible(toPort:)`).
- **Data plane:** `AppleTalkRouter.isCrossPortFlowAllowed` returns `false` unconditionally whenever `inExt && outExt` (called on DDP forwarding, node `0x00` delivery, NBP `BrRq`, and NBP `FwdReq`).

#### Invariant 2 — Strict Directly-Connected-Local-Segments-Only Bridging (`distance == 0 && nextIR == nil`)

Even when `allowLocalLANBridge == true` for a Trusted Peer, P2P LAN bridging is strictly restricted to **directly connected local segments** (*Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-8–5-9, Fig. 5-3). If an external router on your local Ethernet (such as Apple Internet Router 3.0 or `jrouter` connected to GlobalTalk) advertises remote multi-hop networks via RTMP, those indirect routes are **never** exported or bridged over P2P:

- **Control Plane Export (`exportRoutesAndZones`):** For `destKind == .p2p`, requires `isDirectlyConnectedLocalRoute(entry)`:
  ```swift
  !srcPort.config.kind.isExterior && entry.distance == 0 && entry.nextIR == nil
  ```
- **Control Plane Withdrawals (`pushExteriorDeletion`):** Filters `deletedEntries` for `.p2p` ports strictly to `entry.distance == 0 && entry.nextIR == nil`.
- **Data Plane P2P → Local LAN (`isCrossPortFlowAllowed`):** Requires `ingress.policy.allowLocalLANBridge == true` **AND** `destinationRoute.distance == 0 && destinationRoute.nextIR == nil`. Drops any DDP packet or NBP `BrRq`/`FwdReq` targeting an indirect route through an external `nextIR`.
- **Data Plane Local LAN → P2P (`isCrossPortFlowAllowed`):** Requires `egress.policy.allowLocalLANBridge == true` **AND** `isSourceDirectlyConnected(sourceNetwork:onIngress:)` (`sourceNetwork == 0` for unnumbered local startup nodes, or `route.portID == ingress.id && route.distance == 0 && route.nextIR == nil`) checked against **BOTH**:
  1. The outer DDP `source.network`, **and**
  2. For single-tuple NBP requests (`BrRq`, `LkUp`, `FwdReq`), the inner NBP tuple's requestor network (`nbpRequestorNetwork`). This prevents an external LAN router from proxying a remote GlobalTalk host's NBP `FwdReq` into a P2P tunnel by rewriting the outer DDP source to its own local address.

*(Note: `.aurp` exterior ports preserve RFC 1504 multi-hop export/forwarding across local non-exterior ports while still unconditionally obeying Invariant 1.)*

#### Invariant 3 — Wire-Level Inbound Policy Filter (`P2PPacketPolicyFilter`, `PeerServiceGate`)

Executed on every inbound DDP datagram in both `P2PRouterPort` and `P2PAppleTalkService` **before** handoff to `AppleTalkRouter` or local services:

| DDP Protocol Type | Policy Check |
| --- | --- |
| `1` (RTMP Data), `4` (AEP Echo), `5` (RTMP Req), `6` (ZIP) | Always accepted |
| `2` (NBP) | If both `allowAppleShare` and `allowPrinting` are `true`, accepted. Otherwise extracts the first NBP tuple's entity type Pascal string (case-insensitive): rejects `"afpserver"` substring when `!allowAppleShare`; rejects Classic Mac printer types (`"lq"`, `"laserwriter"`, `"imagewriter"`, `"deskwriter"`, `"stylewriter"`, `"grayshare"`, `"printer share"`, `"printershare"`) when `!allowPrinting`. A lookup for all types (`=`) passes; the `LkUp-Reply` packets sent to a peer leave out the services that it may not use. A `LkUp-Reply` from the peer is always accepted: it names what the peer offers, and the permissions cover only what it may use here. |
| Any type to a socket known to be a printer's or a file server's | Rejected when `!allowPrinting` or `!allowAppleShare`. The node learns this from the packets it sends to the peer: NBP `LkUp-Reply`, and the replies to PAP `OpenConn` and ASP `OpenSess`, which name the socket of the connection. |
| `3` (ATP) request to a socket that is not known | Rejected when `!allowPrinting` and the second user byte is a PAP `OpenConn` (1) or `SendStatus` (8), and when `!allowAppleShare` and the first is an ASP `GetStatus` (3) or `OpenSess` (4) whose bytes do not also read as a PAP `OpenConn` (`x, 1, 0, 0`), so knowing an address does not help. An `OpenSess` of that shape names ASP version 0, which `ASPServer` refuses with `aspBadVersNum` (−1066); a reply that opened an ASP session marks its socket a file server's all the same. Otherwise as in the next row. |
| `22` (MacIP) | Accepted iff `allowLocalLANBridge`, because a gateway leads to the networks here. `P2PAppleTalkService` never accepts it, nor anything to socket `72`, where a MacIP gateway hands out addresses: only a router port bridges. |
| All other types (ATP/ASP/PAP `3`, ADSP `7`, games) | Accepted iff `allowAppleShare \|\| allowPrinting \|\| allowLocalLANBridge` |

#### Invariant 4 — Fail-Closed Exterior Export & Synchronous AFP Origin Attribution

- During `P2PRouterPort.open()` (before `activePorts[port.id]` is registered), `AppleTalkRouter.attachPort` passes `fallbackKind` and `fallbackPolicy` into `exportRoutesAndZones` so initial `routesSync` enforces identical isolation rules (and unknown ports fail closed with `([], [:])`).
- **Source ownership:** An inbound datagram is dropped unless its source is a unicast node on a network that this peer advertised on `"ctrl"`, after remapping (standalone mode also accepts its key-derived virtual network). Source network 0 is dropped as well. Without this rule a guest could write the address of a trusted peer, or of the local LAN, into the source field and get that origin's access. The one addition is a router-bridged peer's own router, which sends NBP and ZIP datagrams, and only those, from its key-derived network although it advertises just the cables behind it.
- **Reaching a standalone peer's server from a browser node:** The in-page machine answers AARP for the networks of standalone peers itself, although it also has a router. It treats the key-derived network of each connected peer, and only that one, as directly reachable, so the check that ties an AFP session to a verified hardware address asks for the peer's address and not the router's. The entry goes when the peer disconnects. Networks that a peer merely advertises are not included, so an AFP session to a server on one of them is refused in this mode.
- **Sessions from a peer's number:** the server asks whether the `OpenSess` request really arrived over that peer's link. A computer on the local network can use any network number, so a session that did not arrive over the link gets only what both the peer and a local guest may do, and needs the same login as any local computer. One peer has at most 32 sessions, and a session without a login ends after 10 minutes.
- `P2PManager.PeerOriginTable` maintains a lock-protected synchronous map from each peer's virtual network and remapped alias ranges to `AFPSessionOrigin`. The networks of a departed peer stay attributed to it for 10 minutes, because an ASP session can outlive the link. A new offer to it changes nothing in this: the peer can still be offline. It has its networks again once it has sent its routes over the new link. For the same time no other peer can get them: `DepartedNetworks` counts them as occupied, so that what a server still sends on that session does not reach somebody else. Of a guest only the key-derived network is kept, for at most 256 guests. `PeerOriginTable` powers both `AFPServerConfig.sessionOriginResolver` and `dynamicAccessResolver`.

---

## 8. Sequence Diagrams & Wire Examples

### 8.1 Peer Pairing & Nostr Signaling

```mermaid
sequenceDiagram
    participant Alice as Alice (Native / Browser)
    participant Relay as Nostr Relay Pool (wss://)
    participant Bob as Bob (Native / Browser)

    Note over Alice,Bob: Both use ephemeral secp256k1 keys for outer NIP-01 envelopes
    Alice->>Relay: REQ Directory (kind 20000/30078, #t=SHA256("aftertalk.directory.v2"))
    Alice->>Relay: REQ Inbox (kind 20000/30078, #t=SHA256("aftertalk.inbox.v2:"+aliceID), since=now-7d)
    Bob->>Relay: EVENT kind 20000 #t=Directory: Signed(DirectoryCard) with Bob's keys and PoW, no IP/SDP
    Relay-->>Alice: EVENT Directory card for Bob

    Note over Alice: Or Alice has only Bob's Peer Code
    Alice->>Relay: REQ Key card (#t=SHA256("aftertalk.keycard.v2:"+bobID))
    Relay-->>Alice: EVENT kind 30078: Bob's keys, encrypted under bobID
    Alice->>Alice: check that SHA256(keys) is bobID

    Note over Alice: Alice sends Trust Request (works even if Bob is offline)
    Alice->>Relay: REQ Pairwise (#t=SHA256("aftertalk.pair.v2:"+lo+":"+hi))
    Alice->>Relay: EVENT kind 30078 #t=Inbox(Bob), d=rand16: Base64(Seal(Bob, Signed(trust_request)))
    Relay-->>Bob: EVENT Inbox(Bob) (live or on reconnect within 7 days)
    Bob->>Bob: unseal, verify PoW, verify both signatures

    Note over Bob: Bob approves (or auto-approves via one-time inviteToken)
    Bob->>Relay: REQ Pairwise (#t=SHA256("aftertalk.pair.v2:"+lo+":"+hi))
    Bob->>Relay: EVENT kind 30078 #t=Inbox(Alice), d=rand16: Base64(Seal(Alice, Signed(trust_accepted)))
    Relay-->>Alice: EVENT Inbox(Alice)

    Note over Alice: Creates a one-time X-Wing key pair
    Alice->>Relay: EVENT kind 20000 #t=Pairwise: Base64(Seal(Bob, Signed(offer: sessionNonce, sdp, one-time public key)))
    Relay-->>Bob: EVENT Pairwise offer
    Bob->>Relay: EVENT kind 20000 #t=Pairwise: Base64(Seal(Alice, Signed(answer: sessionNonce, sdp, X-Wing ciphertext, offer hash)))
    Relay-->>Alice: EVENT Pairwise answer
    Note over Alice,Bob: Both derive the channel keys from the X-Wing secret and both signed messages
```

### 8.2 WebRTC DataChannel Session & `"ctrl"` Route Sync

```mermaid
sequenceDiagram
    participant Alice as Alice (P2PRouterPort)
    participant WebRTC as ICE / STUN / TURN + DTLS 1.2 + SCTP
    participant Bob as Bob (P2PRouterPort)

    Alice->>WebRTC: ICE connectivity checks (STUN srflx / TURN relay if needed)
    Bob->>WebRTC: ICE connectivity checks
    Alice->>Bob: DTLS 1.2 ClientHello / ServerHello (ECDSA cert matched to SDP SHA-256 fingerprint)
    Bob-->>Alice: DTLS 1.2 Finished (SCTP association established)
    Alice->>Bob: DCEP OPEN "ddp" (unordered, maxRetransmits=0, binary)
    Alice->>Bob: DCEP OPEN "ctrl" (ordered, reliable, binary UTF-8 JSON)

    Note over Alice,Bob: Every message below is an encrypted record
    Alice->>Bob: ["ctrl"] {"hello":{"peerID":"...","displayName":"Alice","zoneName":"Studio","virtualNetwork":44644,"localNode":1}}
    Bob->>Alice: ["ctrl"] {"hello":{"peerID":"...","displayName":"Bob","zoneName":"Lab","virtualNetwork":21903,"localNode":1}}
    Alice->>Bob: ["ctrl"] {"routesSync":{"routes":[{"networkStart":100,"networkEnd":105,"distance":1,"zones":["Studio"]}]}}
    Bob->>Alice: ["ctrl"] {"routesSync":{"routes":[{"networkStart":100,"networkEnd":105,"distance":1,"zones":["Lab"]}]}}

    Note over Alice: Collision on 100-105 -> NetworkNumberRemapper allocates alias 40000-40005 for Bob
    Note over Bob: Collision on 100-105 -> NetworkNumberRemapper allocates alias 40000-40005 for Alice

    Alice->>Bob: ["ddp"] Raw 13..599B Long-Header DDP datagrams (priority scheduled)
    Bob-->>Alice: ["ddp"] Raw 13..599B Long-Header DDP datagrams (priority scheduled)

    Alice->>Bob: ["ctrl"] {"goodbye":{}}
    Note over Alice,Bob: Both routers withdraw remote routes/zones and close PeerConnection
```

### 8.3 Colliding-LAN DDP & NBP Flow with Network Number Remapping

Both Alice's local Ethernet and Bob's local Ethernet use cable range `100-105`. Alice's Classic Mac (`100.42`) opens Chooser in zone `"Lab"` and discovers Bob's Classic Mac (`100.77`):

```mermaid
flowchart LR
    MacA["Alice's Mac SE/30 (100.42)"] -->|"1. NBP BrRq: src=100.42, tuple=100.42:200, zone=Lab"| RouterA["Alice's AfterTalk Router (Alias 40000-40005 -> Bob 100-105)"]
    RouterA -->|"2. Egress Remap: dst=100.0 (from 40000.0), src=100.1, NBP FwdReq tuple=100.42:200"| Tunnel["WebRTC 'ddp' DataChannel (DTLS 1.2 + SCTP)"]
    Tunnel -->|"3. Ingress Remap: src=40000.1 (from 100.1), NBP tuple=40000.42:200"| RouterB["Bob's AfterTalk Router (Alias 40000-40005 -> Alice 100-105)"]
    RouterB -->|"4. Local NBP LkUp in zone Lab: requestor=40000.42:200"| MacB["Bob's Quadra 800 (100.77)"]
    MacB -->|"5. NBP LkUp-Reply: src=100.77 -> dst=40000.42, tuple=100.77:250 AFPServer"| RouterB
    RouterB -->|"6. Egress Remap: dst=100.42 (from 40000.42), src=100.77, tuple=100.77:250"| Tunnel
    Tunnel -->|"7. Ingress Remap: src=40000.77 (from 100.77), dst=100.42, tuple=40000.77:250"| RouterA
    RouterA -->|"8. Deliver to Alice's Mac: Bob's AFPServer appears at 40000.77:250"| MacA
```

#### Concrete Wire Example (Step 5 → Step 7 NBP `LkUp-Reply` Rewrite)

1. **Before Bob's egress remap (on Bob's LAN):**
   - Long DDP header: `dst = 40000.42.200` (`0x9C40 0x2A 0xC8`), `src = 100.77.2` (`0x0064 0x4D 0x02`), `type = 0x02` (NBP)
   - NBP payload: `[0x31, nbpID, 0x00, 0x64, 0x4D, 0xFA, 0x00, ...]` (`func=3 LkUp-Reply`, `count=1`, tuple addr `100.77.250`)
2. **On the WebRTC `"ddp"` wire (after Bob's `rewriteEgress`):**
   - Long DDP header: `dst = 100.42.200` (`0x0064 0x2A 0xC8` — remapped `40000 → 100`), `src = 100.77.2` (`0x0064 0x4D 0x02` — untouched)
   - NBP tuple addr: `100.77.250` (not in Bob's alias range `40000-40005`, untouched)
3. **Delivered on Alice's LAN (after Alice's `rewriteIngress`):**
   - Long DDP header: `dst = 100.42.200` (untouched), `src = 40000.77.2` (`0x9C40 0x4D 0x02` — remapped `100 → 40000`)
   - NBP tuple addr: `40000.77.250` (`0x9C40 0x4D 0xFA` — remapped `100 → 40000`), DDP checksum recomputed if non-zero.

Alice's Mac SE/30 now opens an ASP/AFP session directly to `40000.77:250`, and every subsequent ATP/ASP datagram translates symmetrically in both directions.

---

## 9. Known Limitations & Future Extensions

- **DDP-Only Tunneling (Non-Goal: Raw TCP/IP):** AfterTalk P2P tunnels AppleTalk Layer-3 DDP datagrams only. AFP-over-TCP (DSI port 548), HTTP, and general IPv4/IPv6 traffic are intentionally out of scope.
- **No Transitive Multi-Hop P2P Mesh:** Only chat lines pass from peer to peer (§11). Exterior-to-exterior transit (`.p2p ↔ .p2p`, `.p2p ↔ .aurp`) is unconditionally disabled to preserve pairwise trust boundaries and prevent GlobalTalk routing loops.
- **Browser WASI Identity Backup Export/Import:** `.aftkey` PBKDF2 + AES-GCM export/import is currently supported only in native Swift builds (`P2PIdentityError.unavailableOnWASI` on WASI).

---

## 10. Remote Admin Handshake & Signaling (`aft daemon`)

Remote management of a daemon uses the ordered, reliable `"admin"` DataChannel, a WebSocket (`/ws`), or the local control socket. All three start with the same handshake. Implementation: `Sources/AfterTalkDaemon/AdminHandshake.swift`, `P2PAdminSignaling.swift` and `AdminPairing.swift`; browser client: `scripts/wasm/admin/`.

### 10.1 Handshake Version 3

Each frame is one CBOR value (RFC 8949). The client knows the daemon's ID, the hash of its keys (§2.1), beforehand, from the `aftadmin1…` key or an earlier pairing.

| # | Direction | Encrypted | Content |
|---|---|---|---|
| 1 | client → daemon | no | `handshake_version` = 3, `key_exchange` (one-time X-Wing public key) |
| 2 | daemon → client | no | `handshake_version` = 3, `daemon_keys` (key bundle), `key_exchange` (X-Wing ciphertext), `signature` |
| 3 | client → daemon | yes | `client_keys` (key bundle), `client_label`, `pairing_proof` (first connection only), `signature` |
| 4 | daemon → client | yes | `accepted` or `rejected` |

```
frame 2 signature = sign(daemon, "aftertalk.admin-daemon.v2", SHA256(frame 1) || daemonID || X-Wing ciphertext)
transcript        = SHA256("aftertalk.admin-session.v3" || SHA256(frame 1) || SHA256(frame 2))
pairing_proof     = HMAC-SHA256(SHA256(oneTimeSecret), clientID || daemonID || transcript)
frame 3 signature = sign(client, "aftertalk.admin-client.v2", transcript || pairing_proof)
```

`sign(node, label, message)` is the composite signature of §3.2. Frames 3 and 4 and everything after them are records as in §4.4, with this `transcript`, the channel name `admin`, the client as `initiator`, and strict order.

- The client says nothing about itself before frame 2 has proved that the daemon holds the expected keys.
- The daemon takes the role from the keys that signed frame 3.
- The one-time secret is never sent.
- Somebody in the middle who forwards every frame sees only ciphertext. The layer below (DTLS, TLS or a local socket) is therefore not trusted, and the browser client does not depend on its certificate.
- Both sides refuse a peer that does not speak version 3. There is no fallback to a weaker exchange.
- The daemon rejects frame 1 in the clear, because there are no keys yet. Such a message proves nothing about its sender.

**Admin keys** (`aftadmin1…`) are Bech32 (§2.2) of `0x02 || daemonID (32B) || oneTimeSecret (32B)`.

### 10.2 Signaling Messages

SDP offers and answers are signed and sealed messages (§3.2, label `aftertalk.admin-signal.v2`) in kind `20000` events on the topic `SHA256("aftertalk.admin.v2:" + daemonPeerID)`. The client gets the daemon's keys from its key card (§3.2.1). An offer brings the client's keys. The payload:

```json
{ "version": 3, "kind": "admin_offer", "sdp": "v=0…", "invite_proof": "<Base64>", "timestamp": 1735387200 }
```

An answer has `kind` = `admin_answer` and `offer_hash`, the Base64 of the offer's `SHA256(signed)`. Answers to another offer are ignored, and so is every message that is more than 300 seconds off or was handled before. A client that has not paired yet adds `invite_proof`:

```
invite_proof = HMAC-SHA256(SHA256(oneTimeSecret), clientID || daemonID || SHA256("aftertalk.admin-offer.v3" || sdp))
```

The daemon ignores offers from unknown keys without the proof of an open invite. Strangers can therefore not use up its connections. The keys that signed the offer are the only ones that may complete the handshake.

---

## 11. The Lobby (Shared Chat Room)

The Lobby is one chat room that all nodes share which are connected through any chain of Trusted Peers. Each node hosts it for its own network, keeps the newest lines and passes them on. No node is in charge, and the room goes on when one stops. Implementation: `Sources/AfterTalkChat/Lobby/` and `Sources/AppleTalkP2P/P2PManager+Lobby.swift`. Native and browser nodes take part while Peer Sharing and the Lobby are on. The browser derives its Lobby keys in JavaScript and shares the Swift mesh and mail implementation. A local demo connection alone does not grant Lobby access.

**What is passed on are chat lines, never AppleTalk packets.** The isolation rules of §7.3 stay as they are: a friend of a friend can read and write in the Lobby, and can't reach anything else. Public Guests (§2.4) take no part.

Everything in the Lobby can be read by everyone in it and by each node that passes it on, except what is sealed for one node (§11.7).

### 11.1 Lobby ID

A node signs with keys made for the Lobby only, so that others there don't learn its peer ID:

```text
lobbySeed = HKDF-SHA256(IKM = seed, salt = "aftertalk.identity.v2", info = "lobby", L = 32)
```

All keys follow from `lobbySeed` as in §2.1, and the **Lobby ID** is the hash of their bundle, made like a peer ID.

Trusted peers tell each other which one is theirs, with the control message `lobbyID` (§5) at the start of each link. It carries the bundle of the Lobby keys and their signature over the text `aftertalk.lobby-owner.v1:<peer ID of the sender>:<peer ID of the recipient>`. So a peer can't claim someone else's Lobby ID. Nobody else learns it, except a node that gets a link request (§11.7).

### 11.2 Records

```text
content   = kind (1B) || Lobby ID of the author (32B) || run (8B) || number (4B) || time (8B) || body (at most 10240B)
signature = composite signature (§3.2) of content, with the label "aftertalk.lobby.v1"
```

Integers are big-endian. Nodes pass on both as they are.

| Kind | Meaning |
| --- | --- |
| `1` line | Part of the conversation. Numbers count up from 1 within a run. |
| `2` presence | Who is at the author's node now. Its number counts the presences of the run, apart from the lines. Only the one with the highest number counts, whatever its time says, because the author's clock may have been set back. An empty body means nobody. Repeated every 5 minutes and forgotten after 15. Of one author, the two runs with the highest stamps count. |

- **Run:** a random number, new with each start of the program. So no number is used twice, even if a node lost its files or two computers have the same keys.
- **Time:** milliseconds since 1970, later than every line that the author had received (a hybrid logical clock). The only exception are lines more than 20 minutes ahead, left from before a wrong clock was corrected, which other nodes don't show yet. `time || Lobby ID || run || number` is the line's **stamp**. Sorting by stamp gives the same order everywhere, in which an answer never comes before what it answers.

### 11.3 What a Node Keeps

- Up to **2,000** lines, of the last **7 days**. When there are more, the oldest line of the author who has most is dropped, and of several such authors the one with the lowest stamp. So nobody pushes out what the others said, and nodes that have received the same lines keep the same ones. For the age, a node takes its own clock or the corrected one (below), whichever is behind, because a dropped line never comes back.
- A line that it still has, that is older than 7 days, or that is not later than a dropped one of the same author is refused. This stops loops and repetitions without a hop count.
- A line more than **10 minutes** ahead of the node's clock waits until its time has come, and is neither shown nor passed on before. An answer to it has a later time and so waits as well. A line more than a day ahead is refused.
- A node compares its clock with those of its peers (`hello`) and uses the middle of all, its own included, if that is more than a minute away. Of two it takes the one ahead, but not if that is more than about a day, because one peer alone may be wrong. Nor does one alone change what several agreed on. Without peers, the last correction stays. If its clock was set, it starts the exchange again with a new `hello`.

### 11.4 Messages

Two nodes speak over an ordered, reliable channel. Messages are the JSON encodings of `LobbyMessage`:

| Message | Contents | When |
| --- | --- | --- |
| `hello` | version `1`, a random session number, the session that it answers (if any), the sender's time | First, and once in answer to each new session. A side takes nothing else before a `hello` that answers its session. |
| `have` | the floor (the newest stamp that it refuses as too old) and for each run (the first 16 bytes of the author, and the number) the ranges of numbers that it has or has dropped, ascending | After `hello`, and every 10 minutes in case something was missed |
| `records` | records, and the keys of their authors where they are new on this link | |
| `received` | how many records arrived in this session | After `records` |
| `leave` | | The Lobby was turned off |
| `picture` | `find`, `found`, `get` or `piece` (§11.10) | Somebody looks at a picture |

- **Order:** a node sends the lines that the peer lacks in the order in which it received them itself, old ones and new ones alike. So whoever gets a line has got what its author had seen, or gets it first, unless the sender has dropped that to make room. When a message could not be sent, nothing more goes out on that link until the exchange starts again with a new hello.
- **Flow control:** once 256 KiB of records are on the way, no more are added until `received` comes. A node delays it for a peer that sends more than 20 records a second after the first 4,000, and takes nothing more from one that doesn't wait. A line that pushes out another one counts as 4 records, a new session or a `have` as 200. Until the peer has waited, a node doesn't answer a new session and ignores further `have`.
- **New authors:** a peer can bring 200 authors of whom the node has nothing, and one more every 10 seconds. `received` waits for that too, and once the peer is 100 ahead, records of more such authors are not taken and come again with a later `have`. Anyone can make new Lobby IDs, and without this limit a few thousand would push out everybody. What a peer has used up still counts when it connects again.
- **Verification:** the hash of an author's keys must be its Lobby ID, and the signature must be valid. Anything else is dropped.

Nobody can be removed from the Lobby as a whole. A node that doesn't want to show someone's lines still passes them on, so that the others don't miss any.

A node says `hello` on a link as soon as it carries data. If a message can't be sent, it starts the exchange on that link again.

### 11.5 Contents

The body of a record is JSON:

| Record | Body |
| --- | --- |
| line | `{"kind": "say", "node": "Anna's Mac", "person": {"name": "Anna's Mac"}, "text": "Hello"}`. The kind `do` is for what someone does, as in "Anna's Mac waves". `react` and `unreact` are for a reaction and for taking one back; the text is then one emoji. |
| presence | `{"node": "Anna's Mac", "people": [{"name": "Anna's Mac"}, {"name": "Ben", "computer": "Macintosh SE/30"}], "idle": [1]}` |

A line can have `styles`, for example `[6, 0, 4, 17]`: six characters (Unicode scalars) plain, then four in bold red. They are pairs of a length and a look, which is the same number as for classic Macs ([CLASSIC_CHAT_PROTOCOL.md](CLASSIC_CHAT_PROTOCOL.md) section 2). What follows the last pair is plain, pairs after the 19th don't count, and a list that makes no sense counts as plain. The text itself has no marks in it.

A reply and a reaction say in `about` what they belong to: `{"to": <stamp>, "name": "Ben", "text": "Lunch?"}`. `to` is the stamp of that line (§11.2): `{"time": 1735387200000, "run": {"author": "<Base64>", "number": 7}, "number": 12}`. `name` and the first 80 characters of `text` are for nodes that don't have the line any more. Nodes that do have it show their own copy, so a wrong quote can't put words in someone's mouth there. A reaction to a line that a node doesn't have is not shown, and neither is one without `about` or with a text that is no emoji.

`computer` names the computer behind the node from which someone takes part, and is left out for the one that runs AfterTalk. AfterTalk gives its user the name of the node, and shows the two as one entry. Only the first 32 people of a node count. Names are only what a node says about itself and its people; the Lobby ID is what can't be faked. `idle` has the places in `people`, counted from 0, of those who have not touched their mouse or keyboard for five minutes. It is left out when there are none.

Before showing them, a node removes control and format characters and cuts names to 30 characters and texts to 500. It passes on bodies that it doesn't understand and doesn't show them.

### 11.6 Classic Macs

While the Lobby is turned on, a node opens a room named `Lobby` on its own AppleTalk networks, which Macs enter with GlobalTalk Chat or AfterTalk Chat ([its protocol](CLASSIC_CHAT_PROTOCOL.md)). Whoever is in that room is one of the node's `people`, and what they write becomes a line of the node.

- The Macs see people of other nodes as `node/person`, such as `Studio/Ben`, and someone with the name of the node as `Studio/AfterTalk`. AfterTalk Chat lists them under their nodes instead, and someone with the name of the node as that node. The room shortens the names to 30 characters, at least 12 for the node. A slash in the nickname of someone in the room itself becomes a hyphen, so nobody can look like a person at another node.
- The first line that a Mac gets is a note that the room reaches people beyond the friends of this node. It is not a line of the Lobby.
- Only Macs on the same cable as the node find the room or can log in. Requests from networks behind a router are not answered, because they can come from a peer, a Public Guest or a worldwide network, whose people would then speak in the name of this node. A cable's own networks are 0, the node's own number, the startup range and the range that the cable's router tells (*Inside AppleTalk*, 2nd Ed., Ch. 4 pp. 4-7 to 4-9 and Ch. 8 p. 8-9).

### 11.7 Link Requests

Someone in the Lobby can ask the node of someone else there to become a Trusted Peer (§2.4), also if neither is in the Directory: being in the Lobby is the choice to be seen. Only the node that is asked learns the peer ID of the one that asks.

The request is a line (kind `1`) with a sealed body, so it also waits for a node that is switched off:

```text
body      = SealedMessage (§3.2) of plaintext to the Lobby keys of the recipient, with the label "aftertalk.lobby-sealed.v1"
plaintext = type (1B) || Lobby ID of the author (32B) || payload
payload   = SignedMessage (§3.2) of an inbox message (§3.4) with the sender's peer keys included,
            recipient = Lobby ID of the recipient, label "aftertalk.lobby-link.v1"
```

- A sealed body begins with the byte `01`, which JSON never does. Each node tries to open every sealed line, because nothing says whom it is for. All can see who sent something sealed, when, and how long it is.
- The Lobby ID in the plaintext must be that of the line's author, so nobody can send a copy as their own.
- Type `1` is a link request. The inbox message has the kind `trust_request` and an `inviteToken` that the sender made for this request.
- The recipient's user finds it among the other Trust Requests, and the same rules apply: no blocked peers, nothing twice, nothing older than 7 days. The token does **not** make the sender trusted there. A node handles one request from a Lobby ID in 10 minutes.
- An approval is the usual `trust_accepted` through the Trust Inbox, with the same `inviteToken`. The sender has never seen the peer ID it comes from, so it accepts it only with a token that it made and that was not used yet. Any approval with the token uses it up. Tokens of link requests count for 90 days, because the request can wait for its user, and end when the sender revokes or blocks a peer.
- The two nodes then reach each other like all Trusted Peers, so they need a relay in common (§3).

### 11.8 Messages to One Person

A message to one person is a sealed line too (§11.7), with the type `2`. Its payload is JSON:

```json
{"kind": "say", "node": "Studio", "from": {"name": "Studio"}, "to": {"name": "Attic"}, "text": "Hello"}
```

- `kind` and `about` are as in a line (§11.5), where `to` is then the stamp of another message between the same two people. `node` is the name of the sender's node. `from` and `to` are people in the form that presences use. Names and text have the same limits as in the room, and a message can have the same `styles`.
- It is encrypted to the recipient's **node**, so that node's user can read it, also where `to` names a person at a Mac behind it. AfterTalk only writes to its own users so far, because GlobalTalk Chat has no messages to one person.
- Whether somebody is writing is never part of a line, as all nodes would see and keep it. Two nodes with a link of their own tell each other with the control message `lobbyTyping` (§5), only between Trusted Peers, and say it again every 4 seconds. It ends after 8 seconds without a word and when the message arrives, and is ignored from a blocked node. Nobody is told who writes to the room as a whole.
- All can see who wrote to someone, when, and how long the message is, but not to whom or what.
- The sender can't open its own sealed line again. Each node keeps the messages that it sent and received for 7 days, at most 2,000 with Trusted Peers and people to whom the user wrote, and apart from those 200 from others. Of each, the node with most messages makes room first. They are in `lobby-messages.json` beside its keys, which only the user can read.
- Names are not unique. Where the user writes to a node by name (`/msg`, MCP), Trusted Peers that are away count too, so that a stranger who took the name of one doesn't get the message. If several nodes fit, the user has to give the Lobby ID.
- A user can refuse messages from people who are no trusted peers. Who got a message from the user may still answer.
- A user can block a node by its Lobby ID, whether it says that somebody is there or not. Its lines, messages and link requests are then not shown, and Macs behind the user's node don't see them either. What it sent to the user alone during the block also stays hidden after it ends. It is not told, and the node still passes its lines on to others. A new identity has a new Lobby ID, so a block doesn't hold someone who starts over.

### 11.9 Files

Two Trusted Peers can send each other files in their messages. The offer is a message to one person (§11.8) with the field `file`, and its `text` is the file's name:

```json
{"kind": "say", "node": "Studio", "from": {"name": "Studio"}, "to": {"name": "Attic"}, "text": "Read Me",
 "file": {"name": "Read Me", "size": 5120, "resourceSize": 300, "type": 1413830740, "creator": 1953790068, "flags": 8192,
          "created": 820454400, "modified": 820454400, "digest": "..."}}
```

- `size` and `resourceSize` are the bytes of the data fork (at most 1 TiB) and the resource fork (at most 16 MiB). `type`, `creator` and `flags` are the Finder's. Of the flags only "has bundle", "is stationery", "has custom icon" and "is alias" count (`0xAC00`), so nobody can send an invisible file. The dates are optional, in seconds since 2001. `digest` is the SHA-256 of the data fork followed by the resource fork.
- An offer waits like any message, up to 7 days. Nothing of the file is sent before its user accepted it. An offer from a node that is no Trusted Peer is dropped, and so is one with sizes or a digest that make no sense.
- The file itself never goes through the Lobby. It goes over the direct link of the two nodes, as `file` messages (§5.1), encrypted like everything there. The bytes are numbered from the start of the data fork, and the resource fork follows without a gap.
- The recipient pulls. It keeps at most 8 pieces of 48 KiB asked for, and writes them in their order. A piece that it didn't ask for is ignored. So neither side has to hold much of the file in memory. At most 4 files come over a link at the same time, and the others that the user accepted wait for their turn. More requests could fill the sender's `ctrl` channel, which ends the connection (§4.2).
- The sender answers `get` only for its own offer to the node at the other end of the link, and only while its file has the size, date and digest that it had. It checks that before the first piece of each connection, so nobody gets another file that took its place.
- What has arrived is in a file with the ending `.part`, in the folder where it will stay. When the link breaks or a program ends, the recipient goes on from the end of that file at the next connection, once each side has sent its `lobbyID`. Both then also repeat how files ended (`arrived` or `ended`), which the other may have missed.
- At the end the recipient compares the digest. Only then the file gets its name, both forks, type, creator and dates. The name can't leave the folder, start with a dot or replace another file. macOS gets the mark of a download, so it checks a program before it is opened the first time. AfterTalk never opens a file by itself.

### 11.10 Pictures

A line can have a picture. Everybody gets the line, and only who looks at the picture gets that too:

```json
{"kind": "say", "node": "Attic", "person": {"name": "Attic"}, "text": "[Picture, 320 x 240]",
 "picture": {"hash": "...", "width": 320, "height": 240}}
```

- **Dots:** a picture has at most 320 by 240 dots. What travels is a byte for each, an entry in the 256 colors of the Mac's system (docs/CLASSIC_CHAT_PROTOCOL.md section 6, depth 8), 76,800 bytes at most. So no node opens a picture file that a stranger made. `hash` is the SHA-256 of these bytes. Nodes that show the text make it from the size.
- **Finding:** a node that wants a picture sends `find` to all its peers. Who has it, or knows a peer that can get it, answers `found`. Who doesn't passes `find` on to its other peers, once. A search ends after 30 seconds.
- **Getting:** the node sends `get` with an offset to the first peer that answered `found`, and gets a `piece` of up to 32 KiB. The next `get` goes out when that has arrived. A peer that is silent for 15 seconds, sends more than the size allows or bytes with another hash is given up for the next one. A node in between gets the whole picture and checks it before it passes it on.
- **Strangers:** a node shows a picture without a question only if the line is from a Trusted Peer. Others stay closed until the user chooses to see them. Of somebody who is blocked, nothing is shown or passed on.
- **Limits:** only the newest 10 pictures of an author can be had at all. A node looks for 30 at once at most, answers a peer 200 requests and then 4 a second, and passes on only pictures that a line names which it has. It keeps the last 100 pictures in memory, and none in a file.
- So a picture is there as long as its author, or somebody who has seen it or passed it on, still runs AfterTalk. Peers can tell that somebody near them looks at a picture, but not who.

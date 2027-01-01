---
title: Headless Daemon & Remote Control
description: Run AfterTalk headlessly on a Raspberry Pi, Linux server, or headless Mac and control it securely from the Browser Admin GUI, the command line, or AI assistants.
---

Run AfterTalk as a single always-on headless daemon (`aft daemon`) on a Raspberry Pi, Linux server, Docker container, or headless Mac mini — then manage every Classic Mac service, browse shared volumes, stream Packet Monitor captures, upload disk images, and tunnel MCP AI assistants securely from your desktop or browser with **zero port forwarding, VPNs, or SSH tunnels**.

## How it works

AfterTalk’s remote control plane rides directly over the same encrypted, NAT-traversing WebRTC stack used by [Internet Peering](/AfterTalk/docs/peers/), adding an ordered, reliable **`"admin"`** DataChannel alongside the existing `"ddp"` and `"ctrl"` channels:

- **Single-key pairing (`aftadmin1…`):** Generate a one-time Bech32 invite key on the headless daemon. The daemon stores only `SHA256(oneTimeSecret)` on disk, verifies a signed HMAC-SHA256 proof, burns the key immediately on first use, and records your client’s persistent `aft1…` ID in `authorized_admins`. The one-time secret itself is never sent.
- **Both sides prove who they are:** The daemon signs the start of every connection with its own keys before the client says who it is. Everything after that is encrypted by AfterTalk itself, inside of WebRTC or TLS, so nobody on a relay or the network can read along or take a client's place.
- **Post-quantum security:** Key exchange and signatures combine X25519 with ML-KEM-768 and Ed25519 with ML-DSA-65. Traffic that is recorded today stays unreadable to a future quantum computer. There is no fallback to older handshakes, so client and daemon must both be up to date, and hosts paired before this change have to be paired again.
- **Two binary wire planes (zero base64 overhead):**
  - **Plane 1 (`0x01`):** Deterministic RFC 8949 **CBOR** typed RPCs (`DaemonRequest` / `DaemonResponse` / `DaemonEvent`) for status, service start/stop/reload, remote folder browsing, and configuration edits.
  - **Plane 2 (`0x02`):** Credit-windowed multiplexed binary tunnels (`[0x02][u32 channelID][u8 opcode][payload]`) carrying MCP JSON-RPC, streaming file uploads/downloads with incremental SHA-256 verification, AFP, AppleTalk DDP, Timbuktu Pro, Program Linking (`eppc://`), Apple Network Assistant UDP, and batched live Packet Monitor frames.
- **Role-based access control:** Issue **`admin`** keys for full supervision and protocol access, or **`read_only`** keys for monitoring, Packet Monitor inspection, and read-only access to the folders in `allowed_browse_roots`. A `read_only` key cannot connect to other computers through the daemon: it opens no AFP, AppleTalk DDP, Timbuktu, Program Linking or Network Assistant tunnels, and its MCP tools are limited to the daemon itself. It can list and download files only from folders listed in `allowed_browse_roots`. Without such a list, an `admin` key gets the home folder of the daemon's user. Revoking a key also ends its open sessions, within about five seconds.
- **Direct LAN HTTPS/WSS connections:** On local networks without P2P signaling, pass `--listen 0.0.0.0:8749` to expose the exact same CBOR + binary tunnel protocol over TLS WebSocket (`/ws`) with an auto-generated persistent self-signed X.509 P-384 certificate and SHA-256 fingerprint pinning.

---

## Set up a headless daemon

### 1. Initialize configuration and encrypted vault

```bash
# Create daemon.json and a 0600 ChaCha20-Poly1305 encrypted credential vault
aft daemon init --host-name "Studio Pi" --interface eth0

# Store service passwords securely in the vault (never plaintext in daemon.json)
printf 'my-afp-password\n' | aft daemon config set-secret afp.admin --value-stdin

# Add a supervised service
aft daemon config add-service afp_server --config-json '{
  "server_name": "Studio Pi",
  "enable_tcp": true,
  "tcp_port": 548,
  "allow_guest": true,
  "auth_user": "admin",
  "auth_pass_secret": "afp.admin",
  "volumes": [{"local_path": "/srv/shares/Vintage", "name": "Vintage"}]
}'
```

### 2. Run under systemd, launchd, Docker, or Raspberry Pi appliance

```bash
# Run directly in the foreground (SIGHUP hot-reloads daemon.json; SIGTERM shuts down cleanly)
aft daemon run

# Or run the turnkey Raspberry Pi OS installer (sets up systemd + prints your first pairing key)
sudo ./deploy/raspberry-pi/install-pi-daemon.sh --host-name "Studio Pi" --interface eth0
```

**Safe defaults:** Guests can only read. Set `"guest_write": true` on the server, or on one volume, to let them change files. A user without a password, or whose `auth_pass_secret` or `auth_pass_env` has no value, is a configuration error, and the service does not start. So is a port or other number outside its range. Mac users can change their password in the Chooser when it is in the vault (`auth_pass_secret`) and nothing else used the same entry when the service started, and the new one is saved there. A password in `daemon.json` itself or in an environment variable can't be changed from a Mac; set `"allow_change_password": false` to turn it off for all. For a bridged AFP server that accepts only unencrypted passwords, set `"allow_cleartext_password": true` on that volume.

**Share with peers:** Add a `p2p` service, and friends you trust can use this computer's folders and printers over the internet, without a local network link. Folders are for the local network only until you give a volume a `p2p_audience`: `trusted_ro` (trusted peers read), `trusted_rw` (trusted peers read and write), or `public_ro` (anyone who may connect reads). Printers of the `print_server` service are open to the peers whose **Printing** permission is on: `aft p2p permissions <peer> --printing`. If this computer has no access to a local AppleTalk network, set `"transport": { "type": "p2p" }` on the `print_server` service, and it offers the printers over AppleTalk to peers only. LPR, which is off by default, stays a separate choice.

```bash
aft daemon config add-service p2p --config-json '{"display_name": "Studio Pi"}'
aft daemon config add-service afp_server --config-json '{
  "server_name": "Studio Pi",
  "enable_tcp": true,
  "volumes": [{"local_path": "/srv/shares/Vintage", "name": "Vintage", "p2p_audience": "trusted_rw"}]
}'
```

**When a service cannot start:** If it waits for something, such as a network adapter that is not plugged in yet, the daemon tries again after 5 seconds and then less often, up to every 5 minutes. Set `"auto_restart": false` on the service to turn this off. Wrong settings are not tried again. A dial-in service with a `router_service_id` uses that router's networks whenever the router runs, also after you restart it.

Reference templates for Linux (`systemd`), macOS (`launchd`), Docker (`Dockerfile` & `docker-compose.yml`), and Debian `.deb` appliance builds live in [`deploy/`](https://github.com/codebutler/AfterTalk/tree/main/deploy). The Docker setup keeps the identity, settings and passwords on the volume `aftertalk_state`, so a new container is the same computer to its peers.

### 3. Generate a single-use pairing key

```bash
aft daemon invite --role admin --label "MacBook Pro"
```

Manage paired keys anytime from the daemon:

```bash
aft daemon keys list
aft daemon keys revoke <peer-id-or-fingerprint>
```

---

## Allow and use remote control

1. On a desktop host you want to manage remotely, open **Settings → Remote Management**, toggle remote management on, review **Allow Remote Management over P2P**, **Allow MCP Tunneling**, and **Allow Direct LAN Connections**, switch between the **Authorized Keys** and **Allowed Folders** tabs, and click **Add…** to pair a client or allow a folder.
2. Control the host from its Browser Admin page, `aft daemon remote`, or a tunnelled MCP assistant.

:::caution[Not available yet in the desktop app]
The AfterTalk desktop app cannot control a remote host yet. **Switch Host…** and the Setup Assistant's **Connect to a remote host** step check the key or address you enter and then say so, instead of appearing connected while their controls still act on the local computer. The pictures below show the same screens as they look in the Browser Admin page.
:::

![AfterTalk Setup Assistant remote host pairing step with 3-line wrapping admin key box](/AfterTalk/gui/light/wizard-remote-host.png)
![AfterTalk Setup Assistant remote host pairing step with 3-line wrapping admin key box](/AfterTalk/gui/dark/wizard-remote-host.png)

*First-run Setup Assistant — Connect to Remote Host*

![Remote Management settings in AfterTalk showing Authorized Admin Keys, Add and Revoke actions, Allow MCP Tunneling, and Allowed Root Folders](/AfterTalk/gui/light/remote-management-settings.png)
![Remote Management settings in AfterTalk showing Authorized Admin Keys, Add and Revoke actions, Allow MCP Tunneling, and Allowed Root Folders](/AfterTalk/gui/dark/remote-management-settings.png)

*Settings → Remote Management on a managed host*

![Add Admin Key modal in AfterTalk showing Label, Role, and a 3-line wrapping admin key with Copy Key and Done](/AfterTalk/gui/light/add-admin-key-modal.png)
![Add Admin Key modal in AfterTalk showing Label, Role, and a 3-line wrapping admin key with Copy Key and Done](/AfterTalk/gui/dark/add-admin-key-modal.png)

*Add Admin Key modal*

![AfterTalk connected to a remote headless daemon showing its services with Start, Stop, and Restart](/AfterTalk/gui/light/remote-client-main.png)
![AfterTalk connected to a remote headless daemon showing its services with Start, Stop, and Restart](/AfterTalk/gui/dark/remote-client-main.png)

*Connected to a remote host in AfterTalk*

![Host Switcher dialog in AfterTalk listing This Mac (Local) and paired remote daemons with Add, Remove, Close, and Connect actions](/AfterTalk/gui/light/host-switcher.png)
![Host Switcher dialog in AfterTalk listing This Mac (Local) and paired remote daemons with Add, Remove, Close, and Connect actions](/AfterTalk/gui/dark/host-switcher.png)

*AfterTalk → Switch Host… dialog*

![Connect to Remote Host modal with Direct LAN Connection (Advanced) expanded showing Admin Key and WebSocket URL inputs](/AfterTalk/gui/light/host-switcher-advanced.png)
![Connect to Remote Host modal with Direct LAN Connection (Advanced) expanded showing Admin Key and WebSocket URL inputs](/AfterTalk/gui/dark/host-switcher-advanced.png)

*Connect to Remote Host modal (opened from Add…) with Direct LAN Connection (Advanced) expanded*

![Trust Certificate dialog in AfterTalk displaying the daemon's self-signed TLS SHA-256 fingerprint for Trust-On-First-Use verification](/AfterTalk/gui/light/trust-certificate-tofu.png)
![Trust Certificate dialog in AfterTalk displaying the daemon's self-signed TLS SHA-256 fingerprint for Trust-On-First-Use verification](/AfterTalk/gui/dark/trust-certificate-tofu.png)

*Trust-On-First-Use (TOFU) certificate confirmation dialog for direct LAN connections*

![Choose Folder on Studio Pi remote path browser dialog in AfterTalk](/AfterTalk/gui/light/remote-folder-browser.png)
![Choose Folder on Studio Pi remote path browser dialog in AfterTalk](/AfterTalk/gui/dark/remote-folder-browser.png)

*Remote host folder browser dialog*

---

## Browser Admin GUI (`/admin/`)

Manage your headless daemon from any modern browser — including Chromebooks, tablets, or locked-down workstations — using the **real WebAssembly Classic Mac OS 9 Platinum app** at `/AfterTalk/admin/` (sharing the exact same compiled WebAssembly module as `/AfterTalk/demo/`, booted directly onto a full-viewport WebGL2 canvas in standalone remote-admin mode with zero custom HTML forms, zero fake browser menu bar, and zero local virtual Macs).

- Launches straight into the pure-P2P 3-line wrapping **Connect to Remote Host** Platinum window (**Admin Key** + **Connect**, accepting `aftadmin1…`, `aftertalk://admin/…`, and `#key=…` hash-only deep links — P2P WebRTC automatically picks direct LAN ICE candidates when on the same network).
- Once paired, transitions seamlessly on the exact same WebGL2 canvas into `AfterTalk — <Host>`: a list of the services in the host's `daemon.json`, with their state and last error. **Start**, **Stop** and **Restart** act on the daemon itself and last until it restarts. A read-only key can only look.
- Service settings are changed on the host, in `daemon.json` or with `aft daemon config`.
- When the connection is lost the page says so and offers **Reconnect**.
- Generates a persistent browser identity stored locally in **IndexedDB** (reconnecting automatically on reload with no repeated pairing).

![AfterTalk Browser Admin GUI pairing screen in Classic Platinum](/AfterTalk/gui/light/browser-admin-pair.png)
![AfterTalk Browser Admin GUI pairing screen in Classic Platinum](/AfterTalk/gui/dark/browser-admin-pair.png)

*Browser Admin GUI (`/admin/`) pairing screen*

![AfterTalk Browser Admin GUI connected to a remote headless daemon showing live supervised services](/AfterTalk/gui/light/browser-admin-connected.png)
![AfterTalk Browser Admin GUI connected to a remote headless daemon showing live supervised services](/AfterTalk/gui/dark/browser-admin-connected.png)

*Browser Admin GUI connected to a remote daemon*

---

## Tunnel MCP AI assistants (`aft mcp --remote`)

Point Claude Desktop, Claude Code, Codex, Cursor, or VS Code at your remote headless daemon without SSH tunnels or exposed HTTP ports:

```bash
# First-time pair and start stdio MCP bridge
aft mcp --pair aftadmin1... --remote-endpoint 192.168.1.50:8749

# Reconnect using the paired identity
aft mcp --remote aft1... --remote-endpoint 192.168.1.50:8749
```

`--remote` takes the daemon's Peer ID, which proves its identity, and `--remote-endpoint` its address. Put an IPv6 address in brackets, as in `[fe80::1]:8749`.

Standard MCP JSON-RPC 2.0 frames stream directly through an encrypted remote tunnel; the daemon enforces `allow_mcp_tunneling` and automatically locks `read_only` keys to read-only MCP tools that do not connect to other computers.

---

## Local Finder & FUSE mount forwarding

Mount a vintage Mac or NAS volume served behind a remote daemon directly in **macOS Finder (FSKit)** or **Linux FUSE 3** using a local loopback DSI proxy over the encrypted tunnel:

```bash
aft daemon remote mount-proxy \
  --peer aft1... \
  --endpoint wss://192.168.1.50:8749/ws \
  --tls-fingerprint AA:BB:CC:... \
  --identity-path ~/.config/aftertalk/client-id.json \
  --afp-host 127.0.0.1 --afp-port 548 --volume "Vintage"
```

AfterTalk prints `afp://127.0.0.1:<port>/Vintage` so Finder or `aft afp mount` can attach transparently through the remote daemon.

---

## Direct LAN Connections (HTTPS / WSS)

When running on a local network without internet access, start the daemon with `--listen`:

```bash
# Auto-generates persistent self-signed X.509 P-384 cert + prints SHA-256 fingerprint
aft daemon run --listen 0.0.0.0:8749 --tls-mode auto

# Verify from a client with strict SHA-256 certificate pinning
aft daemon remote ws-status wss://192.168.1.50:8749/ws \
  --pair aftadmin1... \
  --tls-fingerprint AA:BB:CC:... \
  --identity-path ~/.config/aftertalk/client-id.json
```

In the desktop app, open **Switch Host… → Add…**, expand **Direct LAN Connection (Advanced)**, and enter the daemon's `wss://` address and an Admin Key. Compare the certificate fingerprint with the one that the daemon printed before you trust it. AfterTalk then saves the host, and **Connect** checks later that it still accepts this computer. The desktop app's controls keep applying to this computer: to manage the daemon, use its admin page in a browser or `aft daemon remote`.

Supported `--tls-mode` values:
- `auto` *(default)* — generates and persists a self-signed X.509 v3 ECDSA P-384 certificate (`lan-tls-cert.pem` / `0600` `lan-tls-key.pem`) next to `daemon.json` and reports its SHA-256 fingerprint in `daemon-status.json` and `/healthz`.
- `custom` — uses your own PEM files via `--tls-cert` and `--tls-key`.
- `proxy` — serves plain HTTP/WS behind an existing TLS-terminating reverse proxy (such as Caddy or Nginx). AfterTalk’s own encryption protects the admin connection in any case, but not the web page of the Browser Admin GUI, so keep the proxy in front.

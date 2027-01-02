---
title: Headless Daemon & Remote Control
description: Run AfterTalk on a Raspberry Pi, a server or a spare Mac without a screen, and manage it from your browser, Terminal or an AI assistant.
---

If you want file sharing, printing or any other AfterTalk service to be available all the time, run it on a computer that’s always on, such as a Raspberry Pi, a Linux server or an old Mac mini. That computer needs no screen: AfterTalk runs there as a background program, `aft daemon`, and you manage it from another computer.

You don’t need to forward ports or set up a VPN to reach it. Connections are encrypted and work like [Peer Sharing](/AfterTalk/docs/peers/).

## Set up the daemon

### On a Raspberry Pi

With a copy of the [AfterTalk repository](https://github.com/codebutler/AfterTalk) on your Pi, the install script sets everything up, starts AfterTalk with the system and prints your first admin key:

```bash
sudo ./deploy/raspberry-pi/install-pi-daemon.sh --host-name "Studio Pi" --interface eth0
```

AfterTalk runs under its own user there, called `aftertalk`. To change something later, run the commands on this page as that user, and then let the daemon read its settings again:

```bash
sudo -u aftertalk aft daemon config show
sudo systemctl reload aftertalk-daemon
```

The same goes for the Debian package. It doesn’t print a key when you install it, so create the first one yourself, and restart the daemon once so that it accepts connections:

```bash
sudo -u aftertalk aft daemon invite --role admin --label "MacBook Pro"
sudo systemctl restart aftertalk-daemon
```

### With Docker

On a Linux computer with Docker, including a Raspberry Pi with a 64-bit system, download the [Compose file](https://github.com/codebutler/AfterTalk/blob/main/deploy/docker/docker-compose.yml) into a new folder and start it there:

```bash
mkdir -p aftertalk/shares && cd aftertalk
curl -fsSLO https://raw.githubusercontent.com/codebutler/AfterTalk/main/deploy/docker/docker-compose.yml
docker compose up -d
```

Put the files you want to share into the new folder `shares`. AfterTalk sees that folder as `/srv/shares`.

To set up services or create a key, put `docker exec aftertalk-daemon` in front of the `aft` commands on this page. If a command reads a password, use `docker exec -i`. Then restart the container so that the changes take effect:

```bash
docker exec aftertalk-daemon aft daemon invite --role admin --label "MacBook Pro"
docker compose restart
```

To update AfterTalk, run `docker compose pull && docker compose up -d`. Your settings, passwords and the daemon’s own identity are kept on the volume `aftertalk_config`, and trusted peers on `aftertalk_state`, so they survive when the container is replaced. If you back up or move the daemon, take both with you, or paired computers won’t recognize it.

Docker Desktop on a Mac or PC won’t work for this, because its containers can’t reach old Macs on your network.

### On another computer

Create the configuration, add a service and start the daemon. A new configuration already has a [chat room](/AfterTalk/docs/chat/). This example also shares a folder:

```bash
# Create daemon.json and a file for encrypted passwords
aft daemon init --host-name "Studio Pi" --interface eth0

# Save the password for the file server
printf 'my-afp-password\n' | aft daemon config set-secret afp.admin --value-stdin

# Share a folder
aft daemon config add-service afp_server --config-json '{
  "server_name": "Studio Pi",
  "enable_tcp": true,
  "tcp_port": 548,
  "allow_guest": true,
  "auth_user": "admin",
  "auth_pass_secret": "afp.admin",
  "volumes": [{"local_path": "/srv/shares/Vintage", "name": "Vintage"}]
}'

# Start
aft daemon run
```

To start it with the system, use the templates for `systemd`, `launchd` and Debian in [`deploy/`](https://github.com/codebutler/AfterTalk/tree/main/deploy).

### Pair your computer

Create a key on the computer that runs the daemon:

```bash
aft daemon invite --role admin --label "MacBook Pro"
```

Each key connects one computer or browser and stops working once it’s been used. Paste it into the [admin page](#manage-it-from-your-browser) or pass it to one of the commands below.

There are two kinds of key. An `admin` key gives full control. A `read_only` key only lets someone look: they see the state of the services and can download files from the folders in `allowed_browse_roots`, but can’t connect to other computers through the daemon or watch its network traffic.

To see who has access, or take it away:

```bash
aft daemon keys list
aft daemon keys revoke <peer-id-or-fingerprint>
```

Revoking a key also disconnects anyone using it, within about five seconds.

## Configure services

Services are set up in `daemon.json`, which you can edit directly or with `aft daemon config`. A service there needs at least an `id` and a `kind`. It is on unless you add `"enabled": false`.

### Who can change files

Guests can only read. To let them change files, set `"guest_write": true` on the file server or on a single volume.

Every user needs a password. If one is missing, or a port is out of range, the service doesn’t start and the daemon reports the error. If you share another AFP server that accepts only unencrypted passwords, you have to allow that with `"allow_cleartext_password": true` on the volume.

Mac users can change their password in the Chooser if it’s stored in the vault (`auth_pass_secret`) and nothing else used the same entry when the service started. The daemon saves the new one there. Passwords in `daemon.json` itself or in an environment variable can’t be changed from a Mac. To turn this off for everyone, set `"allow_change_password": false`.

### Share with friends

Add a `p2p` service to let [friends you trust](/AfterTalk/docs/peers/) use this computer’s folders and printers over the internet. They see the name you gave it with `--host-name`:

```bash
aft daemon config add-service p2p
aft daemon config add-service afp_server --config-json '{
  "server_name": "Studio Pi",
  "enable_tcp": true,
  "volumes": [{"local_path": "/srv/shares/Vintage", "name": "Vintage", "p2p_audience": "trusted_rw"}]
}'
```

Folders stay on your local network unless you set `p2p_audience` for the volume:

| Value | Who can open it |
| --- | --- |
| `trusted_ro` | Trusted friends, without changing anything |
| `trusted_rw` | Trusted friends, who can also change files |
| `public_ro` | Anyone who can connect, without changing anything |

For printers, allow each friend with `aft p2p permissions <peer> --printing`. On a Raspberry Pi, put `sudo -u aftertalk` before it here too. If the computer has no AppleTalk network of its own, set `"transport": { "type": "p2p" }` on the `print_server` service to offer its printers only to friends.

### If a service doesn’t start

When a service is waiting for something, such as a network adapter that isn’t plugged in, the daemon tries again after 5 seconds and then less and less often, up to every 5 minutes. Set `"auto_restart": false` to turn this off. It doesn’t retry a service whose settings are wrong; fix them first.

If a dial-in service has a `router_service_id`, it uses that router’s networks whenever the router is running.

## Manage it from your browser

Open the [admin page](/AfterTalk/admin/), paste your key into **Admin Key** and click **Connect**. This works in any modern browser, including on a tablet or Chromebook.

![The admin page in a browser, asking for an admin key](/AfterTalk/gui/light/browser-admin-pair.png)
![The admin page in a browser, asking for an admin key](/AfterTalk/gui/dark/browser-admin-pair.png)

*Pairing your browser*

You then see the daemon’s services and any errors. **Start**, **Stop** and **Restart** take effect right away and last until the daemon restarts. To change a service’s settings, edit them on the daemon’s computer.

![The admin page in a browser, listing the services of a daemon with buttons to start, stop and restart them](/AfterTalk/gui/light/browser-admin-connected.png)
![The admin page in a browser, listing the services of a daemon with buttons to start, stop and restart them](/AfterTalk/gui/dark/browser-admin-connected.png)

*Managing a daemon in the browser*

The browser remembers the connection, so you only need the key once. If the connection is lost, click **Reconnect**.

## Allow remote control of the desktop app

A computer that runs the AfterTalk app can be managed in the same way:

1. Open **Settings → Remote Management** and turn it on.
2. Under **Authorized Keys**, click **Add…** to create a key for the computer or browser you’ll use.
3. Under **Allowed Folders**, add the folders that can be opened remotely.

![Remote Management settings in AfterTalk with the authorized keys and the allowed folders](/AfterTalk/gui/light/remote-management-settings.png)
![Remote Management settings in AfterTalk with the authorized keys and the allowed folders](/AfterTalk/gui/dark/remote-management-settings.png)

*Remote Management settings*

![The Add Admin Key dialog with a label, a role, and a new key to copy](/AfterTalk/gui/light/add-admin-key-modal.png)
![The Add Admin Key dialog with a label, a role, and a new key to copy](/AfterTalk/gui/dark/add-admin-key-modal.png)

*Creating a key*

:::caution[Not available yet in the desktop app]
The AfterTalk app can be managed remotely, but it can’t manage another computer yet. **Switch Host…** and **Connect to a remote host** in Setup Assistant check the key or address you enter and then tell you so. Use the admin page or `aft daemon remote` instead. The pictures below show what these screens look like.
:::

![Setup Assistant with the step for connecting to a remote host](/AfterTalk/gui/light/wizard-remote-host.png)
![Setup Assistant with the step for connecting to a remote host](/AfterTalk/gui/dark/wizard-remote-host.png)

*Connecting to a remote host in Setup Assistant*

![The services of a remote daemon with buttons to start, stop and restart them](/AfterTalk/gui/light/remote-client-main.png)
![The services of a remote daemon with buttons to start, stop and restart them](/AfterTalk/gui/dark/remote-client-main.png)

*A remote host’s services*

![The Switch Host dialog with this Mac and the saved remote hosts](/AfterTalk/gui/light/host-switcher.png)
![The Switch Host dialog with this Mac and the saved remote hosts](/AfterTalk/gui/dark/host-switcher.png)

*Switch Host*

![A dialog for choosing a folder on the remote computer Studio Pi](/AfterTalk/gui/light/remote-folder-browser.png)
![A dialog for choosing a folder on the remote computer Studio Pi](/AfterTalk/gui/dark/remote-folder-browser.png)

*Choosing a folder on a remote host*

## Use an AI assistant

Claude, Codex, Cursor, VS Code and other apps that support MCP can work with a remote daemon. Set the app to run one of these commands:

```bash
# The first time, with a new key
AFTERTALK_ADMIN_KEY=aftadmin1... aft mcp --pair -

# After that, with the daemon’s peer code
aft mcp --remote aft1...
```

If the daemon [listens on your local network](#connect-over-your-local-network), add its address to connect directly, as in `--remote-endpoint wss://192.168.1.50:8749/ws`, and the fingerprint of its certificate with `--tls-fingerprint`. Put an IPv6 address in brackets: `wss://[fe80::1]:8749/ws`.

The daemon has to allow this with `allow_mcp_tunneling`. With a `read_only` key, the assistant gets only tools that read and that don’t connect to other computers. See [MCP](/AfterTalk/docs/mcp/) for what an assistant can do.

## Open a remote disk in Finder or Linux

You can mount a vintage Mac’s disk that only the daemon can reach:

```bash
aft daemon remote mount-proxy \
  --peer aft1... \
  --endpoint wss://192.168.1.50:8749/ws \
  --tls-fingerprint AA:BB:CC:... \
  --identity-path ~/.config/aftertalk/client-id.json \
  --afp-host 127.0.0.1 --afp-port 548 --volume "Vintage"
```

The command prints an address such as `afp://127.0.0.1:<port>/Vintage`. Open it in Finder or with `aft afp mount`.

## Connect over your local network

To connect without internet access, start the daemon with `--listen`. It prints the fingerprint of its certificate, which you use to make sure you’re connecting to the right computer:

```bash
aft daemon run --listen 0.0.0.0:8749 --tls-mode auto
```

Then, on your computer:

```bash
aft daemon remote ws-status wss://192.168.1.50:8749/ws \
  --pair - \
  --tls-fingerprint AA:BB:CC:... \
  --identity-path ~/.config/aftertalk/client-id.json
```

The command asks for the key. You can also write the key in place of the `-`, but then other people with an account on your computer can see it while the command runs.

`--tls-mode` sets where the certificate comes from:

- `auto` creates one and keeps it next to `daemon.json`. This is the default.
- `custom` uses your own files, given with `--tls-cert` and `--tls-key`.
- `proxy` uses none, for a daemon behind a web server such as Caddy or Nginx that handles HTTPS. Keep that server in front: without it, the admin page itself is sent unencrypted.

In the AfterTalk app, this kind of connection is under **Switch Host… → Add… → Direct LAN Connection (Advanced)**. Compare the fingerprint with the one the daemon printed before you trust it.

![The Connect to Remote Host dialog with the fields for a direct connection on the local network](/AfterTalk/gui/light/host-switcher-advanced.png)
![The Connect to Remote Host dialog with the fields for a direct connection on the local network](/AfterTalk/gui/dark/host-switcher-advanced.png)

*Entering an address on the local network*

![The Trust Certificate dialog with the fingerprint of the daemon’s certificate](/AfterTalk/gui/light/trust-certificate-tofu.png)
![The Trust Certificate dialog with the fingerprint of the daemon’s certificate](/AfterTalk/gui/dark/trust-certificate-tofu.png)

*Checking the certificate*

## Security

The daemon and your computer both prove who they are before anything else happens, and everything they exchange is encrypted from end to end, also against future quantum computers. Keys are stored in a form that can’t be used to pair again. Computers paired with an older version of AfterTalk that didn’t have this protection need to be paired again.

The [technical reference](https://github.com/codebutler/AfterTalk/blob/main/docs/REFERENCE.md#headless-daemon--remote-management-aft-daemon) describes the protocol and every option.

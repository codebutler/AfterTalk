# Deploying the Headless AfterTalk Daemon (`aft daemon`)

This directory contains reference service templates for running AfterTalk headlessly on Linux (Raspberry Pi, servers), macOS (headless Mac mini), and Docker.

## Quick Start

```bash
# 1. Initialize daemon.json, which starts with a chat room, and its 0600 encrypted credential vault
aft daemon init --host-name "Studio Pi"

# 2. Store any service passwords securely in the encrypted vault (never plaintext in daemon.json)
printf 'my-afp-password\n' | aft daemon config set-secret afp.admin --value-stdin

# 3. Add a supervised service (for example, AFP File Sharing)
aft daemon config add-service afp_server --config-json '{
  "server_name": "Studio Pi",
  "enable_tcp": true,
  "tcp_port": 548,
  "allow_guest": true,
  "auth_user": "admin",
  "auth_pass_secret": "afp.admin",
  "volumes": [{"local_path": "/srv/shares/Vintage", "name": "Vintage"}]
}'

# 4. Run in the foreground (or install one of the templates below)
aft daemon run
```

## Linux (`systemd`)

```bash
sudo useradd --system --home-dir /var/lib/aftertalk --shell /usr/sbin/nologin aftertalk
sudo install -m 0755 aft /usr/local/bin/aft
# systemd would create this folder for root, and the daemon could not write its settings there.
sudo install -d -o aftertalk -g aftertalk -m 0700 /etc/aftertalk
sudo install -m 0644 deploy/systemd/aftertalk-daemon.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now aftertalk-daemon
sudo systemctl status aftertalk-daemon
```

The daemon runs as the user `aftertalk` with the settings in `/etc/aftertalk`. Run `aft` as that user to change them. It finds these settings by itself, unless you have a `daemon.json` of your own:

```bash
sudo -u aftertalk aft daemon config show
# The first key turns on remote management, which needs a restart.
sudo -u aftertalk aft daemon invite --role admin --label "MacBook Pro"
sudo systemctl restart aftertalk-daemon
# Friends and their permissions are the daemon's own too.
sudo -u aftertalk aft p2p permissions <peer> --printing
```

Reload `daemon.json` without dropping unaffected services:

```bash
sudo systemctl reload aftertalk-daemon
```

## macOS (`launchd`)

Run these commands from the repository root. SwiftPM links `aft` against
`SentryWithoutUIKit.framework` on macOS. Install the matching framework next
to the executable so dyld can resolve it through `@loader_path`. For a debug
build, use `debug` for both SwiftPM commands.

```bash
swift build -c release --product aft
bin_dir="$(swift build -c release --show-bin-path)"
# launchd starts the daemon as root, so the program goes where only root can replace it.
sudo install -d -o root -g wheel -m 0755 /Library/PrivilegedHelperTools/AfterTalk
sudo install -d -o root -g wheel -m 0700 "/Library/Application Support/AfterTalk"
sudo cp -R "$bin_dir/SentryWithoutUIKit.framework" /Library/PrivilegedHelperTools/AfterTalk/
sudo install -o root -g wheel -m 0755 "$bin_dir/aft" /Library/PrivilegedHelperTools/AfterTalk/aft
sudo install -o root -g wheel -m 0644 deploy/launchd/com.codebutler.aftertalk.daemon.plist /Library/LaunchDaemons/
sudo launchctl bootstrap system /Library/LaunchDaemons/com.codebutler.aftertalk.daemon.plist
sudo launchctl print system/com.codebutler.aftertalk.daemon
```

## Docker

Each release publishes the image `ghcr.io/codebutler/aftertalk` for Intel/AMD and 64-bit ARM, which includes a Raspberry Pi with a 64-bit system. The tag `latest` is the newest stable release, and every release has a tag with its version, such as `1.0.0`. Docker has to run on Linux, because the container uses the computer's own network to reach old Macs.

[`docker-compose.yml`](docker/docker-compose.yml) works on its own, without the rest of this repository. In the folder where you saved it:

```bash
mkdir -p shares   # or Docker creates it for root
docker compose up -d
docker exec aftertalk-daemon aft daemon status
```

Files to share go into the folder `shares`, which the container sees as `/srv/shares`. To update:

```bash
docker compose pull && docker compose up -d
```

This follows the tag in `docker-compose.yml`. If you replaced `latest` there with a version, change the version first.

To build the image yourself, run this from the repository root. It compiles AfterTalk, which takes a while, and `docker compose up -d` then uses your image:

```bash
docker build -f deploy/docker/Dockerfile -t ghcr.io/codebutler/aftertalk .
```

The configuration is in the volume `aftertalk_config`. Trusted peers, the identity for peers and the file IDs of shared folders are in `aftertalk_state`. Both stay when the container is replaced. With `docker run`, mount a volume at `/etc/aftertalk` and at `/var/lib/aftertalk`.

## Turnkey Raspberry Pi Appliance

Run the turnkey installer on Raspberry Pi OS (Debian 12/13 arm64/armhf):

```bash
sudo ./deploy/raspberry-pi/install-pi-daemon.sh --host-name "Studio Pi" --interface eth0
```

Pass `--lan-port 8749` for direct LAN HTTPS/WSS connections (`wss://<pi-ip>:8749/ws` with an auto-generated persistent self-signed X.509 P-256 certificate and SHA-256 fingerprint pinning).

To package a self-contained Debian `.deb` appliance, build `aft` with the Swift libraries inside. Without `--static-swift-stdlib` it only starts on a computer that has Swift, so the script refuses it.

```bash
swift build -c release --product aft --static-swift-stdlib
./deploy/raspberry-pi/build-deb.sh .build/release/aft 1.0.0 arm64 dist/
```

The package starts the daemon when it is installed, restarts it after an upgrade and stops it when it is removed. AfterTalk's releases do not include it, so to update it you build and install it again. `aft update` shows the commands.

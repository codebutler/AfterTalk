---
title: Retro TLS Bridge
description: Connect plaintext classic Mac email, IRC, and Usenet clients to modern TLS 1.3 and STARTTLS servers.
---

Classic Mac mail, chat, and news applications — such as **[Eudora](https://macintoshgarden.org/apps/eudora-4)**, **[Outlook Express](https://macintoshgarden.org/apps/outlook-express)**, **[Ircle](https://macintoshgarden.org/apps/ircle)**, and **[MT-NewsWatcher](https://macintoshgarden.org/apps/mt-newswatcher-3x)** — connect over plaintext TCP or obsolete SSL versions that modern servers reject. **Retro TLS Bridge** listens on local plaintext ports on the computer running AfterTalk and upgrades each connection upstream to modern TLS 1.2/1.3 or STARTTLS.

Retro TLS Bridge runs independently of [Retro Proxy](/AfterTalk/docs/retro-proxy/) (which handles web browsing) and [MacIP](/AfterTalk/docs/macip/) (which provides IP over AppleTalk).

## Enable the bridge in AfterTalk

1. Open **Settings → Proxy** in AfterTalk. If the service is already running, click **Stop** before editing rules.
2. Under **Retro TLS Bridge**, select **Enable Retro TLS Bridge**.
3. Pick a ready-made service from **Presets**, or enter a **Local** port, the upstream `host:port`, and the TLS mode, then click **Add**.
4. Make sure the **On** checkbox is checked for each rule you want active, then click **Start**.

![Retro TLS Bridge settings in AfterTalk forwarding five IRC, IMAP, POP3, SMTP STARTTLS, and Usenet ports](/AfterTalk/gui/light/tls-bridge.png)
![Retro TLS Bridge settings in AfterTalk forwarding five IRC, IMAP, POP3, SMTP STARTTLS, and Usenet ports](/AfterTalk/gui/dark/tls-bridge.png)

*Retro TLS Bridge rules in Settings → Proxy*

## Built-in presets

| Preset | Local port | Upstream server | Mode |
| --- | --- | --- | --- |
| `irc` | `:6667` | `irc.libera.chat:6697` | Implicit TLS |
| `imaps` | `:1143` | `imap.gmail.com:993` | Implicit TLS |
| `pop3s` | `:1110` | `pop.gmail.com:995` | Implicit TLS |
| `smtps` | `:1465` | `smtp.gmail.com:465` | Implicit TLS |
| `smtp-starttls` | `:1587` | `smtp.gmail.com:587` | SMTP STARTTLS |
| `nntps` | `:1119` | `news.eternal-september.org:563` | Implicit TLS |

Custom rules support four modes:

- **TLS (`none`):** Implicit TLS from the first byte (IMAPS, POP3S, SMTPS, IRC over TLS, NNTPS).
- **SMTP+TLS (`smtp`):** Plaintext SMTP greeting followed by `STARTTLS` upgrade.
- **IMAP+TLS (`imap`):** Plaintext IMAP greeting followed by `STARTTLS` upgrade.
- **POP3+TLS (`pop3`):** Plaintext POP3 greeting followed by `STLS` upgrade.

## Configure the classic Mac application

In your classic Mac email, IRC, or news client, set the server address to the computer running AfterTalk and use the port from the **Local** column:

- On a home Ethernet network, enter your modern computer’s local IP address (for example `192.168.1.42`).
- Over [MacIP](/AfterTalk/docs/macip/), enter the gateway address (`192.168.199.1` by default).
- Over [Dial-In](/AfterTalk/docs/dial-in/) PPP, enter `192.168.200.1`.

Disable SSL/TLS inside the classic Mac application itself — AfterTalk handles encryption on the upstream side. Click **Activity…** in Proxy settings to inspect active sessions and transfer counts.

![Proxy Activity window in AfterTalk filtered to TLS Bridge showing active IRC, IMAPS, SMTP STARTTLS, and NNTPS sessions](/AfterTalk/gui/light/tls-bridge-activity.png)
![Proxy Activity window in AfterTalk filtered to TLS Bridge showing active IRC, IMAPS, SMTP STARTTLS, and NNTPS sessions](/AfterTalk/gui/dark/tls-bridge-activity.png)

*Proxy Activity filtered to Retro TLS Bridge sessions*

Because the leg between your vintage Mac and AfterTalk is plaintext, run Retro TLS Bridge only on a private network you trust.

## Run the bridge from Terminal

List the built-in presets, start presets by name, or pass custom `--forward localPort:remoteHost:remotePort[:none|smtp|imap|pop3]` rules:

```bash
aft proxy tls --list-presets
aft proxy tls --preset irc --preset imaps
aft proxy tls --forward 1143:imap.example.com:993:none \
  --forward 1587:smtp.example.com:587:smtp
```

To run both the web proxy and TLS bridge together from one command:

```bash
aft proxy serve --port 1984 --transform retro --preset irc
```

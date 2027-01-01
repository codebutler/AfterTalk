---
title: Retro Proxy & TLS Bridge
description: Browse modern HTTPS websites in Netscape, Internet Explorer, or Classilla and connect classic email, IRC, and Usenet apps to TLS 1.3 and STARTTLS servers.
---

AfterTalk bridges the gap between classic Mac internet software and the modern web: **Retro Proxy** fetches HTTPS pages and converts them for vintage browsers, while **Retro TLS Bridge** upgrades plaintext email, IRC, and Usenet clients to TLS 1.2/1.3 and STARTTLS.

Both services require a TCP/IP connection from the vintage Mac to the computer running AfterTalk — over Ethernet, [MacIP](/AfterTalk/docs/dial-in/#macip), or [Dial-In](/AfterTalk/docs/dial-in/). Because the leg between the vintage Mac and AfterTalk is plaintext, run them only on a private network you trust.

## Retro HTTP Proxy

### Start the proxy

1. Open **Settings → Proxy** in AfterTalk.
2. Select **Enable Retro HTTP Proxy**. Leave **Listen** set to `0.0.0.0` and **Port** set to `1984`.
3. Choose a **Mode**:
   - **Retro / Readability:** Simplifies HTML to HTML 4.01, converts modern images (WebP, AVIF, PNG, SVG) to browser-friendly JPEG/GIF, and upgrades `http://` to `https://` upstream. Use this for most modern sites.
   - **Pass-through TLS Downgrade:** Rewrites HTTPS links and redirects without altering page markup.
   - **Wayback Machine:** Serves historical snapshots from the Internet Archive pinned to **Date Pin** (for example `1999-12-31`).
4. Click **Start**. Click **Activity…** to watch requests in real time.

![Retro Proxy settings in AfterTalk with the proxy listening on port 1984](/AfterTalk/gui/light/proxy.png)
![Retro Proxy settings in AfterTalk with the proxy listening on port 1984](/AfterTalk/gui/dark/proxy.png)

*Retro Proxy settings in AfterTalk*

### Set up the vintage Mac browser

Point the Mac’s web proxy at the computer running AfterTalk on port `1984`:

- **LAN Ethernet:** Host’s local IP address (for example `192.168.1.42`).
- **MacIP:** Gateway address (`192.168.199.1` by default).
- **Dial-In PPP:** Gateway address (`192.168.200.1` by default).

Over MacIP and Dial-In, keep Retro Proxy and TLS Bridge on their standard ports. The gateway address refuses other ports on your computer.

In **Mac OS 8.5 through 9**, set it system-wide in the **Internet** control panel under **Advanced → Firewalls** (**Web Proxy** + port `1984`):

![The Mac OS 9.2.2 Internet control panel under Advanced Firewalls with Web Proxy enabled for 192.168.1.42 on port 1984](/AfterTalk/classic/internet-proxy.png)

*Setting the Web Proxy in the Mac OS 9.2.2 Internet control panel*

Or configure per browser:

- **[Internet Explorer](https://macintoshgarden.org/apps/internet-explorer-517) 4 or 5:** **Edit → Preferences → Network → Proxies → Web Proxy**.
- **[Netscape Communicator](https://macintoshgarden.org/apps/netscape-communicator-46)** / **[Classilla](https://macintoshgarden.org/apps/classilla):** **Edit → Preferences → Advanced → Proxies → Manual proxy configuration → View… → HTTP**.

![Internet Explorer 5 on Mac OS 9.2.2 showing the Hacker News front page](/AfterTalk/classic/internet-explorer.png)

*Internet Explorer 5 on Mac OS 9.2.2 loading Hacker News through Retro Proxy*

Pages that depend on modern client-side JavaScript may still render blank.

In **Retro (Simplify)** mode, pages in Cyrillic, Japanese, and other older character sets are converted so that the browser shows the right letters if it has the fonts, and pages built from frames keep their frames. What you type into a form reaches the site in the character set it expects.

### What the proxy refuses

- **Clients outside your network:** Only computers with a private address, or on a network your computer is directly connected to, can use the proxy.
- **Your own computer:** The proxy does not open pages served by the computer it runs on, or link-local addresses. Other servers on your LAN work.
- **Unusual tunnels:** Browsers that open their own secure connections (`CONNECT`) can reach ports 443, 563, and 8443.
- **Falling back to plain HTTP:** Once a site has worked over HTTPS, the proxy does not request it unencrypted. If the connection fails, you see an error page.

To check that the proxy is reachable, open its address, such as `http://192.168.1.42:1984/`, in the Mac’s browser. It answers with a short status page.

## Retro TLS Bridge

Classic Mac mail, chat, and news clients — such as **[Eudora](https://macintoshgarden.org/apps/eudora-4)**, **[Outlook Express](https://macintoshgarden.org/apps/outlook-express)**, **[Ircle](https://macintoshgarden.org/apps/ircle)**, and **[MT-NewsWatcher](https://macintoshgarden.org/apps/mt-newswatcher-3x)** — speak plaintext TCP or obsolete SSL versions that modern servers reject. **Retro TLS Bridge** listens on local plaintext ports and upgrades each connection upstream to TLS 1.2/1.3 or `STARTTLS`. It serves only computers on your own network. The browser version of AfterTalk does not have it, because a web page can't make these TLS connections; use the macOS or Linux app.

### Enable the bridge

1. Open **Settings → Proxy** (click **Stop** first if running).
2. Select **Enable Retro TLS Bridge**.
3. Click **Add…** to pick a ready-made service preset or enter a custom **Local** port, upstream `host:port`, and TLS mode (`TLS`, `SMTP+TLS`, `IMAP+TLS`, or `POP3+TLS`).
4. Ensure **On** is checked for each rule and click **Start**.

![Retro TLS Bridge settings in AfterTalk forwarding five IRC, IMAP, POP3, SMTP STARTTLS, and Usenet ports](/AfterTalk/gui/light/tls-bridge.png)
![Retro TLS Bridge settings in AfterTalk forwarding five IRC, IMAP, POP3, SMTP STARTTLS, and Usenet ports](/AfterTalk/gui/dark/tls-bridge.png)

*Retro TLS Bridge rules in Settings → Proxy*

| Preset | Local port | Upstream server | Mode |
| --- | --- | --- | --- |
| `irc` | `:6667` | `irc.libera.chat:6697` | Implicit TLS |
| `imaps` | `:1143` | `imap.gmail.com:993` | Implicit TLS |
| `pop3s` | `:1110` | `pop.gmail.com:995` | Implicit TLS |
| `smtps` | `:1465` | `smtp.gmail.com:465` | Implicit TLS |
| `smtp-starttls` | `:1587` | `smtp.gmail.com:587` | SMTP STARTTLS |
| `nntps` | `:1119` | `news.eternal-september.org:563` | Implicit TLS |

In your classic Mac client, set the server to the computer running AfterTalk (or `192.168.199.1` over MacIP / `192.168.200.1` over Dial-In), use the local port above, and disable SSL/TLS inside the classic app itself.

![Proxy Activity window in AfterTalk filtered to TLS Bridge showing active IRC, IMAPS, SMTP STARTTLS, and NNTPS sessions](/AfterTalk/gui/light/tls-bridge-activity.png)
![Proxy Activity window in AfterTalk filtered to TLS Bridge showing active IRC, IMAPS, SMTP STARTTLS, and NNTPS sessions](/AfterTalk/gui/dark/tls-bridge-activity.png)

*Proxy Activity filtered to Retro TLS Bridge sessions*

## Run from Terminal

```bash
# Retro HTTP Proxy standalone
aft proxy http --port 1984 --transform retro

# Retro TLS Bridge standalone
aft proxy tls --list-presets
aft proxy tls --preset irc --preset imaps \
  --forward 1587:smtp.example.com:587:smtp

# Both HTTP Proxy and TLS Bridge together
aft proxy serve --port 1984 --transform retro --preset irc
```

See [`aft proxy`](/AfterTalk/docs/cli/#aft-proxy--retro-http-proxy--tls-bridge) in the [CLI reference](/AfterTalk/docs/cli/) for all transform, Wayback, preset, and TLS forwarding options.

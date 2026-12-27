---
title: Retro Proxy
description: Browse current websites in Netscape, Internet Explorer or Classilla on a vintage Mac.
---

Retro Proxy loads web pages on the computer running AfterTalk and sends a simpler version to the browser on your vintage Mac. It makes the secure connection that current websites require, simplifies each page’s layout and converts images to formats the older browser can display.

The vintage Mac needs a TCP/IP connection to the computer running AfterTalk. That can be its own Ethernet connection, [MacIP](/AfterTalk/docs/macip/) over AppleTalk or a [Dial-In](/AfterTalk/docs/dial-in/) connection.

## Start the proxy

1. In AfterTalk, open **Settings → Proxy**.
2. Select **Enable Retro HTTP Proxy**. Leave **Listen** set to `0.0.0.0` and **Port** set to `1984`.
3. Set **Mode** to **Retro / Readability**. Leave **Upgrade HTTP to HTTPS upstream** and **Transcode WebP/AVIF/PNG** selected.
4. Click **Start**. The top of the tab shows the port and how many pages the proxy has loaded.

![Retro Proxy settings in AfterTalk with the proxy listening on port 1984](/AfterTalk/gui/light/proxy.png)
![Retro Proxy settings in AfterTalk with the proxy listening on port 1984](/AfterTalk/gui/dark/proxy.png)

*Retro Proxy settings in AfterTalk*

## Set up the browser

Enter the address of the computer running AfterTalk and port `1984` as the browser’s web proxy.

- On a home network, use that computer’s local IP address, such as `192.168.1.42`.
- For a Mac connected through MacIP, use the gateway address shown in **Settings → MacIP**. The default is `192.168.199.1`.
- For a Mac connected through Dial-In, use `192.168.200.1`.

In **Internet Explorer 4 or 5**, choose **Edit → Preferences**, then **Network → Proxies**. Select **Web Proxy** and enter the address and port.

In **Netscape Communicator**, choose **Edit → Preferences**, then **Advanced → Proxies**. Choose **Manual proxy configuration**, click **View…** and enter the address and port for **HTTP**.

Now enter a web address, such as `http://news.ycombinator.com/`. To see each page as AfterTalk loads it, click **Activity…** in Proxy settings.

![Internet Explorer 5 on Mac OS 9.2.2 showing the Hacker News front page](/AfterTalk/classic/internet-explorer.png)

*Internet Explorer 5 on Mac OS 9.2.2, loading Hacker News through Retro Proxy*

## Choose a mode

- **Retro / Readability** simplifies each page’s layout and converts its images. Use it for most websites.
- **Pass-through TLS Downgrade** passes pages along unchanged. Try it for simple pages that already display correctly.
- **Wayback Machine** shows pages saved by the Internet Archive. Enter a date in **Date Pin**, such as `19991231`.

Pages that need modern JavaScript can still appear blank.

## Connect mail, news and chat applications

Mail, news and IRC servers also require secure connections now. **Retro TLS Bridge** lets applications such as Eudora and Ircle reach them.

1. Select **Enable Retro TLS Bridge**.
2. Choose a server from **Presets**, or enter a local port and the server’s `host:port`. Click **Add**.
3. In the classic application, enter the address of the computer running AfterTalk as the server, with the port from the **Local** column.

The connection between the vintage Mac and AfterTalk isn’t encrypted. Use Retro Proxy and the bridge only on a network you trust.

## Run the proxy from Terminal

```bash
aft proxy http --port 1984 --transform retro
```

To start the mail and chat bridge, run `aft proxy tls --list-presets` to see the built-in servers, then start one with `aft proxy tls --preset imaps`.

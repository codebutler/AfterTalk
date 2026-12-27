---
title: "Retro Proxy and MacIP"
description: "Browse today’s websites in Netscape or Internet Explorer on a vintage Mac."
---

Retro Proxy opens websites on your modern computer and simplifies them for your vintage browser. If your Mac already connects to the Internet, skip to [setting up the proxy](#set-up-the-http-proxy).

MacIP gives a Mac an IP connection over AppleTalk. Retro Proxy fetches HTTPS pages for browsers that only support older HTTP.

## Get an address over AppleTalk

1. Open **Settings → MacIP** on the host. Choose an unused private subnet, enter a reachable DNS server and start the gateway. Choose the network that carries the Mac’s AppleTalk traffic.
2. On the Classic Mac, open **TCP/IP**, connect via **AppleTalk (MacIP)** and choose a server-supplied address. In MacTCP, choose the AppleTalk interface and server addressing.
3. Save and close the control panel. Start a TCP/IP application to request a lease. Check **Network Inspector** for the assigned address.

```sh
aft macip start --interface en0 --subnet 192.168.199.0/24 --dns 1.1.1.1
```

![AfterTalk’s MacIP gateway settings](/AfterTalk/gui/light/06-macip.png)
![AfterTalk’s MacIP gateway settings](/AfterTalk/gui/dark/06-macip.png)

*AfterTalk’s MacIP gateway settings*

![A MacIP address in the Mac OS 9.2.2 TCP/IP panel](/AfterTalk/test-matrix/artifacts/20261226-macos922-completion/mip002-tcpip-macip-lease.png)

*A MacIP address in the Mac OS 9.2.2 TCP/IP panel*

## Set up the HTTP proxy

On a LAN, use the AfterTalk host’s address, for example `192.168.1.42:1984`. On builds with gateway forwarding, [PPP dial-in](/AfterTalk/docs/dial-in/) and MacIP clients can connect directly at `<gatewayIP>:1984`. For example, enter `192.168.223.1` in the address field and `1984` in the port field if your gateway is `192.168.223.1`.

1. In **Settings → Proxy**, start the HTTP proxy in Retro mode. The new default HTTP port is **1984**. If you have an older build, set that port explicitly. Alternatively, bind to the host’s LAN address with the command below.
2. In Internet Explorer, open **Edit → Preferences → Network → Proxies**. Enable the web proxy and enter the host address and port separately. For Netscape, use **Advanced → Proxies → Manual**.
3. Enter `http://example.com/`. AfterTalk makes the upstream HTTPS request. Check **Proxy Activity** for the request and response.

```sh
aft proxy http --host 192.168.1.42 --port 1984 --transform retro
```

Keep the proxy on a private network. The browser-to-proxy connection is plain HTTP. Avoid logins and private data. Pages that rely on modern JavaScript may still be blank.

![Internet Explorer 4 on Mac OS 8.1 through Retro Proxy](/AfterTalk/test-matrix/artifacts/20261226-phase1-fixes-live/14-macos81-ie4-hn-https-clean-svg.png)

*Internet Explorer 4 on Mac OS 8.1 through Retro Proxy*

![Internet Explorer 5 on Mac OS 9.2.2 through Retro Proxy](/AfterTalk/test-matrix/artifacts/20261226-ppc-macos922-netboot/13-macos922-ie5-hn-https.png)

*Internet Explorer 5 on Mac OS 9.2.2 through Retro Proxy*

## Choose how to handle a page

For Netscape, Internet Explorer or Classilla, **Retro** simplifies HTML and CSS and converts images. Try **Passthrough** for a small page that already renders correctly or **Wayback** for archived content. The host handles modern HTTPS, including TLS 1.3.

For IRC, mail and news clients, use the separate **Retro TLS Bridge**. Point the client at the bridge’s local port and configure the upstream TLS or STARTTLS server on AfterTalk. Keep the plaintext leg on a trusted network.

MacIP uses userspace NAT without kernel forwarding or root access for translation. Raw EtherTalk still requires interface permissions.

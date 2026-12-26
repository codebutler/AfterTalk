---
title: "Retro Proxy and MacIP"
description: "Configure MacTCP or Open Transport and browse HTTPS sites with Internet Explorer 4 or 5."
---

MacIP supplies an IP connection over AppleTalk. Retro Proxy fetches HTTPS pages for browsers that can only use older HTTP. If the Mac already has working TCP/IP, skip to the proxy.

![Setup Assistant displays the host address to enter in the browser.](/AfterTalk/gui/light/06-wizard-retro-proxy.png)
![Setup Assistant displays the host address to enter in the browser.](/AfterTalk/gui/dark/06-wizard-retro-proxy.png)

*Setup Assistant displays the host address to enter in the browser.*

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

1. In **Settings → Proxy**, start the HTTP proxy in Retro mode. Copy the address. Alternatively, bind to the host’s LAN address with the command below.
2. In Internet Explorer, open **Edit → Preferences → Network → Proxies**. Enable the web proxy and enter the host address and port separately. For Netscape, use **Advanced → Proxies → Manual**.
3. Enter `http://example.com/`. AfterTalk makes the upstream HTTPS request. Check **Proxy Activity** for the request and response.

```sh
aft proxy http --host 192.168.1.42 --port 8080 --transform retro
```

![Browser proxy preferences on Mac OS 8.1](/AfterTalk/test-matrix/artifacts/20261226-m68k-zero-sudo/23-macos81-ie-proxy-configured.png)

*Proxy preferences on Mac OS 8.1*

Keep the proxy on a private network. The browser-to-proxy connection is plain HTTP. Avoid logins and private data. Pages that rely on modern JavaScript may still be blank.

![Internet Explorer 4 on Mac OS 8.1 through Retro Proxy](/AfterTalk/test-matrix/artifacts/20261226-phase1-fixes-live/14-macos81-ie4-hn-https-clean-svg.png)

*Internet Explorer 4 on Mac OS 8.1 through Retro Proxy*

![Internet Explorer 5 on Mac OS 9.2.2 through Retro Proxy](/AfterTalk/test-matrix/artifacts/20261226-ppc-macos922-netboot/13-macos922-ie5-hn-https.png)

*Internet Explorer 5 on Mac OS 9.2.2 through Retro Proxy*

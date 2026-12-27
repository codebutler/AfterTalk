---
title: "Network time server"
description: "Set your vintage Mac’s clock from your modern computer."
---

If your Mac forgets the date every time you unplug it, let it get the time from AfterTalk. Check the clock on your modern computer first.

Use TimeLord for an AppleTalk-only Mac or SNTP for a later Mac with TCP/IP.

![TimeLord and SNTP settings in AfterTalk](/AfterTalk/gui/light/13-time.png)
![TimeLord and SNTP settings in AfterTalk](/AfterTalk/gui/dark/13-time.png)

*TimeLord and SNTP settings in AfterTalk*

## Set the clock over AppleTalk

1. In **Settings → Time**, choose the AppleTalk interface and a server name. Enable TimeLord and start the service. The default is local wall-clock time.
2. Open a TimeLord client such as TARDIS on the Classic Mac. Select the host in its zone and request a synchronization.
3. Compare the menu bar clock with the host. If they differ by whole hours, check whether the client expects local time or GMT before changing the host.

```sh
aft time serve --interface en0 --name Studio --no-sntp
```

![TARDIS on System 7.6.1 after synchronization](/AfterTalk/test-matrix/artifacts/20261226-m68k-rootless-l2/tim-tardis-synced-sys761.png)

*TARDIS on System 7.6.1 after synchronization*

## Use network time over IP

Enable SNTP in AfterTalk. Make sure UDP 123 is available on the host. On a Mac with network time support, open **Date & Time**, enable the network time server and enter the host’s IP address. Update the clock, then check the recent sync list in AfterTalk. If the list stays empty, confirm the Mac’s IP settings and firewall rules.

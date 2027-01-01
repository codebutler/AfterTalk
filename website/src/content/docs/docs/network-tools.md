---
title: AppleTalk Tools
description: Find out what’s on your AppleTalk network, test connections, and watch the traffic.
---

When something on your network doesn’t work, these tools help you find out why. They show every device and service AfterTalk can see, test whether a Mac responds, and let you watch AppleTalk traffic as it happens. If you’ve used Apple’s [Inter•Poll](https://macintoshgarden.org/apps/apple-inter-poll), they’ll feel familiar.

## Open AppleTalk Tools

Click **Utilities** in the toolbar and choose **Network Inspector…** or **Packet Monitor…**. On a Mac, they’re also in the **Network** menu. Both open the same window. At the top, choose the network to look at: Ethernet, LocalTalk over UDP, a TashTalk adapter, an AURP tunnel, or your connected peers. Packet Monitor can’t watch peers. The Web Demo only offers Ethernet and AURP.

## Network Inspector

The **Zones & NBP** tab lists the zones on your network and everything in them, such as file servers, printers, Macs and games. Filter the list by zone, type or name, and click an entry to test whether it responds.

![Network Inspector in AfterTalk showing AppleTalk zones, NBP entities, and an AEP echo test](/AfterTalk/gui/light/network-inspector.png)
![Network Inspector in AfterTalk showing AppleTalk zones, NBP entities, and an AEP echo test](/AfterTalk/gui/dark/network-inspector.png)

*Network Inspector in AppleTalk Tools*

The other tabs:

- **Routing Table** shows the networks and zones your [AppleTalk Router](/AfterTalk/docs/routing/) knows while it’s running.
- **MacIP Leases** shows which Macs got an IP address from [MacIP](/AfterTalk/docs/dial-in/#macip).
- **Resolve** finds the AppleTalk and Ethernet address behind a name.
- **Ping** checks whether a device responds, how quickly, and how many replies get lost.

To learn about a single Mac, such as its model and system version, [Get Info](/AfterTalk/docs/chooser/#remote-computer-get-info-i) is easier.

## Packet Monitor

**Packet Monitor** shows AppleTalk packets as they arrive, and explains what’s in them. Select one to see its fields and raw bytes. Filter by protocol to find what you’re after: **NBP** if a server doesn’t show up, for example, or **AFP** if a file won’t copy.

![Packet Monitor in AfterTalk decoding live AppleTalk frames with a hex and ASCII dump](/AfterTalk/gui/light/packet-monitor.png)
![Packet Monitor in AfterTalk decoding live AppleTalk frames with a hex and ASCII dump](/AfterTalk/gui/dark/packet-monitor.png)

*Packet Monitor in AppleTalk Tools*

## AfterTalk Helper Monitor (macOS)

On a Mac, a background program called AfterTalk Helper gives AfterTalk access to Ethernet and connects disks you mount in Finder. Choose **Utilities → Helper Monitor…** to see if it’s working:

- The top of the window says whether the Helper is connected. If it isn’t, click **Enable Helper** and approve it in System Settings.
- **Connections** lists the servers the Helper is connected to.
- **Log** shows its latest messages. Use **Copy Log** to include them in a bug report.

![Helper Monitor window in AfterTalk showing a connected AfterTalk Helper daemon with active TCP/IP and AppleTalk sessions](/AfterTalk/gui/light/helper-monitor.png)
![Helper Monitor window in AfterTalk showing a connected AfterTalk Helper daemon with active TCP/IP and AppleTalk sessions](/AfterTalk/gui/dark/helper-monitor.png)

*Helper Monitor in AfterTalk*

## Diagnostics from Terminal

You can do all of this with `aft talk` too. Replace `en0` with your Ethernet interface, or swap `--interface en0` for `--ltoudp`, `--serial-device /dev/cu.usbserial-...`, or `--aurp host`:

```bash
# List AppleTalk zones
aft talk zones --interface en0

# List everything in all zones (add --watch to keep looking)
aft talk discover --interface en0 --all

# Find network games and measure how quickly their Macs respond
aft talk discover --interface en0 --games --ping

# Find a Mac's Ethernet address
aft talk resolve --interface en0 Mac9

# Check whether a Mac responds
aft talk ping --interface en0 Mac9 --count 4 --size 32

# Get Info about a Mac (add --deep for more)
aft talk info --interface en0 "Quadra 800"

# Watch packets of some protocols
aft talk sniff --interface en0 --filter nbp,asp,zip --hex
```

To check TCP/IP discovery protocols as well, run `aft talk discover --slp` (for Mac OS 8.5–9 Network Browser) or `aft talk discover --bonjour` (for Mac OS X). See [`aft talk`](/AfterTalk/docs/cli/#aft-talk--appletalk-diagnostics--dial-in) in the [CLI reference](/AfterTalk/docs/cli/) for all options. For common connection problems, see [Troubleshooting](/AfterTalk/docs/troubleshooting/).

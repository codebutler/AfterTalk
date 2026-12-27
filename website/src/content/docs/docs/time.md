---
title: Time Server
description: Set a vintage Mac’s clock from the computer running AfterTalk over AppleTalk or a local IP network.
---

AfterTalk can set a vintage Mac’s clock over the network. Mac OS 8.5 through 9 use the network time option in the Date & Time control panel, and earlier systems use a TimeLord client over AppleTalk. AfterTalk sends the time from the computer it runs on, so check that computer’s clock first.

## Mac OS 8.5 through 9

1. Open **Settings → Time** in AfterTalk and select **Enable Local SNTP / NTP Responder**.
2. Leave **UDP Port** at `123` for the Mac’s built-in client. If you only need this service, clear **Enable TimeLord over AppleTalk**. Click **Start**.
3. On the vintage Mac, open the **Date & Time** control panel. Select **Use a Network Time Server**, click **Server Options…**, choose **Edit list…** from the server pop-up menu, and add the local IP address of the computer running AfterTalk.
4. Click **Set Time Now** (or request an update). In AfterTalk, look under **Recent Syncs** for the Mac’s address.

![The Date & Time control panel on Mac OS 9.2.2 with Use a Network Time Server enabled and AfterTalk selected as the time server](/AfterTalk/classic/date-time.png)

*The Date & Time control panel on Mac OS 9.2.2 configured to sync with AfterTalk*

## System 6 through Mac OS 8.1

1. In **Settings → Time**, select **Enable TimeLord over AppleTalk**.
2. Enter a **Server Name**, select the **Interface** connected to the Mac and choose **Local Time (System 6 / Classic)**. If the client applies its own time zone correction, use **GMT / UTC (Netatalk default)**.
3. Click **Start**. On the Mac, use a TimeLord client such as [Tardis](https://macintoshgarden.org/apps/tardis-and-timelord) to find the server and set the clock.

You can enable both services if your Macs span several generations.

![Time Server settings in AfterTalk with TimeLord over AppleTalk and the local SNTP responder running alongside recent client syncs](/AfterTalk/gui/light/time.png)
![Time Server settings in AfterTalk with TimeLord over AppleTalk and the local SNTP responder running alongside recent client syncs](/AfterTalk/gui/dark/time.png)

*Time Server settings and recent syncs in AfterTalk*

## Check the server from Terminal

Run this on the host to test its network time responder. To test from another computer, substitute the host’s local IP address.

```bash
aft time query --sntp 127.0.0.1 --port 123
```

See [`aft time`](/AfterTalk/docs/cli/#aft-time--timelord--sntp-time-server) in the [CLI reference](/AfterTalk/docs/cli/) for running and querying both TimeLord and SNTP servers from Terminal.

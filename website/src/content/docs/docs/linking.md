---
title: "Program Linking and AppleScript"
description: "Write a script for a vintage Mac and see which commands its apps understand."
---

Ask Finder on your vintage Mac to list its disks. You can run the script from your modern computer while someone else keeps using the Mac.

Program Linking sends Apple events to Finder or another scriptable application. First, give your account permission to send them.

![The File Sharing control panel on Mac OS 8.1](/AfterTalk/test-matrix/artifacts/20261226-m68k-zero-sudo/06-macos81-file-sharing.png)

*The File Sharing control panel on Mac OS 8.1*

## Allow remote events

1. Open **Sharing Setup** on System 7 or **File Sharing** on Mac OS 8 or 9. Set the computer name and start **Program Linking**.
2. In **Users & Groups**, allow the intended account to link to programs. Open the target application on the Mac.
3. In AfterTalk choose **Network → Program Linking**. Select the Mac, refresh the applications list and select Finder. Authenticate with the account you enabled.
4. Open the **Scripting Dictionary** tab and fetch the dictionary. Look for the event name and its parameters before sending a command.

## Check the application list

```sh
aft ppc hosts --interface en0
aft ppc list --interface en0 "Power Mac G4"
aft ppc dictionary --interface en0 "Power Mac G4" Finder \
  --user alex --password-stdin
```

Replace the host name with one returned by `hosts`. On Mac OS 9 with TCP Program Linking configured, try `aft ppc list eppc://192.168.1.50:3031`. If the host appears without your application, confirm the application is running and accepts remote events.

## Run a script

From **Program Linking**, click **Script Editor**. AfterTalk’s Platinum editor uses the pure Swift `AppleScriptEngine` and highlights syntax as you type. Select the remote host and use **Open Dictionary** to check the terms Finder supplies through `GetAETE`. Program Linking uses PPC Toolbox (`PPCToolBox`) over AppleTalk ADSP or, on Mac OS 9, `eppc://` over TCP 3031.

```applescript
tell application "Finder" to get name of every disk
```

Click **Check Syntax**, then **Run**. Compare **Result** with the disks on the Mac’s desktop. **Event Log** shows the Apple events and replies. Use **Stop** to interrupt execution. A script can pass syntax checking even when the target application lacks a command.

To check the same expression locally from the terminal, run the following.

```sh
aft ppc eval --check-only 'tell application "Finder" to get name of every disk'
```

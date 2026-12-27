---
title: Program Linking and AppleScript
description: Send AppleScript commands to applications on a vintage Mac and browse their scripting dictionaries.
---

Program Linking lets AfterTalk send Apple events to Finder and other scriptable applications on a vintage Mac. You can write and run AppleScript in AfterTalk’s Script Editor, and look up the commands each application understands, while someone else keeps using the Mac.

## Turn on Program Linking

1. On Mac OS 8 or 9, open the **File Sharing** control panel. On System 7, open **Sharing Setup**.
2. Enter an **Owner Name**, **Owner Password** and **Computer Name**. Under **Program Linking**, click **Start**. On Mac OS 9, select **Enable Program Linking clients to connect over TCP/IP** to connect by IP address as well.
3. In **Users & Groups**, open the account you’ll sign in with and allow it to link to programs.
4. Open the application you want to script, such as Finder or SimpleText.

![The File Sharing control panel on Mac OS 9.2.2 with Program Linking on](/AfterTalk/classic/program-linking.png)

*The File Sharing control panel on Mac OS 9.2.2, with Program Linking on*

## Find an application’s commands

1. In AfterTalk, choose **Network → Program Linking…** on macOS, or **Utilities → Program Linking…** in the toolbar.
2. Select the Mac under **Program Linking Hosts** and sign in with the account you allowed.
3. Select an application and open the **Scripting Dictionary (GetAETE)** tab to see its commands and their parameters.

## Run a script

Click **Script Editor…** in Program Linking, or choose **Script Editor…** from the same menu. Choose the Mac under **Target** and type a script. AfterTalk highlights the syntax as you type.

```applescript title="Disks.applescript"
tell application "Finder" to get name of every disk
```

Click **Check Syntax**, then **Run**. The **Result** tab shows the value the Mac sent back, and **Event Log** lists each Apple event and reply. Click **Stop** to interrupt a long script, or **Open Dictionary…** to look up a command.

![AfterTalk’s Script Editor with a Finder script and its result from Mac OS 9.2.2](/AfterTalk/gui/light/script-editor.png)
![AfterTalk’s Script Editor with a Finder script and its result from Mac OS 9.2.2](/AfterTalk/gui/dark/script-editor.png)

*Script Editor in AfterTalk, with a result from Mac OS 9.2.2*

A script can pass **Check Syntax** and still fail if the application doesn’t support a command. Check its dictionary first.

## Use Program Linking from Terminal

Replace `en0` with the network interface connected to the Mac, and `Power Mac G4` with a computer name from the first command.

```bash
aft ppc hosts --interface en0
aft ppc list --interface en0 "Power Mac G4"
aft ppc dictionary --interface en0 "Power Mac G4" Finder \
  --user alex --password-stdin
```

On Mac OS 9 with TCP/IP connections enabled, you can use the Mac’s IP address instead, as in `aft ppc list eppc://192.168.1.50:3031`. To check a script’s syntax without sending it, run `aft ppc eval --check-only` followed by the script in quotes.

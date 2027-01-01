---
title: Program Linking & AppleScript
description: Send AppleScript commands to applications on a vintage Mac and browse their scripting dictionaries.
---

Program Linking lets AfterTalk send Apple events to Finder and other scriptable applications on a vintage Mac. You can write and run AppleScript in AfterTalk’s Script Editor, and look up the commands each application understands, while someone else keeps using the Mac.

## Turn on Program Linking

1. On Mac OS 8 or 9, open the **File Sharing** control panel. On System 7, open **Sharing Setup**.
2. Enter an **Owner Name**, **Owner Password** and **Computer Name**. Under **Program Linking**, click **Start**. On Mac OS 9, select **Enable Program Linking clients to connect over TCP/IP** to connect by IP address as well.
3. In **Users & Groups**, open the account you’ll sign in with and allow it to link to programs.
4. Open the application you want to script, such as Finder or [SimpleText](https://macintoshgarden.org/apps/simpletext).

![The File Sharing control panel on Mac OS 9.2.2 with Program Linking on](/AfterTalk/classic/program-linking.png)

*The File Sharing control panel on Mac OS 9.2.2, with Program Linking on*

## Find an application’s commands

1. In AfterTalk, choose **Network → Program Linking…** on macOS, or **Utilities → Program Linking…** in the toolbar.
2. Select the Mac under **Program Linking Hosts** and sign in with the account you allowed.
3. Select an application under **Linkable Applications** to send remote Finder or Apple events directly, or open the **Scripting Dictionary (GetAETE)** tab to browse its commands and parameters.

![Program Linking window in AfterTalk showing discovered vintage Mac hosts, linkable applications, remote actions, and the Apple Event log](/AfterTalk/gui/light/program-linking.png)
![Program Linking window in AfterTalk showing discovered vintage Mac hosts, linkable applications, remote actions, and the Apple Event log](/AfterTalk/gui/dark/program-linking.png)

*Program Linking browser and remote Apple Event actions in AfterTalk*

## Run a script

Click **Script Editor…** in Program Linking, or choose **Script Editor…** from the same menu. Use an `of machine` clause in your `tell` block to target a vintage Mac over AppleTalk:

```applescript title="Disks.applescript"
tell application "Finder" of machine "Power Mac G4"
    get name of every disk
end tell
```

On a multi-zone network, add `of zone "Engineering"` after `of machine "Power Mac G4"`. If you pick a Mac from Script Editor’s **Target** dropdown, you can omit the `of machine` clause and write `tell application "Finder"` directly.

For Mac OS 9 with TCP/IP Program Linking enabled, use an `eppc://` address instead:

```applescript title="Disks (TCP/IP).applescript"
tell application "Finder" of machine "eppc://192.168.1.50"
    get name of every disk
end tell
```

AfterTalk highlights the syntax as you type. Click **Check Syntax**, then **Run**. The **Result** tab shows the value the Mac sent back, and **Event Log** lists each Apple event and reply. Click **Stop** to interrupt a long script, or **Open Dictionary…** to look up a command.

![AfterTalk’s Script Editor with a Finder script and its result from Mac OS 9.2.2](/AfterTalk/gui/light/script-editor.png)
![AfterTalk’s Script Editor with a Finder script and its result from Mac OS 9.2.2](/AfterTalk/gui/dark/script-editor.png)

*Script Editor in AfterTalk, with a result from Mac OS 9.2.2*

Inside a `tell application` block a script can also use the application’s own commands, such as `list people` in a chat program. AfterTalk reads the application’s dictionary when you click **Run**, before it sends the first command, so a misspelled command stops the script before it changes anything. Only if a variable names the application, its block is checked when the script reaches it.

**Check Syntax** doesn’t contact the Mac. It tells you from which line on commands are left to be checked when the script runs.

## Clipboard sync

Program Linking also powers native bidirectional clipboard sync over AppleTalk ADSP and Mac OS 9 `eppc://` (via Standard Additions `'Jons'/'gClp'` & `'pClp'`, with automatic Core Suite `'pcli'` fallback for System 7.5–8.1):

- **Program Linking window:** Under **Remote Actions → Clipboard Sync**, click **Pull Clipboard** or **Push Clipboard** to transfer text (`'TEXT'` MacRoman + CR ↔ UTF-8 + LF) and graphics (`'PICT'` ↔ PNG) between your desktop and the selected Mac.
- **Network Map, Remote Control & Edit menu:** The same **Pull Clipboard from Mac** and **Push Clipboard to Mac** actions are available from the **Network Map** context menu and **Get Info → Actions**, from the global **Edit** menu, and automatically inside [ANA / ARD Remote Control](/AfterTalk/docs/remote/#clipboard-sync) windows whenever a companion Program Linking host is discovered on the same Mac.

## Use Program Linking from Terminal

Replace `en0` with the network interface connected to the Mac, and `Power Mac G4` with a computer name from the first command.

```bash
# Discover hosts, running applications, and scripting dictionaries
aft ppc hosts --interface en0
aft ppc list --interface en0 "Power Mac G4"
aft ppc dictionary --interface en0 "Power Mac G4" Finder \
  --user alex --password-stdin

# Evaluate an AppleScript snippet directly against a remote Mac
aft ppc eval --interface en0 --user alex --password-stdin \
  'tell application "Finder" of machine "Power Mac G4" to get name of every disk'

# Run a saved .applescript file using --host (AppleTalk or eppc://)
aft ppc run Disks.applescript --host eppc://192.168.1.50 \
  --user alex --password-stdin

# Pull or push the vintage Mac's clipboard (text or PNG/PICT)
aft ppc clipboard get --interface en0 "Power Mac G4" --user alex --password-stdin
aft ppc clipboard set --host eppc://192.168.1.50 "Hello from AfterTalk" \
  --user alex --password-stdin
```

The user name and password are for the Mac that you chose: the one in `--host`, or the **Target** in Script Editor. AfterTalk connects as a guest to any other Mac that a script names. Without `--host`, `--user` is for every Mac that the script names. To log in to another Mac as well, write the name and password in the script: `of machine "eppc://alex:secret@192.168.1.50"`.

To check a script’s syntax locally without sending it, add `--check-only` to `aft ppc eval` or `aft ppc run`. See [`aft ppc`](/AfterTalk/docs/cli/#aft-ppc--program-linking--applescript) in the [CLI reference](/AfterTalk/docs/cli/) for all Program Linking and clipboard flags and subcommands.

---
title: "Program Linking"
description: "Browse linkable applications and read a remote scripting dictionary."
---

Program Linking sends Apple events to an application. Use it when you want Finder or another scriptable program to perform an action without taking control of the display.

![The File Sharing control panel on Mac OS 8.1](/AfterTalk/test-matrix/artifacts/20261226-m68k-zero-sudo/06-macos81-file-sharing.png)

*The File Sharing control panel on Mac OS 8.1*

## Allow remote events

1. Open **Sharing Setup** on System 7 or **File Sharing** on Mac OS 8 or 9. Set the computer name and start **Program Linking**.
2. In **Users & Groups**, allow the intended account to link to programs. Open the target application on the Mac.
3. In AfterTalk choose **Network → Program Linking**. Select the Mac, refresh the applications list and select Finder. Authenticate with the account you enabled.
4. Open the **Scripting Dictionary** tab and fetch the dictionary. Look for the event name and its parameters before sending a command.

![Finder’s scripting dictionary in AfterTalk](/AfterTalk/gui/light/02-program-linking-dictionary.png)
![Finder’s scripting dictionary in AfterTalk](/AfterTalk/gui/dark/02-program-linking-dictionary.png)

*Finder’s scripting dictionary in AfterTalk*

## Check the application list

```sh
aft ppc hosts --interface en0
aft ppc list --interface en0 "Power Mac G4"
aft ppc dictionary --interface en0 "Power Mac G4" Finder \
  --user alex --password-stdin
```

Replace the host name with one returned by `hosts`. On Mac OS 9 with TCP Program Linking configured, try `aft ppc list eppc://192.168.1.50:3031`. If the host appears without your application, confirm the application is running and accepts remote events.

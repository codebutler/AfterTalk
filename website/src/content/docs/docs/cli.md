---
title: Copy files with aft
description: Find a file server, open a disk and download a document from Terminal.
---

Use `aft` to copy files from a Mac when you're working in Terminal or running AfterTalk on a Raspberry Pi without a display. You can browse interactively or run a single command from a script.

## Get the command

On macOS, click **Install Command…** under **System Integration** in Setup Assistant. You can also run `/Applications/AfterTalk.app/Contents/MacOS/aft` directly. The Linux desktop and command-line [packages](/AfterTalk/docs/install/) both include `aft`.

Run `aft --help` to check your installation.

## Connect to a file server

For a server with file sharing over TCP/IP, replace the address and account name below. Enter your password when prompted and select a disk by number if you see a list.

```bash
aft afp connect --host 192.168.1.25 --user pat
```

For a Mac using AppleTalk over Ethernet, discover its address first. Replace `en0` with your interface name and `100.42.250` with the three-part address from discovery.

```bash
aft talk discover --interface en0
aft afp connect --transport ethertalk --interface en0 --host 100.42.250 --user pat
```

## Copy a document

At the `afp:` prompt, enter one line at a time. Use the names from your own directory listings. This example saves a copy of **Letter** as **Letter-copy** in the local folder where you started `aft`.

```text
ls
cd Documents
ls
get Letter Letter-copy
quit
```

To copy in the other direction, use `put LocalFile RemoteName` in a writable folder.

## Run once and exit

For a server that allows guests, list the contents of a specific volume without entering the interactive prompt.

```bash
aft afp connect --host 192.168.1.25 --guest --volume Public --command "ls"
```

Use `--list-volumes` in place of `--volume Public --command "ls"` to find the exact disk name. See the [command reference](https://github.com/codebutler/AfterTalk/blob/main/docs/REFERENCE.md) for more examples.

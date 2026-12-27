---
title: "Command line"
description: "Find a Mac, see its shared disks and copy a file from Terminal."
---

You can copy files to and from a vintage Mac without opening the desktop app. This is especially handy if AfterTalk runs on a Raspberry Pi without a monitor.

The commands below assume that `aft` is on your PATH. In a source checkout, build it with `swift build --product aft` and substitute `.build/debug/aft`.

## Find a server

```sh
aft talk zones --interface en0
aft talk discover --interface en0
aft talk discover --ltoudp --all
```

Use the first two commands on Ethernet. The third lists services on LocalTalk over UDP. Look for an `AFPServer` entry and note its network, node and socket. Rediscover the address after a restart.

## Inspect the network

Use Network Inspector to browse zones and NBP names, run an AEP echo test, or examine the RTMP routing table and ZIP zones. Packet Monitor shows the protocols crossing the selected interface. To capture a short sample on an isolated LocalTalk over UDP network, run `aft talk sniff --ltoudp --count 50`.

## Open a volume

For AFP over TCP, replace the address and user below. Supply the password on standard input. Use `--guest` instead of the username and password flags for a guest-enabled test server.

```sh
aft afp connect --host 192.168.1.50 --user alex \
  --password-stdin --list-volumes
aft afp connect --host 192.168.1.50 --user alex \
  --password-stdin --volume "Macintosh HD" --command "ls"
```

For EtherTalk, substitute the address from discovery. Omit `--command` to keep the session open.

```sh
aft afp connect --transport ethertalk --interface en0 \
  --host 100.42.254 --guest --volume Exchange
```

## Transfer a test file

At the AFP prompt, run `ls`. If the server has a file called `Notes`, download it with `get Notes /tmp/Notes`. On a writable volume, send a copy back with `put /tmp/Notes NotesCopy`. Verify the result in Finder before disconnecting.

For more options, run `aft afp connect --help` or see the [full CLI and protocol reference](https://github.com/codebutler/AfterTalk/blob/main/docs/REFERENCE.md).

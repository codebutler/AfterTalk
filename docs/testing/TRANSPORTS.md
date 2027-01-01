# Testing the transports

How to try `aft` against a real or emulated Mac over TCP and EtherTalk. To set up emulated Macs, see [VM Lab Setup](VM_LAB_SETUP.md).

The `aft` CLI supports the following transport protocols:

## 1. TCP/DSI (Default)
AFP over TCP/IP using DSI (Data Stream Interface) on port 548.

```bash
.build/debug/aft afp connect --host <server-ip> --user <username> --password-stdin
```

**Status**: Fully working

## 2. EtherTalk (Raw Ethernet)
Raw AppleTalk frames over Ethernet using BPF. Communicates directly with Classic Mac systems.

```bash
# Always discover servers first to get current addresses
.build/debug/aft talk discover
# Example output: Mac7:AFPServer:* (65280.226.254)

# Connect using discovered address
.build/debug/aft afp connect --transport ethertalk --interface vmenet0 \
  --host <address-from-discover> --user <username> --password-stdin
```

**Status**: Fully working

**Note**: vmenet virtual interfaces don't require elevated privileges. Physical interfaces may need sudo.

## Test Servers

| Server | Transport | Notes |
|--------|-----------|-------|
| Mac7 | EtherTalk | Local test VM (supply credentials via `AFTERTALK_PASSWORD` or `--password-stdin`) |
| Mac9 | EtherTalk, TCP | Local test VM (supply credentials via `AFTERTALK_PASSWORD` or `--password-stdin`) |

## Common Test Commands

```bash
# Discover available servers
.build/debug/aft talk discover

# Test connection with directory listing (redirect output!)
.build/debug/aft --log-level debug afp connect \
  --transport ethertalk --interface vmenet0 \
  --host <address> --user <username> --command "ls" \
  > /tmp/test.log 2>&1 && echo "SUCCESS" || echo "FAILED"

# Test file operations
.build/debug/aft afp connect --transport ethertalk --interface vmenet0 \
  --host <address> --user <username> \
  --command "get SomeFile.txt /tmp/downloaded.txt"

.build/debug/aft afp connect --transport ethertalk --interface vmenet0 \
  --host <address> --user <username> \
  --command "put /tmp/local.txt RemoteFile.txt"
```

## Analyzing Debug Logs

```bash
grep -i "error\|fail\|timeout" /tmp/test.log
grep -c "enumerate" /tmp/test.log          # Count enumerate packets
grep "ATP\|TReq\|TResp" /tmp/test.log | head -20  # ATP transaction flow
```

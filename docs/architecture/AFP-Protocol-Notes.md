# AFP Protocol Notes

## Overview

Apple Filing Protocol (AFP) is Apple's proprietary file sharing protocol used by Classic Mac OS and Mac OS X. This implementation focuses on AFP 2.1 and 2.2, which are used by System 7, 8, and 9.

## Protocol Stack

```
┌─────────────────────────┐
│      AFP Commands       │  Application Layer
├─────────────────────────┤
│         DSI             │  Session Layer (AFP over TCP)
├─────────────────────────┤
│         TCP             │  Transport Layer
└─────────────────────────┘

┌─────────────────────────┐
│      AFP Commands       │  Application Layer
├─────────────────────────┤
│         ASP             │  Session Layer (AFP over AppleTalk)
├─────────────────────────┤
│         ATP             │  Transport Layer
├─────────────────────────┤
│         DDP             │  Network Layer
├─────────────────────────┤
│        EtherTalk        │  Data Link (802.2 SNAP)
└─────────────────────────┘
```

## DSI (Data Stream Interface)

DSI is the session layer protocol that transports AFP commands over TCP/IP (port 548).

### DSI Header Format (16 bytes)

| Offset | Size | Field         | Description                          |
|--------|------|---------------|--------------------------------------|
| 0      | 1    | Flags         | 0x00=Request, 0x01=Reply             |
| 1      | 1    | Command       | DSI command code                     |
| 2      | 2    | Request ID    | Unique request identifier            |
| 4      | 4    | Error/Offset  | Error code (reply) or write offset   |
| 8      | 4    | Total Length  | Length of data following header      |
| 12     | 4    | Reserved      | Must be zero                         |

### DSI Commands

| Code | Name         | Description                              |
|------|--------------|------------------------------------------|
| 1    | CloseSession | Close the DSI session                    |
| 2    | Command      | AFP command (most traffic)               |
| 3    | GetStatus    | Get server status (before login)         |
| 4    | OpenSession  | Open a new DSI session                   |
| 5    | Tickle       | Keep-alive message                       |
| 6    | Write        | AFP write with data payload              |
| 8    | Attention    | Server notification (shutdown, etc.)     |

## AFP Versions

| Version | Release    | Key Features                             |
|---------|------------|------------------------------------------|
| AFP 2.1 | Mac OS 8.1 | Base version, 2GB file limit             |
| AFP 2.2 | Mac OS 8.5 | Two-way auth, improved error handling    |
| AFP 3.0 | Mac OS X   | Unicode names, >2GB files (not in scope) |

## AFP Commands (Subset)

### Session Commands

| Code | Name           | Description                           |
|------|----------------|---------------------------------------|
| 15   | FPGetSrvrInfo  | Get server information                |
| 16   | FPGetSrvrParms | Get server parameters (volume list)  |
| 18   | FPLogin        | Login with credentials                |
| 19   | FPLoginCont    | Continue multi-stage login            |
| 20   | FPLogout       | Logout from server                    |

### Volume Commands

| Code | Name           | Description                           |
|------|----------------|---------------------------------------|
| 2    | FPCloseVol     | Close a volume                        |
| 17   | FPGetVolParms  | Get volume parameters                 |
| 24   | FPOpenVol      | Open a volume                         |

### Directory Commands

| Code | Name              | Description                        |
|------|-------------------|------------------------------------|
| 6    | FPCreateDir       | Create directory                   |
| 9    | FPEnumerate       | List directory contents            |
| 34   | FPGetFileDirParms | Get file/directory parameters      |
| 35   | FPSetFileDirParms | Set file/directory parameters      |

### File Commands

| Code | Name           | Description                           |
|------|----------------|---------------------------------------|
| 4    | FPCreateFile   | Create a new file                     |
| 8    | FPDelete       | Delete file or empty directory        |
| 28   | FPRename       | Rename file or directory              |

### Fork Commands

| Code | Name           | Description                           |
|------|----------------|---------------------------------------|
| 4    | FPCloseFork    | Close an open fork                    |
| 11   | FPFlushFork    | Flush fork to disk                    |
| 26   | FPOpenFork     | Open data or resource fork            |
| 27   | FPRead         | Read from fork                        |
| 33   | FPWrite        | Write to fork                         |

## Authentication (UAMs)

### Supported UAMs

1. **No User Authent** - Guest access, no password
2. **Cleartxt Passwrd** - Password sent in cleartext (8 bytes)
3. **Randnum Exchange** - DES challenge-response

### Randnum Exchange Flow

```
Client                          Server
   |                               |
   |-- FPLogin (username) -------->|
   |                               |
   |<-- Challenge (8 bytes) -------|
   |                               |
   |-- DES(challenge, password) -->|
   |                               |
   |<-- Success/Failure ---------- |
```

## File Naming

### HFS Limits
- Maximum filename: 31 characters
- Path separator: `:` (colon)
- Encoding: MacRoman

### Invalid Characters
- Colon (`:`) - path separator
- Control characters (0x00-0x1F)
- DEL (0x7F)

## Finder Info

32 bytes of metadata stored with each file:

| Offset | Size | Field        | Description                       |
|--------|------|--------------|-----------------------------------|
| 0      | 4    | Type         | File type (e.g., 'TEXT')          |
| 4      | 4    | Creator      | Creator application (e.g., 'ttxt')|
| 8      | 2    | Finder Flags | Visibility, label, etc.           |
| 10     | 4    | Location     | Position in parent window         |
| 14     | 2    | Folder       | Reserved                          |
| 16     | 16   | Extended     | Extended Finder info              |

## Resource Forks

Classic Mac files have two forks:
- **Data Fork** - Main file content
- **Resource Fork** - Structured resources (icons, dialogs, etc.)

Both forks are accessed via FPOpenFork with a flag indicating which fork.

## Error Codes

| Code   | Name            | Description                      |
|--------|-----------------|----------------------------------|
| -5000  | Access Denied   | Permission denied                |
| -5001  | Auth Continue   | Multi-stage auth in progress     |
| -5002  | Bad UAM         | Unsupported auth method          |
| -5003  | Bad Version     | Unsupported AFP version          |
| -5006  | Deny Conflict   | Sharing mode conflict            |
| -5008  | Disk Full       | Volume is full                   |
| -5012  | Item Not Found  | File/directory not found         |
| -5017  | Object Exists   | File already exists              |
| -5018  | Object Not Found| Object not found                 |
| -5023  | User Not Auth   | Not logged in                    |

## References

- Inside AppleTalk, Second Edition (Apple Computer, 1990)
- AppleTalk Filing Protocol, Version 2.2 (Apple Developer Documentation)
- Netatalk source code (open source AFP implementation)

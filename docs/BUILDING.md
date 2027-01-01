# Building AfterTalk

How to install Swift and build the command line tool and the tests. Coding agents also follow [AGENTS.md](../AGENTS.md).

## Requirements

- **Swift 6.4+** required (CI builds with 6.4.4; 6.2 fails with strict-memory-safety errors)
- **macOS**: Native build with Swift 6.4 toolchain (or the Xcode that includes it)
- **Linux**: Swift 6.4+ (Ubuntu 22.04 or later)
  - EtherTalk requires root privileges for raw packet access (AF_PACKET sockets)

## Installing Basic Utilities on Linux (Cloud Environments)

**AGENT INSTRUCTIONS**: Some cloud environments (e.g., Claude Code cloud) may be missing basic Unix utilities. If `grep`, `head`, `tail`, etc. are not found, install them:

```bash
apt-get update && apt-get install -y coreutils grep
```

- `coreutils` provides: `head`, `tail`, `cat`, `ls`, `cp`, `mv`, `wc`, etc.
- `grep` provides: `grep`

## Installing Swift on Linux

**AGENT INSTRUCTIONS**: If `swift --version` shows Swift is missing or < 6.4, run these commands yourself:

```bash
# Download Swift 6.4.4 (Ubuntu 24.04 x86_64)
cd /tmp
curl -LO https://download.swift.org/swift-6.4.4-release/ubuntu2404/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE-ubuntu24.04.tar.gz
tar xzf swift-6.4.4-RELEASE-ubuntu24.04.tar.gz
export PATH=/tmp/swift-6.4.4-RELEASE-ubuntu24.04/usr/bin:"$PATH"
swift --version  # MUST show 6.4.x
```

**CRITICAL**: The version number in the URL and path **MUST be 6.4.x or later** (e.g., 6.4.4, the version CI uses). Older versions do not build the project.

**For other platforms**: https://www.swift.org/install/linux/

If your network does not allow `download.swift.org`, use the official Docker image `swift:6.4.4-noble`, which has the same compiler.

## Building the Project

```bash
swift build              # Debug build
swift build -c release   # Release build
swift test               # Run tests
```

The binary will be at `.build/debug/aft` (or `.build/release/aft`).

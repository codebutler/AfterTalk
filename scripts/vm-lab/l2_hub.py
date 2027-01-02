#!/usr/bin/env python3
"""Rootless virtual Layer-2 Ethernet learning switch/hub over localhost UDP.

Bridges raw IEEE 802.3 / Ethernet II frames (14-byte MAC header + payload, zero
encapsulation overhead) between any number of QEMU VMs using `-netdev dgram` and
any number of AfterTalk processes using `--interface udp://127.0.0.1:<hubPort>`
with ZERO `sudo`, ZERO `/dev/bpf`, and ZERO `vmnet` on macOS and Linux.

Wire protocol:
- Any UDP datagram >= 14 bytes is a raw Ethernet L2 frame matching QEMU's
  `net/dgram.c` backend (`[6B dst MAC][6B src MAC][2B len/type][payload]`).
- `b"AFTL2REG"` (8 bytes) registers a dynamic client (e.g. `aft`, `aft router`,
  or a passive `aft talk sniff` listener) before it transmits any Ethernet frame.
- `b"AFTL2PRM"` (8 bytes) registers a permanent peer, like `--peer`. `aft-vm-lab up` sends it from the
  port of a VM that joins a running hub.
- `b"AFTL2BYE"` (8 bytes) cleanly deregisters a dynamic client on close.
- Optional `--pcap <file.pcap>` writes standard libpcap LinkType 1 (`DLT_EN10MB`)
  records for every Ethernet frame crossing the hub.
"""

from __future__ import annotations

import argparse
import json
import os
import selectors
import signal
import socket
import struct
import sys
import threading
import time
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Set, Tuple

REGISTRATION_MAGIC = b"AFTL2REG"
PERMANENT_REGISTRATION_MAGIC = b"AFTL2PRM"
DEREGISTRATION_MAGIC = b"AFTL2BYE"
MIN_ETHERNET_FRAME_LEN = 14
MAX_UDP_DATAGRAM_LEN = 4096

# Standard libpcap global header (little-endian microsecond resolution, LinkType 1 = Ethernet)
PCAP_GLOBAL_HEADER = struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 65535, 1)

PeerAddr = Tuple[str, int]


def parse_peer_spec(raw: str) -> PeerAddr:
    """Parse a `host:port` static peer specification."""
    host, sep, port_str = raw.rpartition(":")
    if not sep or not host:
        raise ValueError(f"Invalid peer '{raw}'. Expected host:port (e.g. 127.0.0.1:15001).")
    port = int(port_str)
    if not (1 <= port <= 65535):
        raise ValueError(f"Invalid peer port '{port_str}' in '{raw}'.")
    return (host, port)


class PcapWriter:
    """Minimal pure-Python stdlib libpcap LinkType 1 (Ethernet) packet writer."""

    def __init__(self, path: Path) -> None:
        self.path = path
        path.parent.mkdir(parents=True, exist_ok=True)
        self._fh = open(path, "wb")
        self._fh.write(PCAP_GLOBAL_HEADER)
        self._fh.flush()
        self.packet_count = 0

    def write_frame(self, frame: bytes, timestamp: Optional[float] = None) -> None:
        ts = time.time() if timestamp is None else timestamp
        sec = int(ts)
        usec = int((ts - sec) * 1_000_000)
        if usec >= 1_000_000:
            sec += 1
            usec -= 1_000_000
        length = len(frame)
        self._fh.write(struct.pack("<IIII", sec, usec, length, length))
        self._fh.write(frame)
        self._fh.flush()
        self.packet_count += 1

    def close(self) -> None:
        if not self._fh.closed:
            self._fh.flush()
            self._fh.close()


class L2Hub:
    """Pure-Python stdlib UDP Layer-2 learning switch / repeater hub.

    - Pre-registered `static_peers` (e.g. QEMU `-netdev dgram` VMs) never age out,
      so broadcast/AARP frames reach idle VMs even before they transmit.
    - Dynamic peers register via `AFTL2REG` or automatically on their first frame.
    - In `switch` mode (default), unicast frames are forwarded to the learned MAC's
      peer and also mirrored to passive `AFTL2REG`-only listeners (such as
      `aft talk sniff`) that have not yet transmitted a source MAC.
    - In `hub` mode, every frame is flooded to all peers except the sender.
    """

    def __init__(
        self,
        *,
        host: str = "127.0.0.1",
        port: int = 0,
        mode: str = "switch",
        static_peers: Iterable[PeerAddr] = (),
        pcap_path: Optional[Path] = None,
        peer_ttl: float = 300.0,
        mac_ttl: float = 300.0,
        segment_name: str = "shared",
    ) -> None:
        if mode not in ("switch", "hub"):
            raise ValueError(f"Unsupported mode '{mode}'. Expected 'switch' or 'hub'.")
        self.host = host
        self.requested_port = port
        self.mode = mode
        self.peer_ttl = peer_ttl
        self.mac_ttl = mac_ttl
        self.segment_name = segment_name

        self._sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        for opt in (socket.SO_RCVBUF, socket.SO_SNDBUF):
            try:
                self._sock.setsockopt(socket.SOL_SOCKET, opt, 512 * 1024)
            except OSError:
                pass
        self._sock.bind((host, port))
        self._sock.setblocking(False)
        self.bound_host, self.bound_port = self._sock.getsockname()

        self._static_peers: Set[PeerAddr] = set(static_peers)
        # Dynamic peer -> last monotonic timestamp
        self._dynamic_peers: Dict[PeerAddr, float] = {}
        # Peers that have transmitted at least one raw Ethernet frame (non-passive)
        self._active_tx_peers: Set[PeerAddr] = set()
        # Learned 6-byte unicast MAC -> (peer, last_seen)
        self._mac_table: Dict[bytes, Tuple[PeerAddr, float]] = {}

        self._pcap: Optional[PcapWriter] = PcapWriter(pcap_path) if pcap_path else None
        self._stop_event = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self._last_sweep = time.monotonic()

        # Stats
        self.frames_received = 0
        self.frames_forwarded = 0

    @property
    def interface_uri(self) -> str:
        """Canonical AfterTalk `--interface` URI targeting this hub."""
        return f"udp://{self.bound_host}:{self.bound_port}"

    def add_static_peer(self, peer: PeerAddr) -> None:
        """Register a permanent peer (e.g. a QEMU VM local UDP port)."""
        self._static_peers.add(peer)

    def known_peers(self) -> Set[PeerAddr]:
        """Return all currently active static and dynamic peers."""
        return set(self._static_peers) | set(self._dynamic_peers.keys())

    def learned_macs(self) -> Dict[bytes, PeerAddr]:
        """Return a snapshot of the learned MAC forwarding table."""
        return {mac: entry[0] for mac, entry in self._mac_table.items()}

    def _remove_peer_macs(self, peer: PeerAddr) -> None:
        stale = [mac for mac, (owner, _) in self._mac_table.items() if owner == peer]
        for mac in stale:
            del self._mac_table[mac]

    def _sweep_expired(self, now: float) -> None:
        if now - self._last_sweep < 5.0:
            return
        self._last_sweep = now

        expired_peers = [
            peer for peer, ts in self._dynamic_peers.items()
            if (now - ts) > self.peer_ttl
        ]
        for peer in expired_peers:
            del self._dynamic_peers[peer]
            self._active_tx_peers.discard(peer)
            self._remove_peer_macs(peer)

        expired_macs = [
            mac for mac, (_, ts) in self._mac_table.items()
            if (now - ts) > self.mac_ttl
        ]
        for mac in expired_macs:
            del self._mac_table[mac]

    def handle_datagram(self, data: bytes, sender: PeerAddr) -> int:
        """Process one incoming UDP datagram and return the number of peer deliveries."""
        now = time.monotonic()

        # Control packets from AfterTalk UDPEthernetDevice (never forwarded to QEMU).
        if data == REGISTRATION_MAGIC:
            if sender not in self._static_peers:
                self._dynamic_peers[sender] = now
            return 0
        if data == PERMANENT_REGISTRATION_MAGIC:
            self._dynamic_peers.pop(sender, None)
            self.add_static_peer(sender)
            return 0
        if data == DEREGISTRATION_MAGIC:
            self._dynamic_peers.pop(sender, None)
            self._active_tx_peers.discard(sender)
            self._remove_peer_macs(sender)
            return 0

        if len(data) < MIN_ETHERNET_FRAME_LEN:
            return 0

        self.frames_received += 1
        if sender not in self._static_peers:
            self._dynamic_peers[sender] = now
        self._active_tx_peers.add(sender)

        dst_mac = data[0:6]
        src_mac = data[6:12]

        # Learn source MAC if unicast (I/G bit == 0) and non-zero.
        if (src_mac[0] & 0x01) == 0 and src_mac != b"\x00\x00\x00\x00\x00\x00":
            self._mac_table[src_mac] = (sender, now)

        if self._pcap is not None:
            self._pcap.write_frame(data)

        all_peers = self._static_peers | set(self._dynamic_peers.keys())
        is_multicast_or_broadcast = (dst_mac[0] & 0x01) != 0

        targets: Set[PeerAddr]
        if self.mode == "hub" or is_multicast_or_broadcast:
            targets = {p for p in all_peers if p != sender}
        else:
            learned = self._mac_table.get(dst_mac)
            if learned is not None and learned[0] in all_peers:
                targets = set()
                if learned[0] != sender:
                    targets.add(learned[0])
                # Mirror unicast traffic to passive AFTL2REG-only sniffers (e.g. `aft talk sniff`).
                for peer in self._dynamic_peers:
                    if peer != sender and peer not in self._active_tx_peers:
                        targets.add(peer)
            else:
                # Unknown unicast destination: flood like a standard L2 learning switch.
                targets = {p for p in all_peers if p != sender}

        delivered = 0
        for peer in targets:
            try:
                self._sock.sendto(data, peer)
                delivered += 1
            except OSError:
                # Ignore transient ICMP port-unreachable / EAGAIN on loopback.
                pass

        self.frames_forwarded += delivered
        self._sweep_expired(now)
        return delivered

    def serve_forever(self, poll_timeout: float = 0.2) -> None:
        """Run the event loop until `stop()` is invoked."""
        sel = selectors.DefaultSelector()
        sel.register(self._sock, selectors.EVENT_READ)
        try:
            while not self._stop_event.is_set():
                events = sel.select(timeout=poll_timeout)
                if not events:
                    self._sweep_expired(time.monotonic())
                    continue
                for _key, _mask in events:
                    while True:
                        try:
                            data, sender = self._sock.recvfrom(MAX_UDP_DATAGRAM_LEN)
                        except BlockingIOError:
                            break
                        except OSError:
                            break
                        self.handle_datagram(data, sender)
        finally:
            sel.close()

    def start_background(self) -> threading.Thread:
        """Start `serve_forever()` in a background daemon thread (useful for tests)."""
        if self._thread is not None and self._thread.is_alive():
            return self._thread
        self._stop_event.clear()
        self._thread = threading.Thread(target=self.serve_forever, daemon=True)
        self._thread.start()
        return self._thread

    def stop(self) -> None:
        """Signal the event loop to stop and release socket + pcap resources."""
        self._stop_event.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
            self._thread = None
        try:
            self._sock.close()
        except OSError:
            pass
        if self._pcap is not None:
            self._pcap.close()


def _write_atomic_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="l2_hub.py",
        description="Rootless pure-Python UDP Layer-2 Ethernet learning switch/hub for QEMU + AfterTalk",
    )
    parser.add_argument("--host", default="127.0.0.1", help="Bind IPv4 address (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=0, help="Bind UDP port (0 = ephemeral, default: 0)")
    parser.add_argument(
        "--mode",
        choices=("switch", "hub"),
        default="switch",
        help="Forwarding mode: MAC-learning switch with sniffer mirroring (default) or repeater hub",
    )
    parser.add_argument(
        "--peer",
        action="append",
        default=[],
        help="Pre-registered static peer host:port (repeatable, e.g. QEMU VM local UDP port)",
    )
    parser.add_argument("--pcap", help="Optional libpcap (LinkType 1 Ethernet) capture output path")
    parser.add_argument("--port-file", help="Write JSON readiness metadata (host, port, interface, pid) atomically")
    parser.add_argument("--pid-file", help="Write daemon PID to this path")
    parser.add_argument("--segment", default="shared", help="Logical segment label (e.g. shared, zone-a, zone-b)")
    parser.add_argument("--peer-ttl", type=float, default=300.0, help="Dynamic peer idle timeout in seconds")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    static_peers = [parse_peer_spec(p) for p in args.peer]
    pcap_path = Path(args.pcap).expanduser() if args.pcap else None

    hub = L2Hub(
        host=args.host,
        port=args.port,
        mode=args.mode,
        static_peers=static_peers,
        pcap_path=pcap_path,
        peer_ttl=args.peer_ttl,
        segment_name=args.segment,
    )

    if args.pid_file:
        _write_atomic_text(Path(args.pid_file), f"{os.getpid()}\n")

    readiness = {
        "host": hub.bound_host,
        "port": hub.bound_port,
        "interface": hub.interface_uri,
        "mode": hub.mode,
        "segment": hub.segment_name,
        "pid": os.getpid(),
        "staticPeers": [f"{h}:{p}" for h, p in sorted(static_peers)],
        "pcap": str(pcap_path) if pcap_path else None,
    }
    if args.port_file:
        _write_atomic_text(Path(args.port_file), json.dumps(readiness, indent=2) + "\n")

    def _handle_signal(_signum: int, _frame: object) -> None:
        hub.stop()

    signal.signal(signal.SIGINT, _handle_signal)
    signal.signal(signal.SIGTERM, _handle_signal)

    print(
        f"AfterTalk Rootless L2 Hub ({hub.segment_name}, mode={hub.mode}) listening on {hub.interface_uri}"
        + (f" (pcap: {pcap_path})" if pcap_path else ""),
        flush=True,
    )
    try:
        hub.serve_forever()
    finally:
        hub.stop()
        if args.pid_file:
            try:
                Path(args.pid_file).unlink(missing_ok=True)
            except OSError:
                pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""Bridge a Linux TAP interface (raw L2 Ethernet) to AfterTalk's l2_hub.py over UDP."""

from __future__ import annotations

import argparse
import fcntl
import os
import selectors
import signal
import socket
import struct
import time

TUNSETIFF = 0x400454CA
IFF_TAP = 0x0002
IFF_NO_PI = 0x1000
REG_MAGIC = b"AFTL2REG"
BYE_MAGIC = b"AFTL2BYE"


def open_tap(name: str) -> int:
    fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
    ifr = struct.pack("16sH", name.encode("ascii"), IFF_TAP | IFF_NO_PI)
    fcntl.ioctl(fd, TUNSETIFF, ifr)
    return fd


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Bridge a Linux TAP device to AfterTalk's UDP L2 hub."
    )
    parser.add_argument("--tap", default="tap1", help="Linux TAP interface name (default: tap1)")
    parser.add_argument(
        "--hub-host",
        default="host.docker.internal",
        help="Hostname or IP of AfterTalk l2_hub.py (default: host.docker.internal)",
    )
    parser.add_argument("--hub-port", type=int, required=True, help="UDP port of l2_hub.py")
    args = parser.parse_args()

    hub_ip = socket.gethostbyname(args.hub_host)
    hub_addr = (hub_ip, args.hub_port)

    tap_fd = open_tap(args.tap)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("0.0.0.0", 0))
    sock.setblocking(False)
    sock.sendto(REG_MAGIC, hub_addr)

    sel = selectors.DefaultSelector()
    sel.register(tap_fd, selectors.EVENT_READ, "tap")
    sel.register(sock, selectors.EVENT_READ, "udp")

    stop = False

    def handle_sig(_sig: int, _frame: object) -> None:
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, handle_sig)
    signal.signal(signal.SIGINT, handle_sig)

    last_reg = time.monotonic()
    tx_count = 0
    rx_count = 0
    print(f"tap_udp_bridge: {args.tap} <-> udp://{hub_ip}:{args.hub_port}", flush=True)

    try:
        while not stop:
            now = time.monotonic()
            if now - last_reg >= 30.0:
                try:
                    sock.sendto(REG_MAGIC, hub_addr)
                except OSError:
                    pass
                last_reg = now

            for key, _ in sel.select(timeout=0.5):
                if key.data == "tap":
                    while True:
                        try:
                            frame = os.read(tap_fd, 4096)
                        except BlockingIOError:
                            break
                        if len(frame) >= 14:
                            try:
                                sock.sendto(frame, hub_addr)
                                tx_count += 1
                            except OSError:
                                pass
                else:
                    while True:
                        try:
                            data, _ = sock.recvfrom(4096)
                        except BlockingIOError:
                            break
                        if len(data) >= 14:
                            try:
                                os.write(tap_fd, data)
                                rx_count += 1
                            except OSError:
                                pass
    finally:
        try:
            sock.sendto(BYE_MAGIC, hub_addr)
        except OSError:
            pass
        sel.close()
        sock.close()
        os.close(tap_fd)
        print(f"tap_udp_bridge: stopped (tx={tx_count}, rx={rx_count})", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""A LocalTalk cable with a TashTalk adapter for each path given, as terminal devices.

Speaks the serial protocol of the real adapter (lampmerchant/tashtalk, documentation/protocol.md), so
`aft` can't tell the difference. Stopping the program unplugs every adapter at once.

    tashtalk_cable.py /tmp/adapter-a /tmp/adapter-b
"""

import os
import selectors
import sys
import tty
from typing import List

CMD_TRANSMIT, CMD_NODE_IDS, CMD_FEATURES, CMD_SELF_ID = 1, 2, 3, 4
LAP_ENQ, LAP_ACK = 0x81, 0x82
SELF_ID = b"\x00\xfbTT213"


def fcs(data: bytes) -> bytes:
    """LocalTalk's frame check sequence, CRC-16/X.25 (Inside AppleTalk, 2nd Ed., pp. B-20 to B-22)."""
    crc = 0xFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0x8408 if crc & 1 else 0)
    return (crc ^ 0xFFFF).to_bytes(2, "little")


class Adapter:
    def __init__(self, path: str):
        self.path = path
        self.master, slave = os.openpty()
        tty.setraw(slave)
        self.slave = slave  # Kept open, so the device stays usable between two programs
        os.set_blocking(self.master, False)
        if os.path.islink(path):
            os.unlink(path)
        os.symlink(os.ttyname(slave), path)
        self.input = bytearray()
        self.output = bytearray()
        self.node_ids = bytes(32)

    def answers_for(self, node: int) -> bool:
        return bool(self.node_ids[node >> 3] & (1 << (node & 7)))

    def receive(self, frame: bytes) -> None:
        self.output += frame.replace(b"\x00", b"\x00\xff") + b"\x00\xfd"

    def commands(self) -> List[bytes]:
        """Take the complete commands from the input, and return the frames to transmit."""
        frames = []
        data = self.input
        while data:
            command = data[0]
            if command == CMD_TRANSMIT:
                if len(data) < 4:
                    break
                size = 5  # A control frame: two nodes, a type and the FCS
                if not data[3] & 0x80:
                    if len(data) < 6:
                        break
                    size += (data[4] & 3) << 8 | data[5]
                if len(data) < 1 + size:
                    break
                frames.append(bytes(data[1:1 + size]))
                del data[:1 + size]
            elif command == CMD_NODE_IDS:
                if len(data) < 33:
                    break
                self.node_ids = bytes(data[1:33])
                del data[:33]
            elif command == CMD_FEATURES:
                if len(data) < 2:
                    break
                del data[:2]
            else:
                if command == CMD_SELF_ID:
                    self.output += SELF_ID
                del data[:1]
        return frames


def transmit(frame: bytes, sender: Adapter, adapters: List[Adapter]) -> None:
    if fcs(frame[:-2]) != frame[-2:]:
        print(f"{sender.path} sent a frame with a wrong FCS", flush=True)
        return
    destination, kind = frame[0], frame[2]
    for adapter in adapters:
        if adapter is sender:
            continue
        adapter.receive(frame)
        # The firmware answers for the nodes it was given.
        if kind == LAP_ENQ and adapter.answers_for(destination):
            ack = bytes([destination, destination, LAP_ACK])
            transmit(ack + fcs(ack), adapter, adapters)


def main() -> None:
    adapters = [Adapter(path) for path in sys.argv[1:]]
    selector = selectors.DefaultSelector()
    for adapter in adapters:
        selector.register(adapter.master, selectors.EVENT_READ, adapter)
    print("ready", flush=True)
    while True:
        for key, events in selector.select():
            adapter = key.data
            if events & selectors.EVENT_READ:
                adapter.input += os.read(adapter.master, 65536)
                for frame in adapter.commands():
                    transmit(frame, adapter, adapters)
            if events & selectors.EVENT_WRITE:
                try:
                    del adapter.output[:os.write(adapter.master, adapter.output)]
                except BlockingIOError:
                    pass
        for adapter in adapters:
            wanted = selectors.EVENT_READ | (selectors.EVENT_WRITE if adapter.output else 0)
            selector.modify(adapter.master, wanted, adapter)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Runs classic/chat-probe on emulated Macs from System 6.0.8 to Mac OS 9.0.4, all in one room of `aft`.

Each Mac starts the test program by itself. The programs write numbered messages, check that all messages
of the others arrive once, and report to the room every minute, so the server's log has the result.

    sudo python3 scripts/vm-lab/live_chat_probe.py --aft aft-bin/aft --minutes 65
"""

from __future__ import annotations

import argparse
import binascii
import re
import shutil
import struct
import subprocess
import sys
import time
import traceback
from pathlib import Path
from typing import Dict, List

sys.path.insert(0, str(Path(__file__).resolve().parent))

from live_mac import HFSDisk, Mac, Network, Server, log, macbinary, macbinary_forks, print_screenshots, run  # noqa: E402
from live_snow import SnowMac  # noqa: E402

ROOT = Path("/var/cache/aft-live")
PROBE = Path(__file__).resolve().parents[2] / "classic" / "build" / "ChatProbe.bin"
ROOM = "Test Room"
PEOPLE = {"Ada": "system-6.0.8", "Grace": "system-7.5.5", "Alan": "mac-os-8.1", "Edsger": "mac-os-9.0.4"}
REPORT = re.compile(r"R (\w+) (up=.*)")
MESSAGE = re.compile(r"(\w+): M \1 (\d+) ")


def application(blob: bytes, name: str) -> bytes:
    """The program under another name, which holds its settings."""
    data, resource = macbinary_forks(blob)
    packed = bytearray(macbinary(name, data, resource))
    packed[65:73] = b"APPLATcp"
    struct.pack_into(">H", packed, 124, binascii.crc_hqx(bytes(packed[:124]), 0))
    return bytes(packed)


def reports(server: Server) -> Dict[str, List[Dict[str, int]]]:
    found: Dict[str, List[Dict[str, int]]] = {}
    for name, fields in REPORT.findall(server.text()):
        found.setdefault(name, []).append({key: int(value) for key, value in re.findall(r"(\w+)=(-?\d+)", fields)})
    return found


def problems(server: Server, names: List[str], minutes: int, clean: bool) -> List[str]:
    """Compares what each Mac saw with what the room has in its log. An empty list is a good run."""
    found: List[str] = []
    text = server.text()
    lasts = {name: (reports(server).get(name) or [{}])[-1] for name in names}
    # This protocol has no number for a message, so a Mac that got no answer can only send it again, and it may
    # be there twice. More repeats than failed requests would be a fault of the program or the room.
    failures = sum(last.get("failed", 0) for last in lasts.values())
    for name in names:
        last = lasts[name]
        if not last.get("done"):
            found.append(f"{name} gave no last report")
            continue
        if last["up"] < minutes * 60:
            found.append(f"{name} ended after {last['up']} seconds")
        for count in ("gaps", "stuck", *(("failed",) if clean else ())):
            if last[count]:
                found.append(f"{name}: {count}={last[count]}")
        if not last["shown"]:
            found.append(f"{name}'s window doesn't show the last line")
        if last["repeats"] > failures:
            found.append(f"{name}: repeats={last['repeats']}, with {failures} failed requests")
        # Everything that was in the room before the last report must have arrived, and without a gap, so
        # the last number is enough. Two may still be on their way.
        before = text[:text.rindex(f"R {name} up=")]
        sent = {other: int(number) for other, number in MESSAGE.findall(before)}
        for other in names:
            if other not in sent:
                found.append(f"{other} never wrote before {name} ended")
            elif last.get(f"last_{other}", 0) < sent[other] - 2:
                found.append(f"{name} saw {last.get(f'last_{other}')} of {other}'s {sent[other]} messages")
    return found


def drop_packets(network: Network, percent: int) -> None:
    """Lose some of the packets that cross the bridge."""
    table = f"{network.prefix}loss"
    run(["nft", "add", "table", "bridge", table])
    run(["nft", "add", "chain", "bridge", table, "forward", "{ type filter hook forward priority 0 ; }"])
    run(["nft", "add", "rule", "bridge", table, "forward", "meta", "obrname", network.bridge,
         "numgen", "random", "mod", "100", "<", str(percent), "drop"])
    log(f"The network now loses {percent}% of the packets")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aft", type=Path, required=True)
    parser.add_argument("--probe", type=Path, default=PROBE, help="the test program as MacBinary")
    parser.add_argument("--minutes", type=int, default=10)
    parser.add_argument("--interval", type=int, default=5, help="seconds between two messages of each Mac")
    parser.add_argument("--loss", type=int, default=0, help="percentage of packets to lose")
    parser.add_argument("--unplug", type=int, default=0, help="seconds to unplug each Mac's network cable for, half way")
    parser.add_argument("--without-multifinder", action="store_true", help="on System 6, run the program alone")
    parser.add_argument("--print-screenshots", action="store_true", help="also write screenshots to the log as base64")
    parser.add_argument("people", nargs="*", help=f"default: {' '.join(PEOPLE)}")
    args = parser.parse_args()
    names = args.people or list(PEOPLE)
    blob = args.probe.read_bytes()
    shots, work = ROOT / "shots" / "probe", ROOT / "work" / "probe"
    shutil.rmtree(shots, ignore_errors=True)
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    ok = True
    macs: Dict[str, Mac] = {}
    with Network("aftp") as network:
        room = Server("chat room", [str(args.aft.resolve()), "--log-level", "debug", "chat", "serve", "--name", ROOM,
                                    "--interface", network.add_host_port("ch")], work / "room.log")
        packets = work / "packets.txt"
        sniffer = subprocess.Popen(["tcpdump", "-lennt", "-i", network.bridge, "-c", "20000"],
                                   stdout=packets.open("w"), stderr=subprocess.DEVNULL)
        try:
            room.wait_for("is open", 30)
            for index, name in enumerate(names):
                kind = SnowMac if PEOPLE[name] == "system-6.0.8" else Mac
                mac = kind(PEOPLE[name], network, work, ROOT / "assets", shots, 60 + index)
                macs[name] = mac
                mac.prepare()
                program = f"{name} {args.minutes} {args.interval}"
                packed = work / "program.bin"
                packed.write_bytes(application(blob, program))
                with HFSDisk(mac.disk) as disk:
                    if isinstance(mac, SnowMac):
                        log(disk.listing(":System Folder:"))
                        disk.add_macbinary(":System Folder:", packed)
                    else:
                        disk.add_macbinary(":System Folder:Startup Items:", packed)
                if isinstance(mac, SnowMac):
                    mac.start_program(program, multifinder=not args.without_multifinder)
                mac.boot()
            late = time.monotonic() + 240
            for name in names:
                try:
                    room.wait_for(f"{name} joined", max(5, late - time.monotonic()))
                except Exception as error:  # Look at the others all the same
                    log(f"{name}: {error}")
                    ok = False
                macs[name].screenshot("joined")
            if args.loss:
                drop_packets(network, args.loss)
            started = time.monotonic()
            unplugged = not args.unplug
            # The clock of an emulated Mac can be a few percent slow.
            while time.monotonic() - started < args.minutes * 66 + 60:
                time.sleep(30)
                room.assert_alive()
                if not unplugged and time.monotonic() - started > args.minutes * 30:
                    unplugged = True
                    for mac in macs.values():
                        mac.set_cable(False)
                    time.sleep(args.unplug)
                    for mac in macs.values():
                        mac.set_cable(True)
                if int(time.monotonic() - started) % 600 < 30:
                    for name, found in reports(room).items():
                        log(f"{name}: {found[-1]}")
                    for mac in macs.values():
                        mac.screenshot("later")
                # "left" in the log doesn't mean that a Mac is done: it also leaves while its cable is out.
                if all((reports(room).get(name) or [{}])[-1].get("done") for name in names):
                    time.sleep(10)
                    break
            for name, mac in macs.items():
                mac.screenshot("end")
        except Exception:
            ok = False
            log(traceback.format_exc())
            for mac in macs.values():
                try:
                    mac.screenshot("failure")
                except Exception as error:
                    log(f"No screenshot: {error}")
        finally:
            for mac in macs.values():
                mac.stop()
            room.stop()
            sniffer.terminate()
            subprocess.run(["nft", "delete", "table", "bridge", f"{network.prefix}loss"], stderr=subprocess.DEVNULL)
    for name, mac in macs.items():
        for path in sorted(mac.dir.glob("*.log")):
            print(f"--- {name} {path.name}\n" + "\n".join([line for line in path.read_text(errors="replace").splitlines() if "Bus error" not in line and "keysym" not in line][-60:]))
        try:
            with HFSDisk(mac.disk) as disk:
                folder = ":System Folder:" if isinstance(mac, SnowMac) else ":System Folder:Startup Items:"
                text = disk.read_file(folder + "Probe Log")[0].decode("mac_roman").split("\r")
                print(f"--- {name}'s own log, {len(text)} lines, without the messages")
                print("\n".join([line for line in text if not line.startswith("M ")][:60]))
        except Exception as error:
            print(f"--- {name}'s own log: {error}")
    print("--- The first packets of each sender")
    shown: Dict[str, int] = {}
    for line in packets.read_text(errors="replace").splitlines():
        sender = line.split(" ", 1)[0]
        shown[sender] = shown.get(sender, 0) + 1
        if shown[sender] <= 25:
            print(line[:300])
    print(shown)
    print("--- The last lines of the room\n" + "\n".join(room.text().splitlines()[-25:]))
    print("RESULTS")
    for name in names:
        found = reports(room).get(name)
        print(f"{name} ({PEOPLE[name]}): {found[-1] if found else 'no report'}")
    for problem in problems(room, names, args.minutes, not (args.loss or args.unplug)):
        print(f"PROBLEM {problem}")
        ok = False
    if args.print_screenshots:
        print_screenshots(sorted(shots.glob("*.png")))
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

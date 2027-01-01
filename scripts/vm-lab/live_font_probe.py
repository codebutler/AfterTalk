#!/usr/bin/env python3
"""An experiment: runs classic/font-probe on one emulated Mac and prints its log and screenshots."""
import binascii, shutil, struct, sys, time, traceback
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_mac import HFSDisk, Mac, Network, log, print_screenshots
from live_snow import SnowMac

ROOT, NAME, STARTUP = Path("/var/cache/aft-live"), "Font Probe", ":System Folder:Startup Items:"
machine, seconds = sys.argv[1], int(sys.argv[2])
blob = bytearray(Path("classic/build/FontProbe.bin").read_bytes())
blob[1:65] = bytes([len(NAME)]) + NAME.encode().ljust(63, b"\0")
struct.pack_into(">H", blob, 124, binascii.crc_hqx(bytes(blob[:124]), 0))
shots, work = ROOT / "shots" / "font", ROOT / "work" / "font"
shutil.rmtree(shots, ignore_errors=True)
work.mkdir(parents=True, exist_ok=True)
program = work / "program.bin"
program.write_bytes(blob)
seen, kept = set(), []
with Network("aftf") as network:
    mac = (SnowMac if machine == "system-6.0.8" else Mac)(machine, network, work, ROOT / "assets", shots, 80)
    try:
        mac.prepare()
        with HFSDisk(mac.disk) as disk:
            if isinstance(mac, SnowMac):
                disk.add_macbinary(":System Folder:", program)
            else:
                disk.empty(STARTUP)
                disk.add_macbinary(STARTUP, program)
        if isinstance(mac, SnowMac):
            mac.start_program(NAME)
        mac.boot()
        start, last = time.monotonic(), None
        while time.monotonic() - start < seconds:
            time.sleep(2)
            look = binascii.crc32(mac.pixels())
            if look == last and look not in seen:  # Stands still, and is new
                seen.add(look)
                kept.append(mac.screenshot("look"))
            last = look
    except Exception:
        log(traceback.format_exc())
    finally:
        mac.stop()
    with HFSDisk(mac.disk) as disk:
        for place in (":System Folder:", STARTUP, ":"):
            try:
                print(f"--- {place}\n" + disk.read_file(place + "Font Log")[0].decode("mac_roman").replace("\r", "\n"))
            except Exception as error:
                print(place, error)
print_screenshots(kept[-14:])

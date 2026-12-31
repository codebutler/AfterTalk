"""Temporary: finds out how StyleWriter drivers on the test Macs work. Prints facts, never Apple's code."""
import shutil, struct, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_mac import HFSDisk, fetch_asset, load_machine

CACHE = Path("/var/cache/aft-live/assets")
WORDS = ("style", "printer", "print", "colorsync", "sw ", "monitor")


def resources(fork: bytes):
    """Yield (type, id, name, data) of a resource fork (More Macintosh Toolbox, ch. 1)."""
    if len(fork) < 16:
        return
    data, rmap, _, _ = struct.unpack_from(">IIII", fork)
    types, names = struct.unpack_from(">HH", fork, rmap + 24)
    base = rmap + types
    for t in range((struct.unpack_from(">H", fork, base)[0] + 1) & 0xFFFF):
        kind, count, refs = struct.unpack_from(">4sHH", fork, base + 2 + 8 * t)
        for r in range(count + 1):
            rid, name, attrs = struct.unpack_from(">hhI", fork, base + refs + 12 * r)
            at = data + (attrs & 0xFFFFFF)
            size = struct.unpack_from(">I", fork, at)[0]
            label = ""
            if name != -1:
                p = rmap + names + (name & 0xFFFF)
                label = fork[p + 1:p + 1 + fork[p]].decode("mac_roman")
            yield kind.decode("mac_roman"), rid, label, fork[at + 4:at + 4 + size]


def disks():
    for machine in ("system-7.5.5", "mac-os-8.1", "mac-os-9.0.4"):
        spec = load_machine(machine)
        image = Path(f"/tmp/{machine}/disk.dsk")
        image.parent.mkdir(exist_ok=True)
        shutil.copyfile(fetch_asset(spec["assetBaseUrl"], spec["assets"]["disk"], CACHE), image)
        try:
            disk = HFSDisk(image).__enter__()
        except Exception as error:
            print(f"== {machine}: {error}")
            continue
        print(f"== {machine}")
        for folder in (":System Folder:Extensions:", ":System Folder:Control Panels:", ":System Folder:"):
            for line in disk.listing(folder).splitlines():
                print(folder[1:], line)
        for folder in (":System Folder:Extensions:",):
            for name in disk._run("hls", "-1aF", folder).decode("mac_roman").splitlines():
                name = name.rstrip("*")
                if name.endswith(":") or not any(w in name.lower() for w in WORDS):
                    continue
                try:
                    data, fork = disk.read_file(folder + name)
                    items = list(resources(fork))
                except Exception as error:
                    print(name, error)
                    continue
                print(f"-- {name}: data {len(data)}, resources {len(fork)}")
                kinds = {}
                for kind, rid, label, body in items:
                    kinds.setdefault(kind, []).append(f"{rid}{'=' + label if label else ''}:{len(body)}")
                if "tyle" in name or "SW" in name or "Share" in name:
                    for kind, entries in kinds.items():
                        print("   ", kind, " ".join(entries)[:1500])


{"disks": disks}[sys.argv[1]]()

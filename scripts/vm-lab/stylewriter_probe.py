"""Temporary: finds out how StyleWriter drivers on the test Macs work. Prints facts, never Apple's code."""
import shutil, struct, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_mac import HFSDisk, fetch_asset, load_machine, log, print_screenshots, run
import live_tests as lt
import time
import base64, copy, signal, subprocess, zlib
from live_mac import Mac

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



def printable(body):
    return "".join(chr(b) if 32 <= b < 127 else "." for b in body)


def facts():
    """The driver's names, stream types and settings; small tables only."""
    spec = load_machine("system-7.5.5")
    image = Path("/tmp/facts/disk.dsk")
    image.parent.mkdir(exist_ok=True)
    shutil.copyfile(fetch_asset(spec["assetBaseUrl"], spec["assets"]["disk"], CACHE), image)
    with HFSDisk(image) as disk:
        fork = disk.read_file(":System Folder:Extensions:StyleWriter II")[1]
        share = disk.read_file(":System Folder:Extensions:Printer Share")[1]
        print(disk.listing(":"))
        print(disk.listing(":Desktop Folder:"))
        for name in ("SimpleText", "TeachText"):
            print(name, disk.find(":", name))
    for kind, rid, label, body in resources(fork):
        if kind == "DLOG":
            print("DLOG", rid, "rect", struct.unpack_from(">4h", body), "items", struct.unpack_from(">h", body, 18))
        if kind == "DITL":  # Macintosh Toolbox Essentials, 6-153
            at = 2
            for n in range(struct.unpack_from(">h", body)[0] + 1):
                rect, what, size = struct.unpack_from(">4h", body, at + 4), body[at + 12] & 127, body[at + 13]
                print("DITL", rid, n + 1, rect, what, printable(body[at + 14:at + 14 + size]))
                at += 14 + size + (size & 1)


SETUP = (369, 301)


def in_lab(name, work):
    lab = lt.Lab(name, lt.SYSTEM_755, 0, Path("aft-bin/aft").resolve(), lt.ROOT / "work", lt.ROOT / "assets", lt.ROOT / "shots")
    try:
        with lab:
            work(lab)
    finally:
        print_screenshots(sorted((lt.ROOT / "shots").rglob("*.png")))



def pict(*ops, right=576, bottom=720):
    """A version 2 picture (Imaging With QuickDraw, appendix A) with the 512-byte file header."""
    frame = struct.pack(">4h", 0, 0, bottom, right)
    body = frame + bytes.fromhex("001102ff0c00fffe000000480000004800 00".replace(" ", "")) + frame + bytes(4)
    body += bytes.fromhex("0001000a") + frame
    for op in ops:
        body += op + bytes(len(op) & 1)
    body += b"\0\xff"
    return bytes(512) + struct.pack(">H", (len(body) + 2) & 0xFFFF) + body


def rect(op, top, left, bottom, right):
    return struct.pack(">H4h", op, top, left, bottom, right)


def text(font, size, v, h, words):
    return (struct.pack(">HH", 3, font) + struct.pack(">HH", 0x0D, size)
            + struct.pack(">HhhB", 0x28, v, h, len(words)) + words)


def pack(row):
    out = b"".join(bytes([len(row[i:i + 128]) - 1]) + row[i:i + 128] for i in range(0, len(row), 128))
    return (struct.pack(">H", len(out)) if len(row) > 250 else bytes([len(out)])) + out


def bits(rows, width, dst):
    row_bytes = len(rows[0])
    bounds = struct.pack(">4h", 0, 0, len(rows), width)
    return struct.pack(">HH", 0x98, row_bytes) + bounds * 2 + struct.pack(">4hh", *dst, 0) + b"".join(map(pack, rows))


def pixels(rows, width, dst, colours):
    bounds = struct.pack(">4h", 0, 0, len(rows), width)
    head = struct.pack(">HH", 0x98, 0x8000 | len(rows[0])) + bounds
    head += struct.pack(">hhIIIhhhhIII", 0, 0, 0, 72 << 16, 72 << 16, 0, 8, 1, 8, 0, 0, 0)
    table = struct.pack(">IHH", 0, 0, len(colours) - 1)
    for i, (r, g, b) in enumerate(colours):
        table += struct.pack(">HHHH", i, r * 257, g * 257, b * 257)
    return head + table + bounds + struct.pack(">4hh", *dst, 0) + b"".join(map(pack, rows))


def documents():
    diagonal = [(1 << (63 - y) | 1 << 63 | 1).to_bytes(8, "big") for y in range(64)]
    ramp = [bytes(x // 8 for x in range(64)) for _ in range(32)]
    greys = [(i * 36, i * 36, i * 36) for i in range(8)]
    return {
        "aShapes": pict(rect(0x30, 100, 50, 140, 150), rect(0x31, 200, 50, 240, 150), rect(0x50, 300, 50, 340, 150),
                        struct.pack(">H4h", 0x20, 400, 50, 440, 150)),
        "bWords": pict(text(3, 12, 100, 50, b"Hello StyleWriter"), text(20, 24, 200, 50, b"Second line")),
        "cBits": pict(bits(diagonal, 64, (100, 50, 164, 114))),
        "dGreys": pict(pixels(ramp, 64, (100, 50, 132, 114), greys)),
    }


def desktop_file(name, kind, creator, data):
    blob = bytearray(lt.macbinary(name, data, b""))
    blob[65:73] = kind + creator
    struct.pack_into(">H", blob, 124, __import__("binascii").crc_hqx(bytes(blob[:124]), 0))
    return bytes(blob)


def streams(capture):
    """Reassemble ADSP (Inside AppleTalk, ch. 12) from a capture: {(source, connection): bytes}."""
    found, at = {}, 24
    while at + 16 <= len(capture):
        size = struct.unpack_from("<I", capture, at + 8)[0]
        frame, at = capture[at + 16:at + 16 + size], at + 16 + size
        if frame[14:22] != bytes.fromhex("aaaa03080007809b") or len(frame) < 35:
            continue
        ddp = frame[22:]
        length = struct.unpack_from(">H", ddp)[0] & 0x3FF
        ddp = ddp[:length]
        if ddp[12] != 7:
            continue
        connection, first = struct.unpack_from(">HI", ddp, 13)
        if ddp[25] & 0x80 or ddp[25] & 0x10:
            print(f"adsp control {ddp[25]:02x} {ddp[6:12].hex()} conn {connection:04x} seq {first:x} {ddp[26:].hex()}") if ddp[25] & 15 else None
            continue
        if len(ddp) > 26:
            found.setdefault((ddp[6:8].hex(), ddp[9], ddp[11], connection), {})[first] = ddp[26:]
    whole = {}
    for key, parts in found.items():
        data, expected = b"", min(parts)
        for first in sorted(parts):
            if first < expected:
                parts[first] = parts[first][expected - first:]
            elif first > expected:
                print("GAP", key, expected, first)
            data += parts[first]
            expected = max(expected, first + len(parts[first]))
        whole[key] = data
    return whole


FONTS = (b"sfnt", b"NFNT", b"FONT", b"FOND")


def show(capture):
    for key, data in streams(capture).items():
        print("STREAM", key, len(data), "bytes")
        at = 0
        while at + 10 <= len(data):
            op, _, tx, size = struct.unpack_from(">BBII", data, at)
            head = 12 if op & 1 else 10
            body = data[at + head:at + head + size]
            note = f"error {struct.unpack_from('>h', data, at + 10)[0]}" if op & 1 else ""
            if op > 0x17:
                print("  not a message at", at, data[at:at + 64].hex())
                break
            if op == 0x16 and body[4:8] in FONTS:
                print(f"  {op:02x} tx {tx} len {size} font {body[4:8]} {body[:16].hex()}")
            elif size > 300:
                print(f"  {op:02x} tx {tx} len {size} {note} {body[:32].hex()}")
                print(f"@@DATA {op:02x}-{tx} {base64.b64encode(zlib.compress(body)).decode()}")
            else:
                print(f"  {op:02x} tx {tx} len {size} {note} {body.hex()}  {printable(body)}")
            at += head + size


def choose_stylewriter(lab):
    lab.open_chooser()
    lab.mac.type("style")
    time.sleep(6)


def share():
    def work(lab):
        host = lab.mac
        client = copy.copy(lab)
        client.mac = Mac("system-7.5.5", lab.network, lab.dir / "client", lt.ROOT / "assets", lab.shots / "client", 90)
        client.mac.prepare()
        with HFSDisk(client.mac.disk) as disk:
            for name, data in documents().items():
                local = client.mac.dir / "document"
                local.write_bytes(desktop_file(name, b"PICT", b"ttxt", data))
                disk.add_macbinary(":Desktop Folder:", local)
        try:
            lab.boot()
            tap = (host.dir / "tap").read_text().strip()
            pcap = lab.dir / "wire.pcap"
            tcpdump = subprocess.Popen(["tcpdump", "-i", tap, "-s0", "-U", "-w", str(pcap)])
            choose_stylewriter(lab)
            host.click(400, 112)
            time.sleep(1)
            host.click(*SETUP)
            time.sleep(4)
            host.click(167, 90)  # Share this Printer
            time.sleep(1)
            host.screenshot("share-checked")
            host.key("Return")
            time.sleep(5)
            host.screenshot("shared")
            host.click(*lab.at.chooser_close)
            time.sleep(4)
            host.screenshot("chooser-closed")
            host.key("Return")
            time.sleep(3)
            port = lab.network.add_host_port("li")
            for args in (["talk", "discover", "--interface", port, "--type", "="], ["print", "--interface", port, "list"]):
                out = subprocess.run([str(lab.aft), *args], capture_output=True, text=True, timeout=60)
                print("aft", args, out.returncode, out.stdout[-3000:], out.stderr[-1500:])

            mac = client.mac
            mac.boot()
            for wait in range(6):
                time.sleep(12)
                mac.screenshot(f"client-start-{wait}")
                if mac.shows(*lab.at.ready_pixel, lt.STICKY_YELLOW):
                    break
                if wait > 1:
                    mac.key("Return")
            time.sleep(4)
            choose_stylewriter(client)
            mac.screenshot("printers")
            mac.click(420, 144)  # The third row, below the two serial ports
            time.sleep(3)
            mac.screenshot("printer-picked")
            mac.click(*lab.at.chooser_close)
            time.sleep(4)
            mac.screenshot("closed")
            mac.key("Return")
            time.sleep(2)
            for name in documents():
                log(f"Printing {name}")
                mark = pcap.stat().st_size
                mac.click(400, 400)
                mac.type(name[:4])
                time.sleep(1)
                mac.key("alt+o")
                time.sleep(6)
                mac.screenshot(f"{name}-open")
                mac.key("alt+p")
                time.sleep(4)
                mac.screenshot(f"{name}-dialog")
                mac.key("Return")
                time.sleep(20)
                mac.screenshot(f"{name}-printed")
                host.screenshot(f"host-{name}")
                log(f"{pcap.stat().st_size - mark} bytes on the wire")
                mac.key("alt+q")
                time.sleep(3)
            tcpdump.send_signal(signal.SIGINT)
            tcpdump.wait()
            show(pcap.read_bytes())
        finally:
            client.mac.stop()
    in_lab("share", work)


{"disks": disks, "facts": facts, "share": share}[sys.argv[1]]()

"""Temporary: finds out how StyleWriter drivers on the test Macs work. Prints facts, never Apple's code."""
import shutil, struct, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_mac import HFSDisk, fetch_asset, load_machine, log, print_screenshots, run
import live_tests as lt
import time
import base64, collections, copy, os, pty, random, re, signal, subprocess, threading, tty, zlib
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



SHARED = "Shared Printer:StyleWriterII"


def share_printer(lab):
    host = lab.mac
    choose_stylewriter(lab)
    host.click(400, 112)
    time.sleep(1)
    host.click(*SETUP)
    time.sleep(4)
    host.click(167, 90)  # Share this Printer
    time.sleep(1)
    host.key("Return")
    time.sleep(5)
    host.click(*lab.at.chooser_close)
    time.sleep(4)
    host.key("Return")
    time.sleep(3)


def aft(lab, *args, timeout=120):
    out = subprocess.run([str(lab.aft), *map(str, args)], capture_output=True, text=True, timeout=timeout)
    print("aft", *args, "->", out.returncode, out.stdout[-2500:], out.stderr[-1500:])
    return out


def photo(path, width=600, height=400):
    """Color bars over a gray ramp."""
    rows = bytearray()
    bars = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0), (255, 0, 255), (0, 255, 255), (0, 0, 0), (255, 255, 255)]
    for y in range(height):
        for x in range(width):
            rows += bytes(bars[x * 8 // width]) if y < height // 2 else bytes([x * 255 // width] * 3)
    path.write_bytes(b"P6\n%d %d\n255\n" % (width, height) + rows)


def samples(folder):
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "Letter.txt").write_text("Hello from AfterTalk\n\n" + "\n".join(f"Line {n} of a letter. " + "word " * 25 for n in range(1, 70)))
    photo(folder / "Photo.ppm")
    return folder / "Letter.txt", folder / "Photo.ppm"


def jobs(lab, folder):
    """What `aft` makes of the samples: sent to its own printer, which saves them."""
    saved = folder / "saved"
    port, sender = lab.network.add_host_port("sv"), lab.network.add_host_port("se")
    server = lt.Server("own printer", [str(lab.aft), "--log-level", "debug", "print", "--interface", port, "serve", "--type",
                       "stylewriter", "--name", "AfterTalk SW", "--output-dir", str(saved)], lab.dir / "own.log")
    lab.servers.append(server)
    server.wait_for("Press Ctrl+C", 30)
    letter, picture = samples(folder)
    found = []
    aft(lab, "print", "--interface", sender, "list")
    for args in ([letter], [picture], [picture, "--color"]):
        aft(lab, "print", "--interface", sender, "send", *args, "-p", "AfterTalk SW")
        time.sleep(1)
        new = [f for f in saved.rglob("*") if f.is_file() and f not in found]
        print("saved", [(f.name, f.stat().st_size) for f in new])
        found += new
    return server, saved, found


def pages(blob):
    end, found = struct.unpack_from(">I", blob, 2)[0], []
    while end > 0x84:
        start = struct.unpack_from(">I", blob, end - 4)[0]
        found.insert(0, blob[start + 4:end - 4])
        end = start
    return found


def to_mac():
    """`aft` prints to a Mac that shares its StyleWriter."""
    def work(lab):
        host = lab.mac
        _, _, saved = jobs(lab, lab.dir / "samples")
        lab.boot()
        tap = (host.dir / "tap").read_text().strip()
        pcap = lab.dir / "wire.pcap"
        tcpdump = subprocess.Popen(["tcpdump", "-i", tap, "-s0", "-U", "-w", str(pcap)])
        share_printer(lab)
        host.screenshot("shared")
        port = lab.network.add_host_port("li")
        letter, picture = samples(lab.dir / "samples")
        aft(lab, "print", "--interface", port, "list")
        aft(lab, "print", "--interface", port, "status", SHARED)
        blob = saved[0].read_bytes()
        size = struct.unpack_from(">I", blob, 2)[0]
        bare = lab.dir / "Bare.swraw"
        bare.write_bytes(blob[:size])
        for name, args in (("letter", [letter]), ("gray", [picture]), ("color", [picture, "--color"]), ("no-resources", [bare])):
            aft(lab, "print", "--interface", port, "send", *args, "-p", SHARED)
            for n in range(4):
                time.sleep(8)
                host.screenshot(f"{name}-{n}")
        # The spool folder and PrintMonitor's own window
        host.key("Return")
        time.sleep(10)
        host.screenshot("after-return")
        tcpdump.send_signal(signal.SIGINT)
        tcpdump.wait()
        show(pcap.read_bytes())
    in_lab("to-mac", work)


def from_mac():
    """A Mac opens the pages that `aft` makes, and prints to `aft`."""
    def work(lab):
        mac = lab.mac
        server, saved, found = jobs(lab, lab.dir / "samples")
        drawings = {}
        for letter, file in zip("abc", found):
            for number, page in enumerate(pages(file.read_bytes())[:2]):
                drawings[f"{letter}{number}page"] = bytes(512) + page
        mac.prepare()
        with HFSDisk(mac.disk) as disk:
            for name, data in {**drawings, "wWords": documents()["bWords"]}.items():
                local = mac.dir / "document"
                local.write_bytes(desktop_file(name, b"PICT", b"ttxt", data))
                disk.add_macbinary(":Desktop Folder:", local)
        lab.boot()
        for name in drawings:
            mac.click(400, 400)
            mac.type(name)
            time.sleep(1)
            mac.key("alt+o")
            time.sleep(10)
            mac.screenshot(f"open-{name}")
            mac.key("alt+q")
            time.sleep(3)
        choose_stylewriter(lab)
        mac.screenshot("printers")
        mac.click(420, 144)
        time.sleep(4)
        mac.screenshot("picked")
        mac.click(*lab.at.chooser_close)
        time.sleep(4)
        mac.screenshot("closed")
        mac.key("Return")
        time.sleep(2)
        mac.click(400, 400)
        mac.type("wWords")
        time.sleep(1)
        mac.key("alt+o")
        time.sleep(6)
        mac.key("alt+p")
        time.sleep(5)
        mac.screenshot("dialog")
        mac.key("Return")
        time.sleep(25)
        mac.screenshot("printed")
        new = [f for f in saved.rglob("*") if f.is_file() and f not in found]
        print("saved from the Mac", [(f.name, f.stat().st_size) for f in new])
        for f in new:
            blob = f.read_bytes()
            print(blob[:16].hex(), "pages", len(pages(blob)))
        print(server.text()[-6000:])
    in_lab("from-mac", work)



SHAPES = base64.b64decode("AAEAAAFQAAAAAAACAAwAAABIAEgAAAAAAvACQP/t/+8DBAJSZAIFKAP8AQAAAAFoAWgAAAAADrALQAABAQAAZAABAAAAAQAAAAAAAScPAAEAAQDYAjoAAAAAAAAAAEAAAAAAAAAAAAAAAP+d/6cPFAuaAAgAAAAAAAEAAAAAAAAAAAAAAAAAAAAoAAAAAALwAkAAEQL/DAD/////AAAAAAAAAAACQAAAAvAAAAAAAAAAoQDUAAIAAAABAAoAAAAAAtACQAAwAGQAMgCMAJYAMQDIADIA8ACWAFABLAAyAVQAlgAiAZAAMmQoAP8AAACEAAAAAAAoAAAAAALwAkAAEQL/DAD/////AAAAAAAAAAACQAAAAvAAAAAAAAAAoQDUAAIAAAAwAGT98gCM/lYAMQDI/fIA8P5WAFABLP3yAVT+VgAiAZD98mQoAP8AAADw")


def field(text, size):
    raw = text.encode("mac_roman")
    return (bytes([len(raw)]) + raw).ljust(size, b"\0")


def make_fork(types):
    data, refs, table = b"", b"", struct.pack(">H", len(types) - 1)
    for kind, items in types:
        table += struct.pack(">4sHH", kind, len(items) - 1, 2 + 8 * len(types) + len(refs))
        for rid, body in items:
            refs += struct.pack(">hhII", rid, -1, len(data), 0)
            data += struct.pack(">I", len(body)) + body
    size = 28 + len(table) + len(refs)
    head = struct.pack(">IIII", 256, 256 + len(data), len(data), size)
    return head.ljust(256, b"\0") + data + head + bytes(8) + struct.pack(">HH", 28, size) + table + refs


def variant():
    kind = sys.argv[2]
    client = ("User5777", "Printer Share\u2026") if kind in ("control", "client") else ("", "Printer Share")
    psel = b"\xff\xff" + b"".join(field(n, 34) for n in ("User", "Shared Printer", "StyleWriterII", "*", "", client[0], client[1], "*"))
    types = [(b"STR ", [(-8189, field("aShapes", 80)), (-7998, field("User", 32))])]
    if kind in ("control", "icon"):
        types.append((b"ics#", [(131, b"\xff" * 64)]))
    types += [(b"PREC", [(124, field("StyleWriter II", 15)), (-6900, SHAPES[12:132]),
                        (126, struct.pack(">4H", 1, 0, 2, 1) + b"IJR2" + field("PrintMonitor", 13))]), (b"PSEL", [(-8191, psel)])]

    def work(lab):
        host = lab.mac
        lab.boot()
        share_printer(lab)
        port = lab.network.add_host_port("li")
        job = lab.dir / "Job.swraw"
        if kind == "own":
            aft(lab, "print", "--interface", port, "send", samples(lab.dir / "samples")[0], "-p", SHARED)
        else:
            job.write_bytes(SHAPES + make_fork(types))
            aft(lab, "print", "--interface", port, "send", job, "-p", SHARED)
        for n in range(6):
            time.sleep(15)
            host.screenshot(f"wait-{n}")
        host.stop()
        with HFSDisk(host.disk) as disk:
            for name in disk._run("hls", "-1aF", ":System Folder:").decode("mac_roman").splitlines():
                if "rint" in name or "pool" in name:
                    print("folder", name)
                    if name.endswith(":"):
                        print(disk.listing(":System Folder:" + name))
    in_lab("variant-" + kind, work)


def color():
    """Prints from a Color StyleWriter driver of the 9.0.4 disk to `aft`, and opens its Setup."""
    name = sys.argv[2]

    def work(lab):
        host = lab.mac
        spec = load_machine("mac-os-9.0.4")
        image = lab.dir / "nine" / "disk.dsk"
        image.parent.mkdir()
        shutil.copyfile(fetch_asset(spec["assetBaseUrl"], spec["assets"]["disk"], lt.ROOT / "assets"), image)
        local = image.parent / "driver"
        with HFSDisk(image) as disk:
            path = disk.find(":", name)
            print("driver", path)
            disk.save_macbinary(path, local)
            fork = disk.read_file(path)[1]
        image.unlink()
        for kind, rid, label, body in resources(fork):
            if kind in ("STR ", "PREC", "vers") and len(body) < 300:
                print(kind, rid, label, body[:80].hex(), printable(body[:80]))
            if kind == "DITL":  # Macintosh Toolbox Essentials, 6-153
                at = 2
                for n in range(struct.unpack_from(">h", body)[0] + 1):
                    rect, what, size = struct.unpack_from(">4h", body, at + 4), body[at + 12] & 127, body[at + 13]
                    print("DITL", rid, n + 1, rect, what, printable(body[at + 14:at + 14 + size]))
                    at += 14 + size + (size & 1)
        with HFSDisk(host.disk) as disk:
            disk.add_macbinary(":System Folder:Extensions:", local)
            for n, d in documents().items():
                doc = lab.dir / "document"
                doc.write_bytes(desktop_file(n, b"PICT", b"ttxt", d))
                disk.add_macbinary(":Desktop Folder:", doc)
        lab.boot()
        tap = (host.dir / "tap").read_text().strip()
        pcap = lab.dir / "wire.pcap"
        td = subprocess.Popen(["tcpdump", "-i", tap, "-s0", "-U", "-w", str(pcap)], stderr=subprocess.DEVNULL)
        server = lt.Server("own printer", [str(lab.aft), "--log-level", "debug", "print", "--interface", lab.network.add_host_port("sv"),
                           "serve", "--type", "stylewriter", "--name", "AfterTalk SW", "--output-dir", str(lab.dir / "saved")], lab.dir / "own.log")
        lab.servers.append(server)
        server.wait_for("Press Ctrl+C", 30)
        try:
            lab.open_chooser()
            host.type(name.lower()[:9] if " SW " in name else "csw")
            time.sleep(8)
            host.screenshot("chosen")
            host.click(*SETUP)
            time.sleep(4)
            host.screenshot("setup")
            host.key("Return")
            time.sleep(3)
            host.click(420, 144)  # The third row, below the two serial ports
            time.sleep(4)
            host.screenshot("picked")
            host.click(*lab.at.chooser_close)
            time.sleep(4)
            host.screenshot("closed")
            host.key("Return")
            time.sleep(2)
            for doc in list(documents())[:3]:
                host.click(400, 400)
                host.type(doc[:4])
                time.sleep(1)
                host.key("alt+o")
                time.sleep(6)
                host.key("alt+p")
                time.sleep(5)
                host.screenshot(f"{doc}-dialog")
                host.key("Return")
                time.sleep(25)
                host.screenshot(f"{doc}-printed")
                host.key("alt+q")
                time.sleep(3)
        finally:
            td.terminate()
            td.wait()
        for f in sorted((lab.dir / "saved").rglob("*")):
            if f.is_file():
                print("saved", f, f.stat().st_size)
        show(pcap.read_bytes())
    in_lab("color-" + name.replace(" ", ""), work)


def add_driver(lab, name, macs):
    spec = load_machine("mac-os-9.0.4")
    image = lab.dir / "nine" / "disk.dsk"
    image.parent.mkdir()
    shutil.copyfile(fetch_asset(spec["assetBaseUrl"], spec["assets"]["disk"], lt.ROOT / "assets"), image)
    local = image.parent / "driver"
    with HFSDisk(image) as disk:
        disk.save_macbinary(disk.find(":", name), local)
    image.unlink()
    for mac in macs:
        with HFSDisk(mac.disk) as disk:
            disk.add_macbinary(":System Folder:Extensions:", local)


def share_color(lab, name):
    host = lab.mac
    lab.open_chooser()
    host.type("color sw " + name.split()[-1][0].lower())
    time.sleep(6)
    host.click(400, 112)
    time.sleep(1)
    host.click(*SETUP)
    time.sleep(4)
    host.click(167, 92)
    time.sleep(1)
    host.key("Return")
    time.sleep(6)
    host.click(*lab.at.chooser_close)
    time.sleep(4)
    host.key("Return")
    time.sleep(2)


def pair():
    """One Mac shares with a Color StyleWriter driver of the 9.0.4 disk, another prints to it, and then `aft`."""
    name = sys.argv[2]
    key = "color sw " + name.split()[-1][0].lower()

    def work(lab):
        host = lab.mac
        spec = load_machine("mac-os-9.0.4")
        image = lab.dir / "nine" / "disk.dsk"
        image.parent.mkdir()
        shutil.copyfile(fetch_asset(spec["assetBaseUrl"], spec["assets"]["disk"], lt.ROOT / "assets"), image)
        local = image.parent / "driver"
        with HFSDisk(image) as disk:
            disk.save_macbinary(disk.find(":", name), local)
        image.unlink()
        client = copy.copy(lab)
        client.mac = Mac("system-7.5.5", lab.network, lab.dir / "client", lt.ROOT / "assets", lab.shots / "client", 90)
        client.mac.prepare()
        for mac in (host, client.mac):
            with HFSDisk(mac.disk) as disk:
                disk.add_macbinary(":System Folder:Extensions:", local)
                if mac is client.mac:
                    for n, d in documents().items():
                        doc = lab.dir / "document"
                        doc.write_bytes(desktop_file(n, b"PICT", b"ttxt", d))
                        disk.add_macbinary(":Desktop Folder:", doc)
        td = None
        try:
            lab.boot()
            tap = (host.dir / "tap").read_text().strip()
            pcap = lab.dir / "wire.pcap"
            td = subprocess.Popen(["tcpdump", "-i", tap, "-s0", "-U", "-w", str(pcap)], stderr=subprocess.DEVNULL)
            lab.open_chooser()
            host.type(key)
            time.sleep(6)
            host.click(400, 112)
            time.sleep(1)
            host.click(*SETUP)
            time.sleep(4)
            host.click(167, 92)
            time.sleep(1)
            host.screenshot("share-checked")
            host.key("Return")
            time.sleep(6)
            host.click(*lab.at.chooser_close)
            time.sleep(4)
            host.screenshot("chooser-closed")
            host.key("Return")
            port = lab.network.add_host_port("li")
            aft(lab, "print", "--interface", port, "list")
            letter, picture = samples(lab.dir / "samples")
            mac = client.mac
            mac.boot()
            for w in range(6):
                time.sleep(10)
                if mac.shows(*lab.at.ready_pixel, lt.STICKY_YELLOW):
                    break
                if w > 1:
                    mac.key("Return")
            time.sleep(4)
            client.open_chooser()
            mac.type(key)
            time.sleep(8)
            mac.click(420, 144)
            time.sleep(4)
            mac.screenshot("picked")
            mac.click(*lab.at.chooser_close)
            time.sleep(4)
            mac.key("Return")
            time.sleep(2)
            for doc in list(documents()):
                mac.click(400, 400)
                mac.type(doc[:4])
                time.sleep(1)
                mac.key("alt+o")
                time.sleep(6)
                mac.key("alt+p")
                time.sleep(5)
                mac.key("Return")
                time.sleep(20)
                mac.screenshot(f"{doc}-printed")
                mac.key("alt+q")
                time.sleep(3)
            host.screenshot("host")
            for kind in ("StyleWriter1200", "ColorStyleWriter2400", "ColorStyleWriterPro"):
                aft(lab, "print", "--interface", port, "send", letter, "-p", "Shared Printer:" + kind)
            aft(lab, "print", "--interface", port, "list")
            time.sleep(10)
            host.screenshot("host-aft")
        finally:
            if td:
                td.terminate()
                td.wait()
            client.mac.stop()
        host.stop()
        with HFSDisk(host.disk) as disk:
            print(disk.listing(":System Folder:PrintMonitor Documents:"))
        show(pcap.read_bytes())
    in_lab("pair-" + name.replace(" ", ""), work)


JOBS = {
    "color": "eNrt2geQnHUdx+Hfu0UOEpIFsYCoq6KcqBixY1tE8IKoZ4JgN2iCQVqMUUERN4oVC7ZTTtGzYjf2roi9oIi9RwU7Ervv3//r+u5mYeCEYUYZ52buWebu1mT5AfPM95N5Z4willxwfgxfRSytv0/Vf9WvxrZGb3DR4OJmq7FqbaM92czF8CPri/XD3122ZUkvivpX1sbol7f//Xsvr99tfz9+9S7zfnDm4Kzluy2ZjYnxP+1yrwsOvuSfGrs0BktjUL8u+b361+rfGf+PIna69JOzw7Mz/dGvT7bn6u+t0fup8VcnutEc//Mu+9r+2fr3h5fj8M2DcwebY3OcEZsHmwdnXPp++KvnXsXPy39y+9+9/ffcddddd91111133XXXXXfdvZrv/i9PgZ36Z9dToLvuuuuuu+6666677rrr7iJ5CuzWP1d4CnTXXXfdddddd91111133V0kT4Erhv+HVU+B7rrrrrvuuuuuu+666667i+QpcPj8N+0p0F133XXXXXfdddddd911d5E8BU7XP9d4CnTXXXfdddddd91111133V0kT4Fr6p8bPAW666677rrrrrvuuuuuu+4ukqfADfXPvqdAd91111133XXXXXfdddfdRfIUOPy7TvcU6K677rrrrrvuuuuuu+66u0ieAk+vf855CnTXXXfdddddd91111133V0kT4HDT2/xFOiuu+6666677rrrrrvuurtIngK31D/P9hTorrvuuuuuu+6666677rq7SJ4Cz65/njd8CmynMqqibFTN3ErtfI28Q5rIO+ad0pK8NO+cluXlVafcpdq1vGa1W75Wuna+Tr5u2j3vka+X9szXzzdIN8zd6kbljaublHtVN803S3vnyXzztE++Rb5lulXeN986rci3qfYrb1vdrrx9dYd8x3SnfOe8f7pLvmu+W7p7vkfupQPyPasDy3tVB5UHV/fOU2llPiTfJx2a75vvl+6fp/MD0qq8ujqsfGB1eHlE9aD84PSQ/ND8sPTw/Ij8yLQmH5kflR6d11bryqOqx5Trq6PzY9Mx+dh8XDo+n5A3pMfljfnxaVN+QvXE8knVieVJ1ZPzU9LJ+an5lPS03M+b09PzM/Kp6Zn5WdWzy+dUzy2fV52Wn59ekF+YX5ROzy/OL0kvzS/LL08z+RXVK8szqtnyVdWr85npNfm1eS69Lr8+vyG9Mb8pvzmdld9SvbV8W/X28h3VO/O70rvzlvye9N78vvz+9IH8wfyh9OH8keqj5ceqj5efqD6ZP5XOzp/O56TP5M/mz6XP5y/kL6Yv5S9XXym/Wp1bfq36ej4vfSOfn7+ZvpW/nb+Tvpu/l7+ffpB/WP2o/HH1k/Kn1db8s/Tz/It8Qbow/zL/Kv06/yb/Nv0u/766qPxDdXG5rfpj/lP6c/5L/mv6W/57/kcqc8r/TDlX1b/o06e/OPW13/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+tpv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz79hakfsxExmOnH8DXZnqu/t0bvp8ZfnehGMyZi/mv42fPqn1sbvQh/gmgIffr0PT3wt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769Olrv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09/YejHbEQMZvoxfE225+rvrdH7qfFXJ7rRjImY/xp+dmv9c1ujF+FPEA2hT5++pwf+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3tt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OkvDP2YjYjBTD+Gr8n2XP29NXo/Nf7qRDeaMRHzX8PPbosootGL8CeIhtCnT9/TA3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvZbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/nTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369BeGfsxGxGCmH8PXZHuu/t4avZ8af3WiG82YiPmv+rNF/aPoNHoR/gTREPr06Xt64G/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/69OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+fvvbzt3769OlrP3/rp0+f/sLQj9mIGMz0Y/iabM/V31uj91Pjr050oxkTMf9Vf7boRBTdRi/CnyAaQp8+fU8P/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362m/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t50+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnT137+1k+fPn3t52/99OnTXxj6MRsRg5l+DF+T7bn6e2v0fmr81YluNGMi5r/qzxbdiGJFoxfhTxANoU+fvqcH/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597bd++vTpaz9/66dPn77287d++vTpaz9/66dPn77287d++vTpaz9/66dPn77287d++vTpaz9/66dPn77287d++vTpaz9/66dPn77287d++vTpaz9/66dPn77287d++vTpaz9/66dPn77287d++vTpaz9/66dPn77286dPn77287d++vTpaz9/66dPn77287d++vTpaz9/66dPn77287d++vTpaz9/66dPn77287d++vTpLwz9mI2IwUw/hq/J9lz9vTV6PzX+6kQ3mjER81/1Z4sVEUWv0YvwJ4iG0KdP39MDf+unT5++9vO3fvr06Ws/f+unT5++9vO3fvr06Ws/f+unT5++9vO3fvr06Ws/f+unT5++9vO3fvr06Ws/f+unT5++9vO3fvr06Ws/f+unT5++9vO3fvr06Ws/f+unT5++9vO3fvr06Ws/f+unT5++9ls/ffr0tZ+/9dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+Vs/ffr0tZ+/9dOnT1/7+Vs/ffr0F4Z+zEbEYKYfw9dke67+3hq9nxp/daIbzZiI+a/6s0Uvophu1N/9CaIh9OnT9/TA3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/dZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/vTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz79haEfsxExmOnH8DXZnqu/t0bvp8ZfnehGMyZi/qv+bDEdUaxp9CL8CaIh9OnT9/TA3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/dZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/vTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz79haEfsxExmOnH8DXZnqu/t0bvp8ZfnehGMyZi/qv+bLEmotjQ6EX4E0RD6NOn7+mBv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+/lbP3369LWfv/XTp09f+62fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/OnTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn362s/f+unTp6/9/K2fPn36C0M/ZiNiMNOP4WuyPVd/b43eT42/OtGNZkzE/Ff92WJDRNFv9CL8CaIh9OnT9/TA3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/fytnz59+trP3/rp06ev/dZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/vTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz597edv/fTp09d+/tZPnz79haEfg4g4NaKofzT3j2jUX3FKLL7X9I7T60/YdMK+GzYcd7Xd7O54wFGb1m087Mhjj7nSzyxftnrTSceuO2Lj0fUnuytX1r90Yiytv0/Vf9WvxrZGb3DR4OJmq7FqbaM92cxDqmJ9sX74u8u2LOlFUf/K2pFgMTpZ7L18/O4KX4MzB2ct323JbExs//TlfnP38Z1i5SGr9pv3r1/sOhhc9X/RstXrj9y4bm13euPRx9cfvYJP7HyZ/+LRf/B/vIp9/h/kO4//Fbujf+P/9t/jSpazZ/2+sfqwVd36A3tMrzrowGjEftOrDzq0/r3DtzYHg0s+uPWc0fvDRv/j5NH7E4dvL1w6en/a6NdPGb4vdhh9vhi932v4/t+AU07H",
    "letter": "eNrl2ktoE0EcBvDZSXxU0wZDoVgUFlGsYqW2Nd1akEpRrFTpI1QUQYpJHxobCFFr0eJBQfAiCB4UBS+K4EFB9CIIXoSiF0HwUiiKJ/FxEgRhndns/q2PKvTr58UJDZOdSfMbkvTf/XaUo1R9s7ItphLmfqe5maY/6Xb/vf8xFte9Wb2gLvbVTFTOsDNsR6vuLm1XjjmSVcHh4PnO2qTplftha5/R96/5t5LVS6+oxeXZ6odW3R+9qlqm/YTyTYvGzDEzEj5w1BKZuUFVqPjC3YXRgUMF64+rSnOkTq1UqeqduXy+4A4WC0fdbYOlXDEzkD+izFiTSu3vGhnNuZvcwqA74OZzJTO60T1RKGbxO/sKW1WqZa5Pr1Odka+R5ctAvoORr4nlOwz5jkW+ZpbvDOS7EPk2s3yXId+NyJdm+e5AvoeRr4XlewL5nkc+j+V7BfneRL5Wlu8D5Psif58bCEDjc+Iq5QHrc5Ii3EQS1oLCNSJsJAkbQGGbCJtIwh2gsEeEzSThAVA4JMLNJGERFJ4WYZokPA8KL4mwhSS8Dgpvi9AjCe+DwscibCUJJ0HhS/mfmlVTpkHhOxGyaspnTKgdEZJqik6AwhoRkmqKXgUK60VIqinaA4UdIiTVFL0HFO4TIamm6CwoLIiQVFP0OCg8J0JSTdEXQeFVEZJqir4JCu9JDkKqKfoRKHwqQlJN0S9A4ZQIOTXFJohng3Tx2fymi8iqzS1aNalO2YzTAxPMUEiqUzbl9MAMMxSS6pTNOT0wxQyFpDplk04PzDFDIalO2azTA5PMUEiqUzbt9MAsMxSS6pTNOz0wzQzzcFKdsomnB+aZoZBUp2zm6YGJZigknfvY1BM6f4yLkJWnJUFhrQhZedoaUNggQlae1gYKd4iQlaf1gMIDImTlaUOgsChCVp52GhSeFyErT7sECq/LNUxWnnYbFN4XIStPewwKJ0XIukbzEhROi5BVU96Bws8iZOVpDniGmxAhK0+rAYWrRMjK0+pBoSdCVp7WAQr3iJCVp+0DhVkRsvK0Aigcl30nrDztHCi8KEJWnnYVFN4UIesazT1Q+EiErGs0T0HhCxGyasoUJPSVqn4dbNc8Pr+ZZrhqVp5WB56Dy77NNCtP2woKZedmmpWnZUCh7N1Ms/K0w6BQdm+mWXnaGfTbt+5BefNybIv5TpkfNaH+v9a9pKv8xpTGSvP1O92KGRu1Z2nJqr7SyXxub3HEzHQ7O82hsXnZtj5r++O29eXlT4JyOnf1Nv7Ed1K+//cVVfUNDxRzWbe7ODJqpv5mRuWMFQcL/qU56//FW14ZEt1APFfHLN+cFaav+zK9rplQ2927vUNp1djdt73LjPVPx75XtuknQT8TPDgV9Mds920i6F8Ijk/YvrMomO8E/dW2/w1l32FH",
    "gray": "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f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+V8z/i4JuyTskrBLwi4JuyTskrBLwv/2JeGLhq8bXRL2JMmfP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/F0SdknYJWGXhF0SdknYJWGXhOfoJeGNw9dNLgl7kuTPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//i4JuyTskrBLwi4JuyTskrBLwnP0kvCm4SNAXBL2JMmfP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/F0SdknYJWGXhF0SdknYJWGXhOfmJeGR6UeAxS4Je5Lkz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/4uCbsk7JKwS8IuCbsk7JKwS8Jz9JLw4uEjwJhLwp4k+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz5+/S8IuCbsk7JKwS8IuCbsk7JLwHL0kPDZ8BFjikrAnSf78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPn75KwS8IuCbsk7JKwS8IuCbskPEcvCS8ZPgIsdUnYkyR//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz583dJ2CVhl4RdEnZJ2CVhl4RdEp6jl4SnbwiPuyTsSZI/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+bsk7JKwS8IuCbsk7JKwS8IuCc/RS8Ljw0eAlS4Je5Lkz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/78+fPnz58/f/4uCbsk7JKwS8IuCbsk7JKwS8Jz9JLwyuEjwFqXhD1J8ufPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9//vz58+fPnz9/l4RdEnZJ2CVhl4RdEnZJ2CXhOXpJeO3wEWC9S8KeJPnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+fP3/+/Pnz58+f/zV0SXj6JuDJycjwZd4+yejw75yU/3+NbzO++tjjjt1r7dqj/8++5tg2+x5x3OHrDj7sqCP/5cyihSuOO+Goww9dt2Y4ObZs2fBDx2fBzCnnmWPOo5tGl05dNnX5vC1Gl68a3XKPeW2aamT1yOrpzy7cMH9pRoYfWTUjOFLHnXdftPndP23qrKlzFu04/8zNJ6KvPrnT5q8zsuzA5Xv/px9/ZIepqf/+N1q4YvVh6w5fNTa+bs0xw9F/MrHdP/zGM7/wf2lkz2uCfLvNP+LYzE/8v/05/sV/ObsM34+uOHj52HBg5/Hl+++X0ew9vmL/g4afO2TjvKmrbnFvPH/m/cEzfzhx5v3x028vWTDz/tSZj580/X5kq5n5kZn3u02//w+fgxjX",
    "short": "eNpjYGRgYJzCAAKMDDxA0gMIgYDpA5PD/7f/3zOzMAWlMLFqMP9hBCnJYMwAyfJt4HZgYASKpDCAhSH61fmBLAgbChyQ2P/n/l/OL8I9i4EDahsKYOSA2cogyPSfh+E/EMDkgGJAGZhCBi64Sh0GTgYWNt/8vMTkfAYGZgYWBl6giAaDLIOQiEdqTk6+QlpRfq6CY1pJalFIYk42A1DOmEEoyiczL1XBUCE/TSFRISe1BCirp1CeX5RCOQGywY5ByJxc7SA/t0ACh9kK6EsgZqhjGHkggMsHEi8lFSXUMlOBEykh4AD8fMEllTmp4UWZQJUKnp5AoQqqZAucAG+2kISaw+jpFWSE5nxGof//CfuILzgjsSg1RSGgKDMPqBSLCl4kH4M9jAEYtegR5bxQJyqAXUyuO3DkHBkgmyk4JEgBqEAqIMjVmYGJwSgg2NUHKBf2gBlR1jw4BGaHgDk1YHYFiPmUB8zuBovXgdiM7GD1jGC2CogNAG2fqcI=",
    "apple-text": "eNrlU79PwkAUfncF5TdiGNA4dDCRIGFgdEINEQxDbRudiT1DY4WkNgYTw+Tmf2Di4OTq3+Do5ODgyOJoNM6a890BASWoIcTF79Lme7+u373rAwJAbkGAQgTfJVzCeKEF/sSfFR/VLepPK2+YCKRGaiIauw4XgKDHAumW9WQpjozAA12BLgrQB7/gV/Fk+BwCnWz4jHTvq5CgPAIc0QuhDyNd4xLuUamoD8nYHUazEARlaoPV2VEVQMEVxbPkwCcrZtZSWyAeWM5biRJznIZqeMcO23Ftj7lYHYCk37QP2CFWJrE2BRkrbLDdRt1SHbvOUDzuczqWzt9qS4P1/jq+OpLttFTB3sv+t+D/QQtVmIdNy3lNb1J7qsHVPdzSrDr7I3PisYEbU8tldDUnMkwj8e0wzUmbAilv6vkv8sks5z+fKGbUqi6zVM216+InHEZ04MTywEMgmb+48mhXoioVj6tjxOQsIKeGqauYMK/pxXVsal4zihWMbbeV/uS3byQ3pXEieVPQx4jkZ9LfEpxMy3wi+aLgHxsKndA=",
}


class FakePrinter:
    """Answers on a serial port as a StyleWriter II, and keeps what it gets.

    `?` asks for the name, which ends with a return. Three 0xFF bytes and a letter ask for one byte of state.
    """

    def __init__(self, folder, name, model=""):
        self.model = model
        self.ones = []
        self.total = bytearray()
        self.master, slave = pty.openpty()
        tty.setraw(slave)
        self.path = os.ttyname(slave)
        self.slave = slave
        self.name = name
        self.log = open(folder / f"{name}.serial", "wb")
        self.asked = collections.Counter()
        self.first = []
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        tail = b""
        while True:
            try:
                got = os.read(self.master, 65536)
            except OSError:
                return
            self.total += got
            self.log.write(got)
            self.log.flush()
            for byte in got:
                tail = (tail + bytes([byte]))[-4:]
                reply = None
                if tail[:3] == b"\xff\xff\xff" and byte != 0xFF:
                    reply = {0x42: b"\x80", 0x70: b"\x04" if "1500" in self.model else b"\x05"}.get(byte, b"\0")
                    if byte == 0x42 and self.model:
                        reply = b"\xf8" if "2400" in self.model else b"\x80"
                    if byte == 0x48 and self.model:
                        reply = b"\x81"
                    if byte == 0x31:
                        n = self.asked["1"]
                        reply = bytes([[0, 1, 2, 4, 8, 16, 32, 64, 128, 255, 0][n // 6 % 11]])
                        self.ones.append((n, reply.hex(), len(self.total)))
                elif byte == 0x3F and len(got) < 8:
                    reply = b"CS\r" if self.model else b"SW\r"
                if reply is not None:
                    self.asked[chr(byte)] += 1
                    if len(self.first) < 40:
                        self.first.append((round(time.time() % 1000, 1), chr(byte), reply.hex()))
                    os.write(self.master, reply)


def watch():
    kind = sys.argv[2]
    model = sys.argv[4] if len(sys.argv) > 4 else ""

    def work(lab):
        index = 0
        def spool(tag):
            img=lab.dir/"look.dsk"; shutil.copy(lab.mac.disk,img)
            with HFSDisk(img) as disk:
                for f in (":System Folder:PrintMonitor Documents:",":System Folder:Printer Share Documents:"):
                    try: print(tag,f,disk.listing(f))
                    except Exception as e: print(tag,"no",f,str(e)[:80])
                try:
                    d,r=disk.read_file(":System Folder:PrintMonitor Documents:Spool File 1")
                    (lab.dir/f"{tag}.data").write_bytes(d);(lab.dir/f"{tag}.rsrc").write_bytes(r)
                except Exception as e: print("spool",str(e)[:90])
        with HFSDisk(lab.mac.disk) as disk:
            local = lab.dir / "PrintMonitor.bin"
            disk.save_macbinary(disk.find(":System Folder:", "PrintMonitor"), local)
            disk.add_macbinary(":Desktop Folder:", local)
        printers = [FakePrinter(lab.dir, n, model) for n in ("seriala", "serialb")]
        with open(lab.mac.dir / "prefs", "a") as prefs:
            for printer in printers:
                prefs.write(f"{printer.name} {printer.path}\n")
        if model:
            add_driver(lab, model, [lab.mac])
        lab.boot()
        if model:
            share_color(lab, model)
        else:
            share_printer(lab)
        host=lab.mac
        tap=(host.dir/"tap").read_text().strip(); pcap=lab.dir/"wire.pcap"
        td=subprocess.Popen(["tcpdump","-i",tap,"-s0","-U","-w",str(pcap)],stderr=subprocess.DEVNULL)
        client=None
        try:
            if kind=="apple":
                client=copy.copy(lab)
                client.mac=Mac("system-7.5.5",lab.network,lab.dir/"client",lt.ROOT/"assets",lab.shots/"client",90+index)
                client.mac.prepare()
                with HFSDisk(client.mac.disk) as disk:
                    for n,d in documents().items():
                        l=client.mac.dir/"document"; l.write_bytes(desktop_file(n,b"PICT",b"ttxt",d)); disk.add_macbinary(":Desktop Folder:",l)
                mac=client.mac; mac.boot()
                for w in range(6):
                    time.sleep(10)
                    if mac.shows(*lab.at.ready_pixel, lt.STICKY_YELLOW): break
                    if w>1: mac.key("Return")
                time.sleep(4); choose_stylewriter(client)
                mac.click(420,144); time.sleep(3); mac.click(*lab.at.chooser_close); time.sleep(4); mac.key("Return"); time.sleep(2)
                mac.click(400,400); mac.type("aSha"); time.sleep(1); mac.key("alt+o"); time.sleep(6); mac.key("alt+p"); time.sleep(4); mac.key("Return")
            else:
                port=lab.network.add_host_port("li")
                job = lab.dir / (sys.argv[3] + ".swraw")
                size = re.fullmatch(r"noise(\d+)x(\d+)", sys.argv[3])
                if size:
                    w, h = map(int, size.groups())
                    job = lab.dir / "Photo.ppm"
                    job.write_bytes(b"P6 %d %d 255\n" % (w, h) + random.Random(1).randbytes(w * h * 3))
                else:
                    job.write_bytes(zlib.decompress(base64.b64decode(JOBS[sys.argv[3]])))
                aft(lab, "print", "--interface", port, "send", job, "-p", "Shared Printer:" + {"Color SW 1500": "StyleWriter1200", "Color SW Pro": "ColorStyleWriterPro", "Color SW 2500": "ColorStyleWriter2400"}[model] if model else SHARED)
            log("job sent")
            time.sleep(20)
            spool("t0")
            host.click(400, 400)
            host.type("PrintM")
            time.sleep(1)
            host.screenshot("selected")
            host.key("alt+o")
            time.sleep(6)
            host.click(267, 169)
            time.sleep(1)
            host.click(401, 253)  # Set Print Time...
            time.sleep(3)
            host.screenshot("time")
            host.key("Return")
            for n in range(28):
                if n == 11 and sys.argv[3] in ("gray", "color"):
                    host.key("Return")  # Adjust Memory Size
                    time.sleep(8)
                    host.screenshot("adjusted")
                    host.click(400, 400)
                    host.type("PrintM")
                    time.sleep(1)
                    host.key("alt+o")
                    time.sleep(6)
                    host.click(267, 169)
                    time.sleep(1)
                    host.click(401, 253)
                    time.sleep(3)
                    host.screenshot("time2")
                    host.key("Return")
                time.sleep(6)
                host.screenshot(f"w{n:02}")
            spool("t1")
        finally:
            td.terminate(); td.wait()
            if client: client.mac.stop()
        for printer in printers:
            data = (lab.dir / f"{printer.name}.serial").read_bytes()
            print("PRINTER", printer.name, len(data), dict(printer.asked), data[:400].hex())
            print("   ones", [row for k, row in enumerate(printer.ones) if k % 6 == 0][:60])
            for row in printer.first:
                print("  ", row)
            print("@@SERIAL", printer.name, base64.b64encode(zlib.compress(data[:3_000_000], 9)).decode())
        for f in sorted(lab.dir.glob("t*.*src")) + sorted(lab.dir.glob("t*.data")):
            print("@@SPOOL", f.name, base64.b64encode(f.read_bytes()).decode())
        show(pcap.read_bytes())
    in_lab("watch-" + "-".join(sys.argv[2:]).replace(" ", ""), work)


{"disks": disks, "facts": facts, "share": share, "to-mac": to_mac, "from-mac": from_mac, "variant": variant, "watch": watch, "color": color, "pair": pair}[sys.argv[1]]()

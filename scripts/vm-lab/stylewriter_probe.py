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


JOBS = {
    "apple-greys": "eNrlVr9LAnEUf9/vaVqaWjRYNNwgFA0Njk1GCBoNolKzoKF0NBw3WEg0uNXg0BBBQ1NrQ39Bf0FDQaNLYxThclBd7/u8U/thiqhd9DlOPt/33t1734/48QsMYPQIBDh48TOGl1g88YjxYDxKDp7Mcue89IKFwPIsL7K+C08EGEayQGF6ns35kTG440tgIgJNGKfGuX/KcwLuejV8xLzVFSa44QUDYaUwhhlzcQY3OKl4foxy15g93q83crc0jJm3iDKz5+1upaWjq8FYiAA8RgBJIYCjQgDnJQFG7gjgeiE0emYhDAqoAAEddKZzXdIdulMf0V2/FCBFxJ4DQ1bE6qmgIprtFAngdMGOihz2VRGrp4aKlGynSBCnk4esiNWzhIqUbaWIcJxyT27UvQPVBuNAr8+gvIX/pAPVBuNAqIhmO0W6c6DKYBwIFSnZTpHuHKgyGAdCRcq2UgRdxjlZPxxJeIqik9Qe/D8kxtZympZTF7Wi1q93yqPLm/jKdEbZalvj96W0HSW3oRawUo7HMVTsy7G4LX48Fk/TmgOLrybDn8Znk4bReUe+VD6j5rJyQi1sY+k3FeMtO6YNfwFbGMZXPm6OKNPEvc7R5pczi5yn0kkZC2YSyegKihpOpKJrmFuvSs1/9+oV8TQtSsSLgt57iR9QfE9wRj5UZcRDgr8DDcts1Q==",
    "apple-text": "eNrlU79PwkAUfncF5TdiGNA4dDCRIGFgdEINEQxDbRudiT1DY4WkNgYTw+Tmf2Di4OTq3+Do5ODgyOJoNM6a890BASWoIcTF79Lme7+u373rAwJAbkGAQgTfJVzCeKEF/sSfFR/VLepPK2+YCKRGaiIauw4XgKDHAumW9WQpjozAA12BLgrQB7/gV/Fk+BwCnWz4jHTvq5CgPAIc0QuhDyNd4xLuUamoD8nYHUazEARlaoPV2VEVQMEVxbPkwCcrZtZSWyAeWM5biRJznIZqeMcO23Ftj7lYHYCk37QP2CFWJrE2BRkrbLDdRt1SHbvOUDzuczqWzt9qS4P1/jq+OpLttFTB3sv+t+D/QQtVmIdNy3lNb1J7qsHVPdzSrDr7I3PisYEbU8tldDUnMkwj8e0wzUmbAilv6vkv8sks5z+fKGbUqi6zVM216+InHEZ04MTywEMgmb+48mhXoioVj6tjxOQsIKeGqauYMK/pxXVsal4zihWMbbeV/uS3byQ3pXEieVPQx4jkZ9LfEpxMy3wi+aLgHxsKndA=",
    "geneva": "eNrl2E1oE0EUAOA3s/WnbX4wBsSiMIhikCpt0japgkRKtZEgMQmKRZBANiYaE1iiRtHiQUHoRRA8KApeFMGDQsGLIPQiCB4FjwHxJP6cBEFYZzfZZ/yJQl+fF9+S5e3M7M43CckLAwIgnAQnBPj0eUYfOuQnmbTf2x+NPpktyhUR46twhpRF2ekNPBpMgtAtRXCb2/dvDeqsnXci2ZXbt+37wfDgTVjdme2HWLvgzQprpO0DW4fXp9t0T+dCwACOHIZ+MFbuM2vmmQKAoQ+/bonARgiFZ8xqta5KVv2U2lNqmFa+UD0Jui8Godl0pWaqUVUvqYKqmg3du0OdrVtF+smZYTeE4ku9PQIpzxfl8uVJvmOeL8blO0HynfZ8Y1y+SyTfvOcb5/LdIPnuer4JLt9Dku+J54tz+RZJvpeeL8Hle03yvfF8k1y+DyTfF/x9HmEAap/og1CCsD4RROEok3CIKNyCwiiTcIQo3IXCGJNwL1F4EIVjTMKjROFxFI4zCS2i8CIKJ5iEV4nC6yiMMwnvEIUPUJhgEi4Qhc9QOMkkfEEUvsL/1Fw1pUUUvkMhV035TBNKgUKmmiJ9ROE6FDLVFLmJKNyOQqaaIhNE4RQKmWqKPEAUHkEhU02RRaKwjkKmmiLPE4VXUMhUU+Q1ovAWCplqirxHFD7GfRCmmiKfEoXPUchTU5z9ucvtjTxjJ4DUL5iD/y8yA+n2G9toNpbrmaq/a9OyRwQDuca5qnnYquiRKpXSTc1l2cLtGX/cwl3feY5I7c9Gf+KLkG3/fUWBXLlgmUWVsSo1PfQ3I/xdK3YX/EuIbf/iI/d3iMoVL9XR45uzQecyl88qPWAok52eAgnRTG46rfsOtYzv++KtRTfPuxcX3LzppG99bj7vts85uVjljhduvtnJvwF88wYV",
    "monaco1": "eNrl2E1oE0EUAOA3k/jTNj8YAmJRGEQxiEqbtE2qIJFSaSRKTEJFESSYjanGLCwRo2jxoCD0IggeFAUviuBBQfAiCL0IghdB8CIExZP4cxIEYZ3dZJ/xJwp9fV58IcvLzNvdbxKSFwYEQPQ1OCEgoI9T+qFDfpJp+7390eeX+bJcEvN9FU5JVVSd2dC9gTQIPVIGd7h9/oawztp5J9JduX3dvh2ODlyF5Z27/RDRae+usELaAbB1eHN6TM90Xgjox8pN0Af+pbvNeumwCeADPwT1SAzWQCQ6ZdRqpqpY5nG1o9IwrGKpdgz0XAIiB7IzdUMNK7OiSqpmNPTsFnXStMr0g3OH7RBJLvT0GGQ8X5zLVyT5Dnm+BJfvKMl3wvONcPnOkXxznm+Uy3eF5Lvp+ca4fHdJvoeeL8nlmyf5nnm+FJfvJcn3xvONc/k+kHxf8Pd5iAGofcIPkRRhfSKMwmEm4SBRuB6FcSbhEFG4DYUJJuFOonAvCkeYhAeJwiMoHGUSWkThWRSOMQkvEoWXUZhkEt4gCu+gMMUkfEAUPkbhOJPwKVH4Av9Tc/WUFlH4DoVcPeUzTSgFCpl6igwQhStRyNRT5FqicDMKmXqKTBGFEyhk6ilyD1G4H4VMPUWWiUIThUw9RZ4mCi+gkKmnyEtE4TUUMvUUeYsovI/7IEw9RT4iCp+gkKmnyOdE4SsU8vQUZwfxfHur0bcVQOonzML/F7n+bPuNbTQbi3VN1de1rdojwqFC41TN2GfN6EqVyeih5qJsMveMP24yr+pcR2R25eM/8UXEtv++olChWrKMsspZM3Vd+puKYNeK3QX/EmLjv/jIgx2icsULdfT45qzWuSwU80oXDObykxMgIZ4rTGb13HTL933nvjXv5kX3xRk3bzrp24Cbz7njs04ulrn1ws3XOfk3anw+GQ==",
    "short": "eNpjYGRgYJzCAAKMDDxA0gMIgYDpA5PD/7f/3zOzMAWlMLFqMP9hBCnJYMwAyfJt4HZgYASKpDCAhSH61fmBLAgbChyQ2P/n/l/OL8I9i4EDahsKYOSA2cogyPSfh+E/EMDkgGJAGZhCBi64Sh0GTgYWNt/8vMTkfAYGZgYWBl6giAaDLIOQiEdqTk6+QlpRfq6CY1pJalFIYk42A1DOmEEoyiczL1XBUCE/TSFRISe1BCirp1CeX5RCOQGywY5ByJxc7SA/t0ACh9kK6EsgZqhjGHkggMsHEi8lFSXUMlOBEykh4AD8fMEllTmp4UWZQJUKnp5AoQqqZAucAG+2kISaw+jpFWSE5nxGof//CfuILzgjsSg1RSGgKDMPqBSLCl4kH4M9jAEYtegR5bxQJyqAXUyuO3DkHBkgmyk4JEgBqEAqIMjVmYGJwSgg2NUHKBf2gBlR1jw4BGaHgDk1YHYFiPmUB8zuBovXgdiM7GD1jGC2CogNAG2fqcI=",
}


def watch():
    kind = sys.argv[2]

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
        lab.boot(); share_printer(lab)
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
                job.write_bytes(zlib.decompress(base64.b64decode(JOBS[sys.argv[3]])))
                aft(lab, "print", "--interface", port, "send", job, "-p", SHARED)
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
            for n in range(14):
                time.sleep(6)
                host.screenshot(f"w{n:02}")
            spool("t1")
        finally:
            td.terminate(); td.wait()
            if client: client.mac.stop()
        for f in sorted(lab.dir.glob("t*.*src")) + sorted(lab.dir.glob("t*.data")):
            print("@@SPOOL", f.name, base64.b64encode(f.read_bytes()).decode())
        show(pcap.read_bytes())
    in_lab("watch-" + "-".join(sys.argv[2:]), work)


{"disks": disks, "facts": facts, "share": share, "to-mac": to_mac, "from-mac": from_mac, "variant": variant, "watch": watch, "color": color}[sys.argv[1]]()

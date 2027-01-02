#!/usr/bin/env python3
"""Puts AfterTalk Chat on the disks of the web demo's Macs, with an alias on the desktop.

The disk images are not in git and stay unchanged on their host. This writes only what differs, one small file
for each disk, and the demo applies it while the Mac loads (scripts/wasm/demo/machines/disk-changes.mjs).

    python3 scripts/wasm/preinstall_chat.py classic/build/AfterTalkChat.bin <output folder>

Needs hfsutils. System 6 has no aliases, so there the program itself lies on the desktop.

Sources: Inside Macintosh: Files, chapter 2 ("Data Organization on Volumes"), for the disk;
Inside Macintosh: Macintosh Toolbox Essentials, chapter 7 (Finder flags and `FInfo`);
Inside Macintosh: More Macintosh Toolbox, chapter 1 (resource files).
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import struct
import sys
import tempfile
import time
from pathlib import Path
from typing import Dict, Iterator, List, NamedTuple, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "vm-lab"))

from live_chat_app import named  # noqa: E402
from live_mac import MACHINES_JSON, HFSDisk, fetch_asset, macbinary_forks  # noqa: E402
from live_snow import hfs_partition  # noqa: E402

NAME = "AfterTalk Chat"
APPLICATION, CREATOR = b"APPL", b"ATch"
ALIAS_TO_APPLICATION = b"adrp"
ROOT_ID = 2  # The catalog's number for a disk's root folder
ON_DESKTOP = -2  # `fdFldr` of a file on the desktop, before System 7
HAS_BUNDLE, HAS_CUSTOM_ICON, IS_ALIAS, INITED, IS_ON_DESK = 0x2000, 0x0400, 0x8000, 0x0100, 0x0001
CUSTOM_ICON = -16455
BLOCK = 512
MAC_EPOCH = 2082844800  # Seconds from 1904 to 1970


class CatalogFile(NamedTuple):
    offset: int  # Of its record in the image
    number: int
    created: int


class Volume:
    """The catalog of an HFS disk image, to change what hfsutils can't: the Finder's notes on a file."""

    def __init__(self, image: bytearray, start: int):
        self.image = image
        mdb = start + 1024
        if image[mdb:mdb + 2] != b"BD":
            raise ValueError("Not an HFS volume")
        self.created, = struct.unpack_from(">I", image, mdb + 2)  # drCrDate
        block_size, = struct.unpack_from(">I", image, mdb + 20)  # drAlBlkSiz
        first, = struct.unpack_from(">H", image, mdb + 28)  # drAlBlSt
        self.name = bytes(image[mdb + 37:mdb + 37 + image[mdb + 36]])  # drVN
        size, *extents = struct.unpack_from(">I6H", image, mdb + 146)  # drCTFlSize, drCTExtRec
        self._catalog: List[int] = []  # Where each 512-byte node is
        for block, count in zip(extents[::2], extents[1::2]):
            begin = start + first * BLOCK + block * block_size
            self._catalog += range(begin, begin + count * block_size, BLOCK)
        if len(self._catalog) * BLOCK < size:
            raise ValueError("The catalog is in more than three pieces")

    def _records(self) -> Iterator[Tuple[int, bytes, int]]:
        """Parent folder, name and place of the data of every record in the leaf nodes."""
        node, = struct.unpack_from(">I", self.image, self._catalog[0] + 14 + 10)  # bthFNode
        while node:
            at = self._catalog[node]
            following, = struct.unpack_from(">I", self.image, at)
            count, = struct.unpack_from(">H", self.image, at + 10)
            for index in range(count):
                record = at + struct.unpack_from(">H", self.image, at + BLOCK - 2 * (index + 1))[0]
                key_length = self.image[record]
                parent, = struct.unpack_from(">I", self.image, record + 2)
                name = bytes(self.image[record + 7:record + 7 + self.image[record + 6]])
                yield parent, name, record + (key_length + 2) // 2 * 2
            node = following

    def _find(self, parent: int, name: str, kind: int) -> int:
        for folder, found, data in self._records():
            if folder == parent and found == name.encode("mac_roman") and self.image[data] == kind:
                return data
        raise ValueError(f"{name} is not in folder {parent}")

    def folder(self, parent: int, name: str) -> int:
        return struct.unpack_from(">I", self.image, self._find(parent, name, 1) + 6)[0]  # dirDirID

    def file(self, parent: int, name: str) -> CatalogFile:
        data = self._find(parent, name, 2)
        number, = struct.unpack_from(">I", self.image, data + 20)  # filFlNum
        created, = struct.unpack_from(">I", self.image, data + 44)  # filCrDat
        return CatalogFile(data, number, created)

    def set_dates(self, file: CatalogFile, now: int) -> CatalogFile:
        struct.pack_into(">II", self.image, file.offset + 44, now, now)  # filCrDat, filMdDat
        return file._replace(created=now)

    def set_finder_info(self, file: CatalogFile, flags: int, place: Tuple[int, int] = (0, 0), folder: int = 0) -> None:
        """`FInfo` after the type and creator: flags, place of the icon (down, right) and folder. Then the end of
        `FXInfo`: where "Put Away" moves a file from the desktop, here the root folder."""
        struct.pack_into(">Hhhh", self.image, file.offset + 4 + 8, flags, *place, folder)
        struct.pack_into(">I", self.image, file.offset + 56 + 12, ROOT_ID)


def pascal(text: bytes, size: int) -> bytes:
    """A Pascal string that fills `size` bytes."""
    return bytes([len(text)]) + text.ljust(size - 1, b"\0")


def read_resource(fork: bytes, kind: bytes, number: int) -> bytes:
    data_start, map_start = struct.unpack_from(">II", fork)
    types = map_start + struct.unpack_from(">H", fork, map_start + 24)[0]
    for index in range(struct.unpack_from(">H", fork, types)[0] + 1):
        found, last, references = struct.unpack_from(">4sHH", fork, types + 2 + 8 * index)
        for reference in range(types + references, types + references + 12 * (last + 1), 12):
            if found == kind and struct.unpack_from(">h", fork, reference)[0] == number:
                at = data_start + (struct.unpack_from(">I", fork, reference + 4)[0] & 0xFFFFFF)
                return fork[at + 4:at + 4 + struct.unpack_from(">I", fork, at)[0]]
    raise ValueError(f"No resource {kind!r} {number}")


def resource_fork(resources: Dict[Tuple[bytes, int], bytes]) -> bytes:
    """A resource fork in which every resource has a type of its own."""
    data = b""
    types = struct.pack(">H", len(resources) - 1)
    references = b""
    for (kind, number), content in resources.items():
        types += struct.pack(">4sHH", kind, 0, 2 + 8 * len(resources) + len(references))
        references += struct.pack(">hhII", number, -1, len(data), 0)
        data += struct.pack(">I", len(content)) + content
    tables = types + references
    map_length = 28 + len(tables)
    header = struct.pack(">4I", 256, 256 + len(data), len(data), map_length)
    return header + bytes(240) + data + header + bytes(8) + struct.pack(">HH", 28, map_length) + tables


def alias_record(volume: Volume, file: CatalogFile) -> bytes:
    """An alias to a file in the root folder, as `NewAlias` of System 7 writes it: version 2, 150 bytes of fixed
    fields, then optional ones. Apple documents the record only as private, but its layout is the same in all
    systems. The Alias Manager finds the file by the disk's name and date and the file's folder and name."""
    path = volume.name + b":" + NAME.encode("mac_roman")
    fixed = struct.pack(">H28sI2sHI64sII4s4shhIH10x",
                        0,  # It is a file
                        pascal(volume.name, 28), volume.created, b"BD", 0,  # On a hard disk
                        ROOT_ID, pascal(NAME.encode("mac_roman"), 64), file.number, file.created, APPLICATION, CREATOR,
                        -1, -1, 0, 0)  # No path from the alias to the file
    extra = b""
    for tag, content in ((0, volume.name), (2, path)):  # Name of the folder, full path
        extra += struct.pack(">hH", tag, len(content)) + content + bytes(len(content) % 2)
    extra += struct.pack(">hH", -1, 0)
    return struct.pack(">4xHH", 8 + len(fixed) + len(extra), 2) + fixed + extra


def install(image: Path, program: Path, has_aliases: bool, place: Tuple[int, int], variant: str = 'B') -> None:
    renamed = image.with_name("program.bin")  # The file is called AfterTalkChat
    renamed.write_bytes(named(program.read_bytes(), NAME))
    _, fork = macbinary_forks(renamed.read_bytes())
    start = hfs_partition(image)
    with HFSDisk(image) as disk:
        disk.add_macbinary(":", renamed)
        if not has_aliases and variant == 'B':  # TEMPORARY variants
            # The Finder of System 6 puts a file that it sees for the first time back into the disk's window, so ours
            # has to look known. Then it gets its icon only when the Finder makes its Desktop file anew.
            disk._run("hdel", ":Desktop")
        print(disk.listing(":"))
    volume = Volume(bytearray(image.read_bytes()), start)
    now = int(time.time()) + MAC_EPOCH
    file = volume.set_dates(volume.file(ROOT_ID, NAME), now)
    image.write_bytes(volume.image)
    if has_aliases:
        alias = resource_fork({
            (b"alis", 0): alias_record(volume, file),
            # The Finder only learns the program's icon when it first sees the program.
            (b"ICN#", CUSTOM_ICON): read_resource(fork, b"ICN#", 128),
        })
        with HFSDisk(image) as disk:
            disk.add_file(":Desktop Folder:", NAME, b"", alias)
            print(disk.listing(":Desktop Folder:"))
        volume = Volume(bytearray(image.read_bytes()), start)
        link = volume.set_dates(volume.file(volume.folder(ROOT_ID, "Desktop Folder"), NAME), now)
        volume.image[link.offset + 4:link.offset + 12] = ALIAS_TO_APPLICATION + CREATOR
        volume.set_finder_info(link, IS_ALIAS | HAS_CUSTOM_ICON | INITED, place)
        volume.set_finder_info(file, HAS_BUNDLE)
    else:
        volume.set_finder_info(file, HAS_BUNDLE | IS_ON_DESK | (0 if variant == 'C' else INITED), place, ON_DESKTOP)
    image.write_bytes(volume.image)


def changes(before: bytes, after: bytes) -> bytes:
    """What differs, in the format of disk-changes.mjs."""
    if len(before) != len(after):
        raise ValueError("The disk has another size now")
    ranges: List[List[int]] = []
    for offset in range(0, len(before), BLOCK):
        if before[offset:offset + BLOCK] != after[offset:offset + BLOCK]:
            length = min(BLOCK, len(before) - offset)
            if ranges and sum(ranges[-1]) == offset:
                ranges[-1][1] += length
            else:
                ranges.append([offset, length])

    def content(disk: bytes) -> bytes:
        return b"".join(disk[offset:offset + length] for offset, length in ranges)

    header = {"diskBytes": len(before), "before": hashlib.sha256(content(before)).hexdigest(), "ranges": ranges}
    return gzip.compress(json.dumps(header).encode() + b"\n" + content(after), mtime=0)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("program", type=Path, help="AfterTalkChat.bin")
    parser.add_argument("output", type=Path, help="folder for the files with the changes")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    manifest = json.loads(MACHINES_JSON.read_text(encoding="utf-8"))
    with tempfile.TemporaryDirectory() as folder:
        for machine in manifest["machines"]:
            assets = machine["assets"]
            pristine = fetch_asset(manifest["defaultAssetBaseUrl"], assets["disk"], Path(folder))
            work = Path(folder) / "work.dsk"
            work.write_bytes(pristine.read_bytes())
            # Below the disk's icon, and the one that may be under it.
            place = (machine["screenHeight"] // 2 - 48, machine["screenWidth"] - 64)
            print(f"{machine['name']}:")
            install(work, args.program, not machine["id"].startswith("system-6"), place)
            result = changes(pristine.read_bytes(), work.read_bytes())
            target = args.output / Path(assets["diskChanges"]).name
            target.write_bytes(result)
            print(f"{target.name}: {len(result)} bytes\n")
            if machine["id"].startswith("system-6"):  # TEMPORARY
                for variant in "AC":
                    work.write_bytes(pristine.read_bytes())
                    install(work, args.program, False, place, variant)
                    (args.output / f"{variant}.gz").write_bytes(changes(pristine.read_bytes(), work.read_bytes()))


if __name__ == "__main__":
    main()

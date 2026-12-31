#!/usr/bin/env python3
"""End-to-end test: a Linux FUSE mount of a real `aft` file server, both compiled binaries.

Uses the mount the way programs do and judges results from the files on the server's disk.

    sudo python3 scripts/vm-lab/live_fuse_test.py --aft .build/debug/aft
"""

from __future__ import annotations

import argparse
import errno
import os
import random
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Callable, List

PORT = 5549
NAME_LIMIT = 31  # AFP 2.x


class Lab:
    def __init__(self, aft: Path, root: Path):
        self.aft = aft
        self.share, self.mnt = root / "share", root / "mnt"
        self.logs = root
        for folder in (self.share, self.mnt, root / "home"):
            folder.mkdir()
        self.env = {**os.environ, "HOME": str(root / "home")}
        self.server = self.start_server()
        self.mount = self.start_mount()

    def _spawn(self, log: str, *argv: str) -> subprocess.Popen:
        with self.logs.joinpath(log).open("ab") as out:
            return subprocess.Popen([str(self.aft), "--log-level", "debug", "afp", *argv],
                                    stdout=out, stderr=subprocess.STDOUT, env=self.env)

    def start_server(self) -> subprocess.Popen:
        log = self.logs / "server.log"
        seen = log.stat().st_size if log.exists() else 0
        server = self._spawn("server.log", "serve", "--tcp-only", "--tcp-host", "127.0.0.1", "--tcp-port", str(PORT),
                             "--no-bonjour", "--no-slp", "--volume", f"{self.share}:Share", "--guest-write")
        wait_until("the server to start", lambda: b"ready - listening" in log.read_bytes()[seen:])
        return server

    def start_mount(self) -> subprocess.Popen:
        mount = self._spawn("mount.log", "mount", "--host", "127.0.0.1", "--port", str(PORT), "--guest", str(self.mnt))
        wait_until("the volume to be mounted", lambda: os.path.ismount(self.mnt))
        return mount

    def restart_server(self) -> None:
        """Kill the server without warning, then start it again."""
        self.server.kill()
        self.server.wait()
        self.server = self.start_server()


def wait_until(what: str, check: Callable[[], object], timeout: float = 20) -> None:
    deadline = time.monotonic() + timeout
    while not check():
        if time.monotonic() > deadline:
            raise AssertionError(f"Timed out after {timeout:.0f}s waiting for {what}")
        time.sleep(0.05)


def error_of(action: Callable[[], object]) -> int:
    try:
        action()
    except OSError as error:
        return error.errno
    return 0


def payload(seed: int, size: int) -> bytes:
    return random.Random(seed).randbytes(size)


def test_read_and_write(lab: Lab) -> None:
    data = bytearray(payload(1, 5_000_001))
    (lab.mnt / "big").write_bytes(data)
    assert (lab.share / "big").read_bytes() == data
    with (lab.mnt / "big").open("r+b") as handle:
        handle.seek(1_234_567)
        handle.write(b"Z" * 70_000)
    data[1_234_567:1_304_567] = b"Z" * 70_000
    assert (lab.share / "big").read_bytes() == (lab.mnt / "big").read_bytes() == data
    small = lab.mnt / "small"
    small.write_bytes(b"one\n")
    with small.open("ab") as handle:
        handle.write(b"two\n")
    assert (lab.share / "small").read_bytes() == b"one\ntwo\n"
    os.truncate(small, 3)
    os.truncate(small, 6)
    assert small.read_bytes() == b"one\0\0\0"
    small.write_bytes(b"x")
    assert (lab.share / "small").read_bytes() == b"x"


def test_folders_and_names(lab: Lab) -> None:
    folder = lab.mnt / "folder"
    folder.mkdir()
    for index in range(150):
        (folder / f"file {index}").write_text(str(index))
    assert sorted(os.listdir(folder)) == sorted(os.listdir(lab.share / "folder"))
    assert all((folder / f"file {index}").read_text() == str(index) for index in range(150))
    assert error_of(folder.rmdir) == errno.ENOTEMPTY
    (lab.mnt / "new").write_bytes(b"new")
    (lab.mnt / "new").replace(folder / "file 0")
    assert (lab.share / "folder" / "file 0").read_bytes() == b"new" and not (lab.share / "new").exists()
    (folder / "file 1").unlink()
    assert not (lab.share / "folder" / "file 1").exists()
    too_long = lab.mnt / ("n" * (NAME_LIMIT + 1))
    assert error_of(lambda: too_long.write_bytes(b"")) == errno.ENAMETOOLONG
    assert error_of(lambda: (folder / "file 2").rename(too_long)) == errno.ENAMETOOLONG
    assert error_of(too_long.mkdir) == errno.ENAMETOOLONG
    (lab.mnt / ("n" * NAME_LIMIT)).write_bytes(b"")


def test_mac_attributes(lab: Lab) -> None:
    path = lab.mnt / "attributes"
    path.write_bytes(b"data")
    for name, value in {"user.com.apple.FinderInfo": b"TEXTttxt" + bytes(24),
                        "user.com.apple.ResourceFork": payload(2, 40_000)}.items():
        os.setxattr(path, name, value)
        assert os.getxattr(path, name) == value
    os.utime(path, (1e9, 1e9))
    assert os.stat(path).st_mtime == 1e9


def test_parallel_writers(lab: Lab) -> None:
    files = {f"parallel {seed}": payload(seed, 800_000) for seed in range(6)}
    threads = [threading.Thread(target=(lab.mnt / name).write_bytes, args=(data,)) for name, data in files.items()]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert all((lab.share / name).read_bytes() == data for name, data in files.items())


def test_server_killed(lab: Lab) -> None:
    (lab.mnt / "keep").write_bytes(payload(3, 900_000))
    lab.restart_server()
    assert (lab.mnt / "keep").read_bytes() == payload(3, 900_000), "reading after an idle restart"

    with (lab.mnt / "keep").open("rb", buffering=0) as handle:
        handle.read(10)
        lab.restart_server()
        handle.seek(600_000)
        assert handle.read(1000) == payload(3, 900_000)[600_000:601_000], "reading a file opened before the restart"

    # A write cut off by the restart must either finish or fail, never claim success with wrong contents.
    data, outcome, target = payload(4, 40_000_000), [], lab.share / "cut off"
    writer = threading.Thread(target=lambda: outcome.append(error_of(lambda: (lab.mnt / "cut off").write_bytes(data))))
    writer.start()
    wait_until("the write to be under way", lambda: target.exists() and target.stat().st_size > 5_000_000)
    lab.restart_server()
    writer.join(60)
    assert outcome, "the writer never returned"
    print(f"  Interrupted write: {errno.errorcode.get(outcome[0], 'finished')}")
    assert outcome[0] or target.read_bytes() == data, "the writer was told a damaged file is complete"

    (lab.mnt / "afterwards").write_bytes(b"fine")
    assert (lab.share / "afterwards").read_bytes() == b"fine"


def test_unmount_from_outside(lab: Lab) -> None:
    subprocess.run(["fusermount3", "-u", str(lab.mnt)], check=True)
    assert lab.mount.wait(10) == 0


# In order: each one uses the same mount, and the last removes it.
TESTS: List[Callable[[Lab], None]] = [test_read_and_write, test_folders_and_names, test_mac_attributes,
                                      test_parallel_writers, test_server_killed, test_unmount_from_outside]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aft", type=Path, required=True, help="the aft binary to test")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aft-fuse-") as folder:
        lab = Lab(args.aft.resolve(), Path(folder))
        try:
            for test in TESTS:
                started = time.monotonic()
                test(lab)
                print(f"PASS  fuse {test.__name__} ({time.monotonic() - started:.1f}s)", flush=True)
        except BaseException:
            print(f"FAIL  fuse {test.__name__}", flush=True)
            for log in ("server.log", "mount.log"):
                print(f"Last lines of {log}:", *lab.logs.joinpath(log).read_text(errors="replace").splitlines()[-40:], sep="\n")
            raise
        finally:
            for process in (lab.mount, lab.server):
                process.kill()
                process.wait()
            subprocess.run(["fusermount3", "-uz", str(lab.mnt)], stderr=subprocess.DEVNULL)
    return 0


if __name__ == "__main__":
    sys.exit(main())

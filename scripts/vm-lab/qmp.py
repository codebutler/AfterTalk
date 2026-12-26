"""Pure-Python QEMU Monitor Protocol (QMP) client & stdlib PPM-to-PNG converter."""

from __future__ import annotations

import json
import socket
import struct
import zlib
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


class QMPError(RuntimeError):
    """Raised when a QMP command fails or the protocol encounters an error."""


class QMPClient:
    """Minimal synchronous QMP client over a Unix domain socket (stdlib only)."""

    def __init__(self, socket_path: Path | str, timeout: float = 10.0) -> None:
        self.socket_path = Path(socket_path)
        self.timeout = timeout
        self._sock: Optional[socket.socket] = None
        self._buf = bytearray()
        self.greeting: Optional[Dict[str, Any]] = None
        self.events: List[Dict[str, Any]] = []

    def __enter__(self) -> "QMPClient":
        self.connect()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    def connect(self) -> Dict[str, Any]:
        """Connect to the QMP Unix socket, read greeting, and negotiate capabilities."""
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(str(self.socket_path))
        self._sock = sock
        self._buf.clear()
        self.events.clear()

        greeting = self._read_message()
        if "QMP" not in greeting:
            self.close()
            raise QMPError(f"Unexpected QMP greeting: {greeting!r}")
        self.greeting = greeting
        self.execute("qmp_capabilities")
        return greeting

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            finally:
                self._sock = None

    def _read_message(self) -> Dict[str, Any]:
        if self._sock is None:
            raise QMPError("QMP client is not connected")
        while True:
            newline_idx = self._buf.find(b"\n")
            if newline_idx != -1:
                line = bytes(self._buf[:newline_idx]).strip()
                del self._buf[: newline_idx + 1]
                if not line:
                    continue
                return json.loads(line.decode("utf-8"))
            chunk = self._sock.recv(4096)
            if not chunk:
                raise QMPError("QMP socket closed unexpectedly by peer")
            self._buf.extend(chunk)

    def execute(self, command: str, arguments: Optional[Dict[str, Any]] = None) -> Any:
        """Execute a QMP command and return the 'return' payload, buffering async events."""
        if self._sock is None:
            raise QMPError("QMP client is not connected")

        payload: Dict[str, Any] = {"execute": command}
        if arguments is not None:
            payload["arguments"] = arguments

        encoded = (json.dumps(payload) + "\r\n").encode("utf-8")
        self._sock.sendall(encoded)

        while True:
            msg = self._read_message()
            if "event" in msg:
                self.events.append(msg)
                continue
            if "error" in msg:
                err = msg["error"]
                raise QMPError(f"QMP error executing '{command}': {err.get('class')}: {err.get('desc')}")
            if "return" in msg:
                return msg["return"]
            raise QMPError(f"Unexpected QMP message while waiting for '{command}': {msg!r}")

    def query_status(self) -> Dict[str, Any]:
        return self.execute("query-status")

    def query_chardev(self) -> List[Dict[str, Any]]:
        return self.execute("query-chardev")

    def get_serial_pty(self, label: str = "serial0") -> Optional[str]:
        """Extract the allocated host PTY path (e.g. /dev/ttys004 or /dev/pts/3) for serial0."""
        for dev in self.query_chardev():
            if dev.get("label") == label:
                filename = str(dev.get("filename", ""))
                if filename.startswith("pty:"):
                    return filename[4:]
                return filename or None
        return None

    def screendump(self, ppm_path: Path | str) -> None:
        self.execute("screendump", {"filename": str(ppm_path)})

    def send_input_events(self, events: List[Dict[str, Any]]) -> None:
        self.execute("input-send-event", {"events": events})

    def send_key(self, qcode: str, down: bool) -> None:
        self.send_input_events([
            {
                "type": "key",
                "data": {
                    "down": bool(down),
                    "key": {"type": "qcode", "data": qcode},
                },
            }
        ])

    def tap_key(self, qcode: str) -> None:
        self.send_input_events([
            {"type": "key", "data": {"down": True, "key": {"type": "qcode", "data": qcode}}},
            {"type": "key", "data": {"down": False, "key": {"type": "qcode", "data": qcode}}},
        ])

    def send_mouse_click(self, x: int, y: int, button: str = "left") -> None:
        """Move pointer to absolute coordinates (0..32767) and click button."""
        self.send_input_events([
            {"type": "abs", "data": {"axis": "x", "value": int(x)}},
            {"type": "abs", "data": {"axis": "y", "value": int(y)}},
            {"type": "btn", "data": {"down": True, "button": button}},
            {"type": "btn", "data": {"down": False, "button": button}},
        ])

    def human_monitor_command(self, command_line: str) -> str:
        return str(self.execute("human-monitor-command", {"command-line": command_line}))

    def system_reset(self) -> None:
        self.execute("system_reset")

    def quit(self) -> None:
        self.execute("quit")


# ---------------------------------------------------------------------------
# Pure-Python stdlib PPM (P6) -> PNG converter (zero third-party dependencies)
# ---------------------------------------------------------------------------

def _png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type)
    crc = zlib.crc32(data, crc) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def _read_ppm_tokens(raw: bytes) -> Tuple[int, int, int, int]:
    """Parse binary P6 PPM header and return (width, height, maxval, pixel_offset)."""
    idx = 0
    n = len(raw)
    tokens: List[bytes] = []

    while len(tokens) < 4:
        while idx < n and raw[idx] in b" \t\r\n":
            idx += 1
        if idx >= n:
            raise ValueError("Truncated PPM header")
        if raw[idx] == ord("#"):
            while idx < n and raw[idx] != ord("\n"):
                idx += 1
            continue
        start = idx
        while idx < n and raw[idx] not in b" \t\r\n#":
            idx += 1
        tokens.append(raw[start:idx])

    if tokens[0] != b"P6":
        raise ValueError(f"Unsupported PPM magic {tokens[0]!r}; expected b'P6'")

    width = int(tokens[1])
    height = int(tokens[2])
    maxval = int(tokens[3])
    if width <= 0 or height <= 0:
        raise ValueError(f"Invalid PPM dimensions {width}x{height}")
    if maxval != 255:
        raise ValueError(f"Unsupported PPM maxval {maxval}; expected 255")

    # Exactly one whitespace byte separates maxval from raw RGB raster bytes
    if idx >= n or raw[idx] not in b" \t\r\n":
        raise ValueError("Malformed PPM header separator")
    pixel_offset = idx + 1
    expected_bytes = width * height * 3
    if len(raw) - pixel_offset < expected_bytes:
        raise ValueError(
            f"Truncated PPM pixel data: got {len(raw) - pixel_offset}, expected {expected_bytes}"
        )
    return width, height, maxval, pixel_offset


def ppm_bytes_to_png_bytes(ppm_data: bytes) -> bytes:
    """Convert raw P6 PPM bytes to lossless RGB PNG bytes using Python stdlib only."""
    width, height, _, offset = _read_ppm_tokens(ppm_data)
    stride = width * 3
    scanlines = bytearray()
    for row in range(height):
        start = offset + row * stride
        scanlines.append(0)  # PNG filter type 0 (None)
        scanlines.extend(ppm_data[start : start + stride])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)  # 8-bit RGB
    idat = zlib.compress(bytes(scanlines), level=6)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", idat)
        + _png_chunk(b"IEND", b"")
    )


def ppm_to_png(ppm_path: Path | str, png_path: Path | str) -> Path:
    """Convert a QEMU screendump PPM file to a PNG file."""
    src = Path(ppm_path)
    dst = Path(png_path)
    dst.parent.mkdir(parents=True, exist_ok=True)
    png_bytes = ppm_bytes_to_png_bytes(src.read_bytes())
    dst.write_bytes(png_bytes)
    return dst

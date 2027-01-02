#!/usr/bin/env python3
"""Orchestrator for AfterTalk's full-app Light & Dark interactive screenshot review tool.

Runs all headless offscreen Metal AfterTalkGUI capture passes, deduplicates and
organizes screenshots into `<output>/screenshots/{light,dark}/`, copies platform,
hero, and browser-admin captures, invokes `render_icons.py`, and injects the
dynamic `MANIFEST` and git commit info into `template.html`.

Uses Python 3 standard library only (no third-party dependencies required).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import html
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Optional


SCRIPT_DIR = Path(__file__).resolve().parent
TEMPLATE_PATH = SCRIPT_DIR / "template.html"
METADATA_PATH = SCRIPT_DIR / "metadata.json"
RENDER_ICONS_PATH = SCRIPT_DIR / "render_icons.py"


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def read_png_info(path: Path) -> dict[str, Any]:
    """Read PNG width, height (from IHDR) and byte size using stdlib only."""
    data = path.read_bytes()
    if len(data) < 24 or data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"Not a valid PNG file: {path}")
    width, height = struct.unpack(">II", data[16:24])
    return {
        "width": width,
        "height": height,
        "bytes": len(data),
    }


def get_git_info(repo_root: Path) -> tuple[str, str]:
    """Return (badge_text, commit_label) for the current repository HEAD."""
    def git(*args: str) -> str:
        proc = subprocess.run(
            ["git", *args],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
        )
        return proc.stdout.strip() if proc.returncode == 0 else ""

    sha = git("rev-parse", "--short=8", "HEAD") or "unknown"
    branch = git("rev-parse", "--abbrev-ref", "HEAD")
    if not branch or branch == "HEAD":
        branch = git("describe", "--tags", "--always") or "HEAD"
    dirty = bool(git("status", "--porcelain"))
    sha_display = f"{sha}-dirty" if dirty else sha
    return f"{branch} · {sha_display}", f"{branch} ({sha_display})"


def strip_numeric_prefix(stem: str) -> str:
    return re.sub(r"^\d+[a-z]?\d*-", "", stem)


def infer_screen_metadata(slug: str, pass_id: str, repo_root: Path) -> dict[str, Any]:
    """Smart fallback inference for newly added future ScreenshotCapture screens."""
    s = slug.lower()
    if s.startswith(("toolbar-", "customize-toolbar")):
        category = "Main & Toolbar"
    elif s.startswith("wizard-"):
        category = "Setup Assistant"
    elif s.startswith(("chooser-", "network-map-")):
        category = "Chooser & Network Map"
    elif s.startswith(("finder-", "quicklook-", "viewer-", "resource-viewer-", "resedit-", "disk-image-", "recursive-unpack-", "get-info", "mounted-volumes", "connection-info")):
        category = "File Browser & Previewers"
    elif s.startswith(("remote-management", "remote-client", "host-switcher", "add-admin-key", "trust-certificate", "remote-folder", "browser-admin")):
        category = "Remote Management & Browser Admin"
    elif s.startswith("settings-"):
        category = "Settings"
    elif s.startswith(("ana-", "timbuktu-", "program-linking", "script-editor")):
        category = "Remote Control & Program Linking"
    elif s.startswith(("appletalk-tools-", "laserwriter-utility", "helper-monitor", "packet-monitor")):
        category = "Network Tools & Diagnostics"
    elif s.startswith("activity-"):
        category = "Service Activity Monitors"
    elif s.startswith(("login", "change-password", "volume-select", "server-address", "progress-", "error-", "about-", "update-", "peers-", "mcp-agent-")):
        category = "Dialogs & Modals"
    elif s.startswith(("hero-", "platform-", "widget-")):
        category = "Hero, Platform & Gallery"
    elif s.startswith("icons-"):
        category = "Icons"
    else:
        category = "Other Captures"

    # Build a clean human title from the slug
    acronyms = {
        "afp": "AFP",
        "ana": "ANA",
        "arap": "ARAP",
        "aurp": "AURP",
        "clut": "CLUT",
        "curs": "CURS",
        "dlog": "DLOG",
        "gui": "GUI",
        "hfs": "HFS",
        "lan": "LAN",
        "lpr": "LPR",
        "ltoudp": "LToUDP",
        "macip": "MacIP",
        "macos": "macOS",
        "mcp": "MCP",
        "nbp": "NBP",
        "p2p": "P2P",
        "pict": "PICT",
        "ppc": "PPC",
        "snd": "snd",
        "styl": "styl",
        "tcp": "TCP",
        "tls": "TLS",
        "tofu": "TOFU",
        "ui": "UI",
        "vscode": "VS Code",
        "wasm": "WASM",
        "68k": "68K",
    }
    words = []
    for part in slug.split("-"):
        low = part.lower()
        words.append(acronyms.get(low, part.capitalize()))
    title = " ".join(words)

    # Best-effort Swift source hint
    sources = []
    cap_dir = repo_root / "Sources/AfterTalkGUI/Utilities/ScreenshotCapture"
    if cap_dir.is_dir():
        for swift_file in sorted(cap_dir.glob("*.swift")):
            try:
                if slug in swift_file.read_text(encoding="utf-8", errors="ignore"):
                    sources.append(str(swift_file.relative_to(repo_root)))
                    break
            except OSError:
                continue
    if not sources:
        sources = [f"Sources/AfterTalkGUI/Utilities/ScreenshotCapture/ ({pass_id})"]

    return {
        "slug": slug,
        "category": category,
        "title": title,
        "sources": sources,
    }


def discover_extra_capture_passes(
    repo_root: Path,
    known_envs: set[str],
    skip_envs: set[str],
) -> list[dict[str, Any]]:
    """Auto-discover any newly added AFTERTALK_*_CAPTURE env vars in ScreenshotCapture.swift."""
    cap_swift = repo_root / "Sources/AfterTalkGUI/Utilities/ScreenshotCapture/ScreenshotCapture.swift"
    if not cap_swift.exists():
        return []
    src = cap_swift.read_text(encoding="utf-8", errors="ignore")
    found = re.findall(r'environment\["(AFTERTALK_[A-Z0-9_]+)"\]\s*==\s*"1"', src)
    extra: list[dict[str, Any]] = []
    for env_name in found:
        if env_name in known_envs or env_name in skip_envs:
            continue
        if not env_name.endswith("_CAPTURE"):
            continue
        pass_id = env_name.removeprefix("AFTERTALK_").removesuffix("_CAPTURE").lower().replace("_", "-")
        extra.append({
            "id": f"auto-{pass_id}",
            "env": env_name,
            "mode": "per_theme",
            "files": {},
        })
    return extra


# ---------------------------------------------------------------------------
# Headless capture execution
# ---------------------------------------------------------------------------

def make_headless_env(capture_dir: Path, home_dir: Path, extra_env: dict[str, str]) -> dict[str, str]:
    """Build a strictly headless offscreen Metal environment with isolated $HOME."""
    env = os.environ.copy()
    # Explicitly strip any visible-window override or stray capture triggers
    for k in list(env.keys()):
        if k.startswith("AFTERTALK_"):
            del env[k]
    env["HOME"] = str(home_dir)
    env["AFTERTALK_CAPTURE_DIR"] = str(capture_dir)
    env["AFTERTALK_FORCE_ACTIVE"] = "1"
    env["AFTERTALK_NO_TELEMETRY"] = "1"
    env.update(extra_env)
    return env


def run_gui_invocation(
    binary: Path,
    capture_dir: Path,
    home_dir: Path,
    extra_env: dict[str, str],
    extra_args: Optional[list[str]] = None,
    timeout_sec: int = 180,
) -> tuple[int, str]:
    capture_dir.mkdir(parents=True, exist_ok=True)
    home_dir.mkdir(parents=True, exist_ok=True)
    env = make_headless_env(capture_dir, home_dir, extra_env)
    cmd = [str(binary)] + (extra_args or [])
    try:
        proc = subprocess.run(
            cmd,
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout_sec,
        )
        combined = (proc.stdout or "") + ("\n" + proc.stderr if proc.stderr else "")
        return proc.returncode, combined
    except subprocess.TimeoutExpired as exc:
        return 124, f"Timed out after {timeout_sec}s: {exc}"


def collect_pass_outputs(
    pass_cfg: dict[str, Any],
    capture_dir: Path,
    forced_theme: Optional[str],
    out_light: Path,
    out_dark: Path,
    discovered_meta: dict[str, dict[str, Any]],
    known_screens: dict[str, dict[str, Any]],
    repo_root: Path,
) -> tuple[int, set[tuple[str, str]]]:
    """Copy and deduplicate PNG outputs from a capture pass into screenshots/{light,dark}/.

    Returns `(copied_count, emitted_pairs)` where `emitted_pairs` contains every
    `(theme, slug)` tuple emitted during this pass.
    """
    files_map: dict[str, Any] = pass_cfg.get("files", {})
    copied = 0
    emitted: set[tuple[str, str]] = set()

    png_files = sorted(capture_dir.rglob("*.png"))
    for png in png_files:
        rel = png.relative_to(capture_dir)
        parts = rel.parts
        filename = png.name

        # 1. Exact filename override in pass config
        if filename in files_map:
            mapping = files_map[filename]
            if mapping is None:
                continue
            if isinstance(mapping, dict):
                slug = mapping["slug"]
                theme = mapping["theme"]
            else:
                slug = mapping
                theme = forced_theme or "light"
        else:
            # 2. Infer theme from directory or filename suffix
            subdir_theme: Optional[str] = None
            if len(parts) >= 2 and parts[0] in ("light", "dark"):
                subdir_theme = parts[0]

            stem = png.stem
            suffix_theme: Optional[str] = None
            if stem.endswith("-light"):
                suffix_theme = "light"
                base_stem = stem[:-6]
            elif stem.endswith("-dark"):
                suffix_theme = "dark"
                base_stem = stem[:-5]
            else:
                base_stem = stem

            theme = subdir_theme or suffix_theme or forced_theme or "light"

            if base_stem in files_map:
                mapping = files_map[base_stem]
                if mapping is None:
                    continue
                if isinstance(mapping, dict):
                    slug = mapping["slug"]
                    theme = mapping.get("theme", theme)
                else:
                    slug = mapping
            else:
                # 3. Auto-discover new/unlisted screen!
                slug = strip_numeric_prefix(base_stem)
                if not slug:
                    continue
                if slug not in known_screens and slug not in discovered_meta:
                    discovered_meta[slug] = infer_screen_metadata(slug, pass_cfg["id"], repo_root)

        norm_theme = "dark" if theme == "dark" else "light"
        dest_dir = out_dark if norm_theme == "dark" else out_light
        dest = dest_dir / f"{slug}.png"
        shutil.copy2(png, dest)
        copied += 1
        emitted.add((norm_theme, slug))

    return copied, emitted


def execute_capture_job(
    job: dict[str, Any],
    binary: Path,
    scratch_root: Path,
) -> dict[str, Any]:
    """Worker function executing one headless AfterTalkGUI capture invocation."""
    t0 = time.monotonic()
    pass_cfg = job["pass_cfg"]
    theme = job["theme"]  # None for dual passes, "light" or "dark" for per_theme
    label = f"{pass_cfg['id']}" + (f" ({theme})" if theme else "")

    job_dir = scratch_root / f"{pass_cfg['id']}_{theme or 'dual'}"
    cap_dir = job_dir / "cap"
    home_dir = job_dir / "home"

    extra_env: dict[str, str] = dict(pass_cfg.get("extra_env") or {})
    if pass_cfg.get("env"):
        extra_env[pass_cfg["env"]] = "1"
    if theme:
        extra_env["AFTERTALK_APPEARANCE"] = theme

    rc, log = run_gui_invocation(binary, cap_dir, home_dir, extra_env)
    elapsed = time.monotonic() - t0
    return {
        "label": label,
        "pass_cfg": pass_cfg,
        "theme": theme,
        "cap_dir": cap_dir,
        "rc": rc,
        "log": log,
        "elapsed": elapsed,
    }


def capture_widget_gallery(
    binary: Path,
    scratch_root: Path,
    out_light: Path,
    out_dark: Path,
) -> tuple[int, set[tuple[str, str]], int]:
    """Capture Platinum CDEF/WDEF Widget Gallery headlessly in Light and Dark. The last result counts failures."""
    count = 0
    failures = 0
    emitted: set[tuple[str, str]] = set()
    for theme, dest_dir in (("light", out_light), ("dark", out_dark)):
        job_dir = scratch_root / f"widget-gallery_{theme}"
        cap_dir = job_dir / "cap"
        home_dir = job_dir / "home"
        out_png = cap_dir / "widget-gallery.png"
        rc, log = run_gui_invocation(
            binary,
            cap_dir,
            home_dir,
            {"AFTERTALK_APPEARANCE": theme},
            extra_args=["--widget-gallery", "--widget-gallery-out", str(out_png), "--widget-gallery-exit"],
        )
        if rc == 0 and out_png.exists():
            shutil.copy2(out_png, dest_dir / "widget-gallery.png")
            count += 1
            emitted.add((theme, "widget-gallery"))
        else:
            failures += 1
            print(f"  [warn] widget-gallery ({theme}) rc={rc}", file=sys.stderr)
            if log.strip():
                print("\n".join(log.strip().splitlines()[-10:]), file=sys.stderr)
    return count, emitted, failures


def capture_wasm_browser_admin(
    repo_root: Path,
    scratch_root: Path,
    out_light: Path,
    out_dark: Path,
) -> tuple[bool, set[tuple[str, str]]]:
    """Rebuild AfterTalkGUI.wasm via Docker and capture live Browser /admin/ Light & Dark."""
    # build-wasm-gui.sh --docker copies outputs into /work/<rel-out>, so stage under repo_root
    rel_wasm_dist = Path(".build-wasm-gui") / "review-dist"
    wasm_dist = repo_root / rel_wasm_dist
    admin_shots = scratch_root / "admin-shots"
    wasm_dist.mkdir(parents=True, exist_ok=True)
    admin_shots.mkdir(parents=True, exist_ok=True)
    emitted: set[tuple[str, str]] = set()

    try:
        print("==> [--with-wasm] Building AfterTalkGUI.wasm via Docker...")
        build_cmd = [
            str(repo_root / "scripts/build-wasm-gui.sh"),
            "--debug",
            "--docker",
            str(rel_wasm_dist),
        ]
        proc = subprocess.run(build_cmd, cwd=str(repo_root))
        if proc.returncode != 0:
            print("WARNING: build-wasm-gui.sh --docker failed; falling back to committed browser-admin PNGs.", file=sys.stderr)
            return False, emitted

        # admin-boot.js imports `${assetBase}/gui-host.js` while build-wasm-gui.sh emits `main.js`
        main_js = wasm_dist / "main.js"
        gui_host_js = wasm_dist / "gui-host.js"
        if main_js.exists() and not gui_host_js.exists():
            shutil.copy2(main_js, gui_host_js)

        verify_script = repo_root / "scripts/wasm/admin/verify-admin-browser.mjs"
        if not verify_script.exists():
            print(f"WARNING: Missing {verify_script}; falling back to committed browser-admin PNGs.", file=sys.stderr)
            return False, emitted

        print("==> [--with-wasm] Capturing live Browser /admin/ Light & Dark via headless Chromium...")
        env = os.environ.copy()
        env["DEMO_DIST_DIR"] = str(wasm_dist)
        env["ADMIN_SHOT_DIR"] = str(admin_shots)

        # Auto-discover cached Playwright / Chromium if not explicitly configured
        if not env.get("PLAYWRIGHT_PATH"):
            npx_cache = Path.home() / ".npm" / "_npx"
            if npx_cache.is_dir():
                for cand in sorted(npx_cache.glob("*/node_modules/playwright")):
                    if cand.is_dir():
                        env["PLAYWRIGHT_PATH"] = str(cand)
                        break
        if not env.get("CHROMIUM_PATH"):
            pw_cache = Path.home() / "Library" / "Caches" / "ms-playwright"
            if pw_cache.is_dir():
                shells = sorted(pw_cache.glob("chromium_headless_shell-*/**/chrome-headless-shell"), reverse=True)
                if shells:
                    env["CHROMIUM_PATH"] = str(shells[0])

        proc = subprocess.run(["node", str(verify_script)], cwd=str(repo_root), env=env)
        if proc.returncode != 0:
            print("WARNING: verify-admin-browser.mjs failed; falling back to committed browser-admin PNGs.", file=sys.stderr)
            return False, emitted

        copied = 0
        for slug in ("browser-admin-pair", "browser-admin-connected"):
            for theme, dest_dir in (("light", out_light), ("dark", out_dark)):
                src = admin_shots / f"{slug}-{theme}.png"
                if src.exists():
                    shutil.copy2(src, dest_dir / f"{slug}.png")
                    copied += 1
                    emitted.add((theme, slug))
        print(f"==> [--with-wasm] Captured {copied} live Browser /admin/ PNGs")
        return copied == 4, emitted
    finally:
        shutil.rmtree(wasm_dist, ignore_errors=True)
        # Clean empty parent .build-wasm-gui if we created it
        parent_wasm = repo_root / ".build-wasm-gui"
        if parent_wasm.is_dir():
            try:
                next(parent_wasm.iterdir())
            except StopIteration:
                parent_wasm.rmdir()


# ---------------------------------------------------------------------------
# Website screenshot & icon synchronization (--sync-website)
# ---------------------------------------------------------------------------

def _crop_png_stdlib(src: Path, dst: Path, pad_px: int) -> None:
    """Pure-stdlib RGBA/RGB 8-bit PNG cropper (fallback when Pillow is unavailable)."""
    import zlib

    data = src.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"Invalid PNG: {src}")
    pos = 8
    idat = bytearray()
    w = h = bd = ct = 0
    while pos < len(data):
        ln, typ = struct.unpack(">I4s", data[pos:pos + 8])
        chunk = data[pos + 8:pos + 8 + ln]
        pos += 12 + ln
        if typ == b"IHDR":
            w, h, bd, ct = struct.unpack(">IIBB", chunk[:10])
        elif typ == b"IDAT":
            idat.extend(chunk)
        elif typ == b"IEND":
            break
    if bd != 8 or ct not in (2, 6):
        raise ValueError(f"Unsupported PNG format (bd={bd}, ct={ct}) in {src}; install Pillow or uv")
    bpp = 3 if ct == 2 else 4
    stride = w * bpp
    raw = zlib.decompress(bytes(idat))
    rows: list[bytearray] = []
    prev = bytearray(stride)
    idx = 0
    for _ in range(h):
        flt = raw[idx]
        idx += 1
        row = bytearray(raw[idx:idx + stride])
        idx += stride
        if flt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif flt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif flt == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif flt == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        rows.append(row)
        prev = row

    nw, nh = w - pad_px * 2, h - pad_px * 2
    if nw <= 0 or nh <= 0:
        raise ValueError(f"Image {src} ({w}x{h}) too small for pad_px={pad_px}")
    tl = (rows[0][0], rows[0][1], rows[0][2])
    if not (abs(tl[0] - 102) <= 25 and abs(tl[1] - 102) <= 25 and abs(tl[2] - 153) <= 25):
        raise ValueError(f"{src} missing expected offscreen lavender backdrop at (0,0): {tl}")
    out_raw = bytearray()
    x0, x1 = pad_px * bpp, (w - pad_px) * bpp
    for y in range(pad_px, h - pad_px):
        out_raw.append(0)
        out_raw.extend(rows[y][x0:x1])

    def make_chunk(typ: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(typ + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + typ + payload + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", nw, nh, 8, ct, 0, 0, 0)
    png_bytes = (
        b"\x89PNG\r\n\x1a\n"
        + make_chunk(b"IHDR", ihdr)
        + make_chunk(b"IDAT", zlib.compress(bytes(out_raw), level=9))
        + make_chunk(b"IEND", b"")
    )
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_bytes(png_bytes)


def batch_crop_pngs(pairs: list[tuple[Path, Path]], pad_px: int) -> None:
    """Crop `pad_px` from every edge of each (src, dst) PNG pair and save optimized PNGs."""
    if not pairs:
        return
    if pad_px <= 0:
        for src, dst in pairs:
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
        return

    crop_script = (
        "import json, sys\n"
        "from pathlib import Path\n"
        "from PIL import Image\n"
        "pad = int(sys.argv[1])\n"
        "items = json.loads(sys.stdin.read())\n"
        "for src_s, dst_s in items:\n"
        "    im = Image.open(src_s)\n"
        "    w, h = im.size\n"
        "    if w <= pad * 2 or h <= pad * 2:\n"
        "        raise ValueError(f'{src_s} ({w}x{h}) too small for pad={pad}')\n"
        "    tl = im.getpixel((0, 0))[:3]\n"
        "    if not (abs(tl[0] - 102) <= 25 and abs(tl[1] - 102) <= 25 and abs(tl[2] - 153) <= 25):\n"
        "        raise ValueError(f'{src_s} missing expected offscreen lavender backdrop at (0,0): {tl}')\n"
        "    cropped = im.crop((pad, pad, w - pad, h - pad))\n"
        "    Path(dst_s).parent.mkdir(parents=True, exist_ok=True)\n"
        "    cropped.save(dst_s, 'PNG', optimize=True)\n"
    )
    payload = json.dumps([[str(s), str(d)] for s, d in pairs])

    has_pil = subprocess.run([sys.executable, "-c", "import PIL"], capture_output=True).returncode == 0
    if has_pil:
        cmd = [sys.executable, "-c", crop_script, str(pad_px)]
    elif shutil.which("uv"):
        cmd = ["uv", "run", "--with", "pillow", "python3", "-c", crop_script, str(pad_px)]
    else:
        for src, dst in pairs:
            _crop_png_stdlib(src, dst, pad_px)
        return

    proc = subprocess.run(cmd, input=payload, text=True, capture_output=True)
    if proc.returncode != 0:
        raise RuntimeError(f"PNG batch crop failed:\n{proc.stderr or proc.stdout}")


def _atomic_replace_file(src: Path, dst: Path) -> None:
    """Copy `src` to a temporary sibling of `dst` and atomically `os.replace` into place."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{dst.name}.", suffix=".tmp", dir=str(dst.parent))
    tmp_path = Path(tmp_name)
    try:
        os.close(fd)
        shutil.copy2(src, tmp_path)
        os.replace(tmp_path, dst)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def sync_website_assets(
    repo_root: Path,
    out_light: Path,
    out_dark: Path,
    metadata: dict[str, Any],
    with_wasm: bool,
    wasm_captured: bool,
    emitted_captures: set[tuple[str, str]],
) -> int:
    """Sync freshly captured Light & Dark GUI screenshots and shared icons into website/public/.

    Validates all inventory rules, current-run emitted `(theme, slug)` pairs,
    Browser Admin (`--with-wasm`) status, and image dimensions upfront, then
    stages and verifies all cropped/prepared PNGs in a temporary staging
    directory before replacing any tracked files in `website/public/`.
    """
    cfg = metadata.get("website_sync")
    if not cfg:
        print("ERROR: metadata.json is missing 'website_sync' configuration.", file=sys.stderr)
        return 1

    pad_px = int(cfg.get("crop_offscreen_pad_px", 56))
    external_preserved = set(cfg.get("external_preserved", []))
    metal_gui: dict[str, str] = dict(cfg.get("metal_gui", {}))
    wasm_admin: dict[str, str] = dict(cfg.get("wasm_admin", {}))
    icons_skip = set(cfg.get("icons_skip", []))

    web_light = repo_root / "website" / "public" / "gui" / "light"
    web_dark = repo_root / "website" / "public" / "gui" / "dark"
    if not web_light.is_dir() or not web_dark.is_dir():
        print(f"ERROR: Website GUI screenshot directories not found under {repo_root / 'website/public/gui'}", file=sys.stderr)
        return 1

    # ------------------------------------------------------------------
    # Phase 1: Upfront validation (zero writes to website/public/)
    # ------------------------------------------------------------------

    # 1a. Validate committed website PNG inventory (ignore gitignored prepare.mjs hero copies `aftertalk-*.png`)
    light_files = {p.name for p in web_light.glob("*.png") if not p.name.startswith("aftertalk-")}
    dark_files = {p.name for p in web_dark.glob("*.png") if not p.name.startswith("aftertalk-")}
    if light_files != dark_files:
        only_l = sorted(light_files - dark_files)
        only_d = sorted(dark_files - light_files)
        print(f"ERROR: website/public/gui Light/Dark mismatch! only_light={only_l}, only_dark={only_d}", file=sys.stderr)
        return 1

    all_mapped = set(metal_gui.keys()) | set(wasm_admin.keys()) | external_preserved
    unmapped = sorted(light_files - all_mapped)
    if unmapped:
        print(
            "ERROR: Unmapped committed GUI screenshot(s) found in website/public/gui/{light,dark}/.\n"
            "Add them to 'website_sync.metal_gui' (or 'external_preserved') in scripts/screenshot-review/metadata.json:\n  - "
            + "\n  - ".join(unmapped),
            file=sys.stderr,
        )
        return 1

    validation_errors: list[str] = []
    missing_or_stale: list[str] = []

    def check_emitted_pair(
        web_name: str,
        slug: str,
        require_pad_margin: bool,
    ) -> Optional[tuple[Path, Path, dict[str, Any], dict[str, Any]]]:
        l_src = out_light / f"{slug}.png"
        d_src = out_dark / f"{slug}.png"
        pair_ok = True
        for theme, src in (("light", l_src), ("dark", d_src)):
            if (theme, slug) not in emitted_captures:
                if src.exists():
                    missing_or_stale.append(
                        f"{web_name} -> ({theme}, {slug}) [stale: file exists in output dir from an earlier run, not emitted in this run]"
                    )
                else:
                    missing_or_stale.append(
                        f"{web_name} -> ({theme}, {slug}) [missing: not emitted in this run]"
                    )
                pair_ok = False
            elif not src.exists():
                missing_or_stale.append(
                    f"{web_name} -> ({theme}, {slug}) [missing: emitted capture file disappeared at {src}]"
                )
                pair_ok = False
        if not pair_ok:
            return None

        try:
            l_info = read_png_info(l_src)
        except (OSError, ValueError) as exc:
            validation_errors.append(f"Invalid PNG for {web_name} (light/{slug}.png): {exc}")
            return None
        try:
            d_info = read_png_info(d_src)
        except (OSError, ValueError) as exc:
            validation_errors.append(f"Invalid PNG for {web_name} (dark/{slug}.png): {exc}")
            return None

        if l_info["width"] <= 0 or l_info["height"] <= 0 or d_info["width"] <= 0 or d_info["height"] <= 0:
            validation_errors.append(
                f"Zero-sized PNG for {web_name} ({slug}): "
                f"light={l_info['width']}x{l_info['height']}, dark={d_info['width']}x{d_info['height']}"
            )
            return None

        if (l_info["width"], l_info["height"]) != (d_info["width"], d_info["height"]):
            validation_errors.append(
                f"Light/Dark dimension mismatch for {web_name} ({slug}): "
                f"light={l_info['width']}x{l_info['height']} vs dark={d_info['width']}x{d_info['height']}"
            )
            return None

        if require_pad_margin and pad_px > 0:
            if l_info["width"] <= pad_px * 2 or l_info["height"] <= pad_px * 2:
                validation_errors.append(
                    f"Image too small to crop {pad_px}px padding for {web_name} ({slug}): "
                    f"{l_info['width']}x{l_info['height']}"
                )
                return None

        return l_src, d_src, l_info, d_info

    # 1b. Validate --with-wasm Browser /admin/ capture status & sources upfront
    wasm_sources: list[tuple[str, str, Path, Path, tuple[int, int]]] = []
    if with_wasm:
        if not wasm_captured:
            validation_errors.append(
                "--with-wasm was requested with --sync-website, but Browser /admin/ capture failed."
            )
        for web_name, slug in sorted(wasm_admin.items()):
            checked = check_emitted_pair(web_name, slug, require_pad_margin=False)
            if checked is not None:
                l_src, d_src, l_info, _ = checked
                wasm_sources.append((web_name, slug, l_src, d_src, (l_info["width"], l_info["height"])))

    # 1c. Validate all Metal GUI Light & Dark pairs upfront
    metal_sources: list[tuple[str, str, Path, Path, tuple[int, int]]] = []
    for web_name, slug in sorted(metal_gui.items()):
        checked = check_emitted_pair(web_name, slug, require_pad_margin=True)
        if checked is not None:
            l_src, d_src, l_info, _ = checked
            expected_w = l_info["width"] - (pad_px * 2 if pad_px > 0 else 0)
            expected_h = l_info["height"] - (pad_px * 2 if pad_px > 0 else 0)
            metal_sources.append((web_name, slug, l_src, d_src, (expected_w, expected_h)))

    # 1d. Validate shared icon sync candidates upfront
    src_icons_dir = repo_root / "Sources" / "AfterTalkGUI" / "Resources" / "Icons"
    web_icons_dir = repo_root / "website" / "public" / "icons"
    icon_updates: list[tuple[Path, Path, str]] = []
    icons_checked = 0
    if src_icons_dir.is_dir() and web_icons_dir.is_dir():
        for web_icon in sorted(web_icons_dir.glob("*.png")):
            if web_icon.name in icons_skip:
                continue
            src_icon = src_icons_dir / web_icon.name
            if not src_icon.exists():
                continue
            icons_checked += 1
            try:
                src_bytes = src_icon.read_bytes()
                web_bytes = web_icon.read_bytes()
            except OSError as exc:
                validation_errors.append(f"Failed to read shared icon {web_icon.name}: {exc}")
                continue
            if web_bytes != src_bytes:
                try:
                    info = read_png_info(src_icon)
                    if info["width"] <= 0 or info["height"] <= 0:
                        raise ValueError("zero dimensions")
                except (OSError, ValueError) as exc:
                    validation_errors.append(f"Invalid shared icon PNG {src_icon}: {exc}")
                    continue
                icon_updates.append((src_icon, web_icon, web_icon.name))

    if missing_or_stale or validation_errors:
        if missing_or_stale:
            print(
                "ERROR: Missing or stale captured PNG source(s) required for --sync-website:\n  - "
                + "\n  - ".join(missing_or_stale),
                file=sys.stderr,
            )
        if validation_errors:
            print(
                "ERROR: Website sync validation failed (no files in website/public/ were modified):\n  - "
                + "\n  - ".join(validation_errors),
                file=sys.stderr,
            )
        return 1

    # ------------------------------------------------------------------
    # Phase 2: Stage & verify all outputs in a temporary directory
    # ------------------------------------------------------------------
    print(f"==> [--sync-website] Staging and validating {len(metal_sources)} Metal Light & Dark pairs (pad={pad_px}px)...")
    with tempfile.TemporaryDirectory(prefix="aftertalk-sync-stage-") as stage_tmp:
        stage_root = Path(stage_tmp)
        stage_light = stage_root / "gui" / "light"
        stage_dark = stage_root / "gui" / "dark"
        stage_icons = stage_root / "icons"
        stage_light.mkdir(parents=True, exist_ok=True)
        stage_dark.mkdir(parents=True, exist_ok=True)
        stage_icons.mkdir(parents=True, exist_ok=True)

        staged_crop_tasks: list[tuple[Path, Path]] = []
        for web_name, _slug, l_src, d_src, _expected_dims in metal_sources:
            staged_crop_tasks.append((l_src, stage_light / web_name))
            staged_crop_tasks.append((d_src, stage_dark / web_name))

        try:
            batch_crop_pngs(staged_crop_tasks, pad_px)
        except Exception as exc:
            print(
                f"ERROR: Staged PNG crop failed (no files in website/public/ were modified): {exc}",
                file=sys.stderr,
            )
            return 1

        # Verify every staged Metal GUI output PNG
        staging_errors: list[str] = []
        commit_ops: list[tuple[Path, Path]] = []
        for web_name, slug, _l_src, _d_src, expected_dims in metal_sources:
            s_light = stage_light / web_name
            s_dark = stage_dark / web_name
            if not s_light.exists() or not s_dark.exists():
                staging_errors.append(f"Staged Metal output missing for {web_name} ({slug})")
                continue
            try:
                sl_info = read_png_info(s_light)
                sd_info = read_png_info(s_dark)
            except (OSError, ValueError) as exc:
                staging_errors.append(f"Invalid staged Metal PNG for {web_name} ({slug}): {exc}")
                continue
            if (sl_info["width"], sl_info["height"]) != expected_dims or (sd_info["width"], sd_info["height"]) != expected_dims:
                staging_errors.append(
                    f"Staged dimension mismatch for {web_name} ({slug}): "
                    f"expected={expected_dims[0]}x{expected_dims[1]}, "
                    f"light={sl_info['width']}x{sl_info['height']}, dark={sd_info['width']}x{sd_info['height']}"
                )
                continue
            commit_ops.append((s_light, web_light / web_name))
            commit_ops.append((s_dark, web_dark / web_name))

        # Stage & verify Browser /admin/ WASM screenshots when --with-wasm was requested
        wasm_synced = 0
        for web_name, slug, l_src, d_src, expected_dims in wasm_sources:
            s_light = stage_light / web_name
            s_dark = stage_dark / web_name
            try:
                shutil.copy2(l_src, s_light)
                shutil.copy2(d_src, s_dark)
                sl_info = read_png_info(s_light)
                sd_info = read_png_info(s_dark)
            except (OSError, ValueError) as exc:
                staging_errors.append(f"Failed staging WASM screenshot {web_name} ({slug}): {exc}")
                continue
            if (sl_info["width"], sl_info["height"]) != expected_dims or (sd_info["width"], sd_info["height"]) != expected_dims:
                staging_errors.append(
                    f"Staged WASM dimension mismatch for {web_name} ({slug}): "
                    f"expected={expected_dims[0]}x{expected_dims[1]}, "
                    f"light={sl_info['width']}x{sl_info['height']}, dark={sd_info['width']}x{sd_info['height']}"
                )
                continue
            commit_ops.append((s_light, web_light / web_name))
            commit_ops.append((s_dark, web_dark / web_name))
            wasm_synced += 2

        # Stage & verify updated shared icons
        icons_updated: list[str] = []
        for src_icon, web_icon, icon_name in icon_updates:
            s_icon = stage_icons / icon_name
            try:
                shutil.copy2(src_icon, s_icon)
                info = read_png_info(s_icon)
                if info["width"] <= 0 or info["height"] <= 0:
                    raise ValueError("zero dimensions")
            except (OSError, ValueError) as exc:
                staging_errors.append(f"Failed staging shared icon {icon_name}: {exc}")
                continue
            commit_ops.append((s_icon, web_icon))
            icons_updated.append(icon_name)

        if staging_errors:
            print(
                "ERROR: Staged output validation failed (no files in website/public/ were modified):\n  - "
                + "\n  - ".join(staging_errors),
                file=sys.stderr,
            )
            return 1

        # ------------------------------------------------------------------
        # Phase 3: Commit all validated staged outputs into website/public/
        # ------------------------------------------------------------------
        for staged_path, final_dst in commit_ops:
            _atomic_replace_file(staged_path, final_dst)

    print(
        f"==> [--sync-website] Sync complete:\n"
        f"    Metal GUI screenshots synced : {len(metal_gui)} pairs ({len(metal_gui) * 2} PNGs)\n"
        f"    Browser /admin/ WASM synced  : {wasm_synced // 2} pairs ({wasm_synced} PNGs)"
        + ("" if with_wasm else "  (pass --with-wasm to rebuild & refresh browser-admin*.png)")
        + f"\n    External platform preserved  : {len(external_preserved)} pairs ({', '.join(sorted(external_preserved))})\n"
        f"    Shared website icons checked : {icons_checked} ({len(icons_updated)} updated"
        + (f": {', '.join(icons_updated)}" if icons_updated else ", all already in sync")
        + ")"
    )
    return 0


def run_icons_renderer(repo_root: Path, out_dir: Path) -> None:
    """Invoke render_icons.py using native Python+Pillow or `uv run --with pillow`."""
    has_pil = subprocess.run(
        [sys.executable, "-c", "import PIL"],
        capture_output=True,
    ).returncode == 0

    if has_pil:
        cmd = [sys.executable, str(RENDER_ICONS_PATH), "--repo-root", str(repo_root), "--output-dir", str(out_dir)]
    elif shutil.which("uv"):
        cmd = [
            "uv", "run", "--with", "pillow", "python3",
            str(RENDER_ICONS_PATH), "--repo-root", str(repo_root), "--output-dir", str(out_dir),
        ]
    else:
        # Let render_icons.py print its clear missing-Pillow notice and exit cleanly
        cmd = [sys.executable, str(RENDER_ICONS_PATH), "--repo-root", str(repo_root), "--output-dir", str(out_dir)]

    proc = subprocess.run(cmd, cwd=str(repo_root))
    if proc.returncode != 0:
        print(f"WARNING: render_icons.py exited with status {proc.returncode}", file=sys.stderr)


# ---------------------------------------------------------------------------
# Manifest assembly & HTML generation
# ---------------------------------------------------------------------------

def build_manifest(
    out_dir: Path,
    metadata: dict[str, Any],
    discovered_meta: dict[str, dict[str, Any]],
    icons_only: bool,
) -> list[dict[str, Any]]:
    light_dir = out_dir / "screenshots" / "light"
    dark_dir = out_dir / "screenshots" / "dark"
    category_order: list[str] = list(metadata.get("category_order", []))
    known_screens: dict[str, dict[str, Any]] = dict(metadata.get("screens", {}))

    # Merge any dynamically generated icon plates from icons-manifest.json
    icons_manifest_path = out_dir / "screenshots" / "icons-manifest.json"
    if icons_manifest_path.exists():
        try:
            for item in json.loads(icons_manifest_path.read_text(encoding="utf-8")):
                slug = item["slug"]
                if slug not in known_screens:
                    known_screens[slug] = {
                        "slug": slug,
                        "category": item.get("category", "Icons"),
                        "title": item.get("title", slug),
                        "sources": item.get("sources", []),
                    }
        except (OSError, json.JSONDecodeError):
            pass

    # Merge newly auto-discovered non-icon screens
    for slug, info in discovered_meta.items():
        if slug not in known_screens:
            known_screens[slug] = info

    # Collect all actually generated slugs on disk
    present_slugs: set[str] = set()
    for d in (light_dir, dark_dir):
        if d.is_dir():
            for p in d.glob("*.png"):
                if icons_only and not p.stem.startswith("icons-"):
                    continue
                present_slugs.add(p.stem)

    # Order: curated order first, then auto-discovered alphabetically; grouped by category_order
    curated_index = {slug: idx for idx, slug in enumerate(known_screens.keys())}
    cat_index = {cat: idx for idx, cat in enumerate(category_order)}

    entries: list[dict[str, Any]] = []
    for slug in present_slugs:
        meta = known_screens.get(slug) or infer_screen_metadata(slug, "unknown", out_dir)
        light_png = light_dir / f"{slug}.png"
        dark_png = dark_dir / f"{slug}.png"

        def make_ref(theme: str, p: Path) -> Optional[dict[str, Any]]:
            if not p.exists():
                return None
            info = read_png_info(p)
            return {
                "rel": f"./screenshots/{theme}/{p.name}",
                "abs": str(p.resolve()),
                "width": info["width"],
                "height": info["height"],
                "bytes": info["bytes"],
            }

        light_ref = make_ref("light", light_png)
        dark_ref = make_ref("dark", dark_png)
        if not light_ref and not dark_ref:
            continue

        entries.append({
            "slug": slug,
            "category": meta["category"],
            "title": meta["title"],
            "sources": meta.get("sources", []),
            "light": light_ref,
            "dark": dark_ref,
            "other": None,
        })

    entries.sort(
        key=lambda e: (
            cat_index.get(e["category"], len(cat_index)),
            curated_index.get(e["slug"], 10_000_000),
            e["slug"],
        )
    )
    return entries


def write_review_html(out_dir: Path, repo_root: Path, manifest: list[dict[str, Any]]) -> Path:
    template = TEMPLATE_PATH.read_text(encoding="utf-8")
    badge_text, commit_label = get_git_info(repo_root)

    manifest_json = json.dumps(manifest, indent=2, ensure_ascii=False)
    # Prevent accidental `</script>` closing tag inside embedded JSON
    manifest_json = manifest_json.replace("</", "<\\/")

    rendered = template
    rendered = rendered.replace("__REPO_COMMIT_BADGE__", html.escape(badge_text))
    rendered = rendered.replace("__MANIFEST_JSON__", manifest_json)
    rendered = rendered.replace("__REPO_COMMIT_LABEL__", json.dumps(commit_label))

    out_html = out_dir / "aftertalk-screenshot-review.html"
    out_html.write_text(rendered, encoding="utf-8")
    return out_html


# ---------------------------------------------------------------------------
# Main CLI
# ---------------------------------------------------------------------------

def main() -> int:
    parser = argparse.ArgumentParser(
        description="Generate AfterTalk's full-app Light & Dark interactive screenshot review HTML."
    )
    parser.add_argument("--repo-root", type=Path, required=True, help="Repository root directory")
    parser.add_argument("--output", type=Path, required=True, help="Output directory for review HTML & screenshots")
    parser.add_argument("--binary", type=Path, default=None, help="Path to compiled AfterTalkGUI binary")
    parser.add_argument("--icons-only", action="store_true", help="Only render Icons plates and HTML")
    parser.add_argument("--no-icons", action="store_true", help="Skip Icons plate rendering")
    parser.add_argument("--with-wasm", action="store_true", help="Rebuild AfterTalkGUI.wasm via Docker and capture live Browser /admin/")
    parser.add_argument("--sync-website", action="store_true", help="Sync captured Light & Dark GUI screenshots and shared icons into website/public/")
    parser.add_argument("--jobs", type=int, default=3, help="Max concurrent headless AfterTalkGUI capture passes (default: 3)")
    args = parser.parse_args()

    if args.icons_only and args.sync_website:
        print("ERROR: --icons-only cannot be combined with --sync-website.", file=sys.stderr)
        return 1

    repo_root = args.repo_root.resolve()
    out_dir = args.output.resolve()
    out_light = out_dir / "screenshots" / "light"
    out_dark = out_dir / "screenshots" / "dark"
    out_light.mkdir(parents=True, exist_ok=True)
    out_dark.mkdir(parents=True, exist_ok=True)
    # The page shows every picture in these folders, so those of an earlier run must go first.
    for folder in (out_light, out_dark):
        for old in folder.glob("icons-*.png" if args.icons_only else "*.png"):
            old.unlink()
    (out_dir / "screenshots" / "icons-manifest.json").unlink(missing_ok=True)
    failures = 0

    metadata = json.loads(METADATA_PATH.read_text(encoding="utf-8"))
    known_screens: dict[str, dict[str, Any]] = metadata.get("screens", {})
    discovered_meta: dict[str, dict[str, Any]] = {}
    emitted_captures: set[tuple[str, str]] = set()
    wasm_captured = False

    if not args.icons_only:
        if args.binary is None or not args.binary.exists():
            print(f"ERROR: AfterTalkGUI binary not found at {args.binary}", file=sys.stderr)
            return 1
        binary = args.binary.resolve()

        capture_passes: list[dict[str, Any]] = list(metadata.get("capture_passes", []))
        known_envs = {p["env"] for p in capture_passes if p.get("env")}
        skip_envs = set(metadata.get("skip_auto_discovery_envs", []))
        extra_passes = discover_extra_capture_passes(repo_root, known_envs, skip_envs)
        if extra_passes:
            print(f"==> Auto-discovered {len(extra_passes)} new capture sequence(s): {[p['env'] for p in extra_passes]}")
            capture_passes.extend(extra_passes)

        # Build list of individual headless invocations
        jobs: list[dict[str, Any]] = []
        for pass_cfg in capture_passes:
            if pass_cfg.get("mode") == "dual":
                jobs.append({"pass_cfg": pass_cfg, "theme": None})
            else:
                jobs.append({"pass_cfg": pass_cfg, "theme": "light"})
                jobs.append({"pass_cfg": pass_cfg, "theme": "dark"})

        print(f"==> Running {len(jobs)} headless offscreen Metal capture passes (jobs={max(1, args.jobs)})...", flush=True)
        total_copied = 0

        with tempfile.TemporaryDirectory(prefix="aftertalk-review-") as tmp:
            scratch_root = Path(tmp)
            max_workers = max(1, min(args.jobs, len(jobs)))

            with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
                future_map = {
                    pool.submit(execute_capture_job, job, binary, scratch_root): job
                    for job in jobs
                }
                for fut in concurrent.futures.as_completed(future_map):
                    res = fut.result()
                    copied, pass_emitted = collect_pass_outputs(
                        pass_cfg=res["pass_cfg"],
                        capture_dir=res["cap_dir"],
                        forced_theme=res["theme"],
                        out_light=out_light,
                        out_dark=out_dark,
                        discovered_meta=discovered_meta,
                        known_screens=known_screens,
                        repo_root=repo_root,
                    )
                    total_copied += copied
                    if res["rc"] == 0:
                        emitted_captures.update(pass_emitted)
                    status = "ok" if res["rc"] == 0 else f"rc={res['rc']}"
                    print(f"  [{status}] {res['label']:<32s} {copied:3d} PNGs ({res['elapsed']:.1f}s)")
                    if res["rc"] != 0:
                        failures += 1
                        tail = "\n".join(res["log"].strip().splitlines()[-12:])
                        if tail:
                            print(f"    --- tail of {res['label']} ---\n{tail}", file=sys.stderr)

            # Capture Platinum CDEF/WDEF Widget Gallery (Light & Dark)
            print("==> Capturing Platinum Widget Gallery (Light & Dark)...")
            wg_count, wg_emitted, wg_failures = capture_widget_gallery(binary, scratch_root, out_light, out_dark)
            total_copied += wg_count
            emitted_captures.update(wg_emitted)
            failures += wg_failures
            print(f"  [{'failed' if wg_failures else 'ok'}] widget-gallery                     {wg_count:3d} PNGs")

            # Copy static committed hero / platform / browser-admin assets (intentionally NOT added to emitted_captures)
            static_copied = 0
            for slug, paths in metadata.get("static_assets", {}).items():
                for theme, dest_dir in (("light", out_light), ("dark", out_dark)):
                    rel_src = paths.get(theme)
                    if not rel_src:
                        continue
                    src_file = repo_root / rel_src
                    if src_file.exists():
                        shutil.copy2(src_file, dest_dir / f"{slug}.png")
                        static_copied += 1
            print(f"==> Copied {static_copied} committed hero/platform/browser-admin PNGs")

            # Optional live WASM rebuild + headless Chrome capture for Browser /admin/
            if args.with_wasm:
                wasm_captured, wasm_emitted = capture_wasm_browser_admin(repo_root, scratch_root, out_light, out_dark)
                emitted_captures.update(wasm_emitted)

        if failures > 0:
            print(f"WARNING: {failures} capture pass(es) exited non-zero (see stderr above).", file=sys.stderr)

    # Optional website screenshot & shared icon synchronization
    if args.sync_website:
        sync_rc = sync_website_assets(
            repo_root=repo_root,
            out_light=out_light,
            out_dark=out_dark,
            metadata=metadata,
            with_wasm=args.with_wasm,
            wasm_captured=wasm_captured,
            emitted_captures=emitted_captures,
        )
        if sync_rc != 0:
            return sync_rc

    # Render Light & Dark Platinum Icon Inspection Plates
    if not args.no_icons:
        print("==> Rendering Light & Dark Platinum Icon Inspection Plates...", flush=True)
        run_icons_renderer(repo_root, out_dir)

    # Build final MANIFEST and inject into template.html
    manifest = build_manifest(out_dir, metadata, discovered_meta, icons_only=args.icons_only)
    out_html = write_review_html(out_dir, repo_root, manifest)

    light_count = sum(1 for m in manifest if m["light"])
    dark_count = sum(1 for m in manifest if m["dark"])
    print(
        f"==> Generated {out_html}\n"
        f"    {len(manifest)} screens ({light_count} Light, {dark_count} Dark)"
    )
    if discovered_meta:
        print(f"    Auto-discovered {len(discovered_meta)} new screen(s): {sorted(discovered_meta.keys())}")
    if failures > 0:
        print(f"ERROR: {failures} capture pass(es) failed, so the page lacks their screens.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

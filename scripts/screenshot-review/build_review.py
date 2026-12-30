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
) -> int:
    """Copy and deduplicate PNG outputs from a capture pass into screenshots/{light,dark}/."""
    files_map: dict[str, Any] = pass_cfg.get("files", {})
    copied = 0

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

        dest_dir = out_dark if theme == "dark" else out_light
        dest = dest_dir / f"{slug}.png"
        shutil.copy2(png, dest)
        copied += 1

    return copied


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
) -> int:
    """Capture Platinum CDEF/WDEF Widget Gallery headlessly in Light and Dark."""
    count = 0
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
        else:
            print(f"  [warn] widget-gallery ({theme}) rc={rc}", file=sys.stderr)
            if log.strip():
                print("\n".join(log.strip().splitlines()[-10:]), file=sys.stderr)
    return count


def capture_wasm_browser_admin(
    repo_root: Path,
    scratch_root: Path,
    out_light: Path,
    out_dark: Path,
) -> bool:
    """Rebuild AfterTalkGUI.wasm via Docker and capture live Browser /admin/ Light & Dark."""
    wasm_dist = scratch_root / "wasm-dist"
    admin_shots = scratch_root / "admin-shots"
    wasm_dist.mkdir(parents=True, exist_ok=True)
    admin_shots.mkdir(parents=True, exist_ok=True)

    print("==> [--with-wasm] Building AfterTalkGUI.wasm via Docker...")
    build_cmd = [
        str(repo_root / "scripts/build-wasm-gui.sh"),
        "--docker",
        str(wasm_dist),
    ]
    proc = subprocess.run(build_cmd, cwd=str(repo_root))
    if proc.returncode != 0:
        print("WARNING: build-wasm-gui.sh --docker failed; falling back to committed browser-admin PNGs.", file=sys.stderr)
        return False

    # admin-boot.js imports `${assetBase}/gui-host.js` while build-wasm-gui.sh emits `main.js`
    main_js = wasm_dist / "main.js"
    gui_host_js = wasm_dist / "gui-host.js"
    if main_js.exists() and not gui_host_js.exists():
        shutil.copy2(main_js, gui_host_js)

    verify_script = repo_root / "scripts/wasm/admin/verify-admin-browser.mjs"
    if not verify_script.exists():
        print(f"WARNING: Missing {verify_script}; falling back to committed browser-admin PNGs.", file=sys.stderr)
        return False

    print("==> [--with-wasm] Capturing live Browser /admin/ Light & Dark via headless Chromium...")
    env = os.environ.copy()
    env["DEMO_DIST_DIR"] = str(wasm_dist)
    env["ADMIN_SHOT_DIR"] = str(admin_shots)
    proc = subprocess.run(["node", str(verify_script)], cwd=str(repo_root), env=env)
    if proc.returncode != 0:
        print("WARNING: verify-admin-browser.mjs failed; falling back to committed browser-admin PNGs.", file=sys.stderr)
        return False

    copied = 0
    for slug in ("browser-admin-pair", "browser-admin-connected"):
        for theme, dest_dir in (("light", out_light), ("dark", out_dark)):
            src = admin_shots / f"{slug}-{theme}.png"
            if src.exists():
                shutil.copy2(src, dest_dir / f"{slug}.png")
                copied += 1
    print(f"==> [--with-wasm] Captured {copied} live Browser /admin/ PNGs")
    return copied > 0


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
    parser.add_argument("--jobs", type=int, default=3, help="Max concurrent headless AfterTalkGUI capture passes (default: 3)")
    args = parser.parse_args()

    repo_root = args.repo_root.resolve()
    out_dir = args.output.resolve()
    out_light = out_dir / "screenshots" / "light"
    out_dark = out_dir / "screenshots" / "dark"
    out_light.mkdir(parents=True, exist_ok=True)
    out_dark.mkdir(parents=True, exist_ok=True)

    metadata = json.loads(METADATA_PATH.read_text(encoding="utf-8"))
    known_screens: dict[str, dict[str, Any]] = metadata.get("screens", {})
    discovered_meta: dict[str, dict[str, Any]] = {}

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
        failures = 0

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
                    copied = collect_pass_outputs(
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
                    status = "ok" if res["rc"] == 0 else f"rc={res['rc']}"
                    print(f"  [{status}] {res['label']:<32s} {copied:3d} PNGs ({res['elapsed']:.1f}s)")
                    if res["rc"] != 0:
                        failures += 1
                        tail = "\n".join(res["log"].strip().splitlines()[-12:])
                        if tail:
                            print(f"    --- tail of {res['label']} ---\n{tail}", file=sys.stderr)

            # Capture Platinum CDEF/WDEF Widget Gallery (Light & Dark)
            print("==> Capturing Platinum Widget Gallery (Light & Dark)...")
            wg_count = capture_widget_gallery(binary, scratch_root, out_light, out_dark)
            total_copied += wg_count
            print(f"  [ok] widget-gallery                     {wg_count:3d} PNGs")

            # Copy static committed hero / platform / browser-admin assets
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
                capture_wasm_browser_admin(repo_root, scratch_root, out_light, out_dark)

        if failures > 0:
            print(f"WARNING: {failures} capture pass(es) exited non-zero (see stderr above).", file=sys.stderr)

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
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

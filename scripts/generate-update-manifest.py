#!/usr/bin/env python3
"""Generate AfterTalk's `latest.json` update manifest and Sparkle 2 `appcast.xml`.

Used by `.github/workflows/release.yml` on every tagged release (and covered by
unit tests in `Tests/AfterTalkClientTests/UpdateSystemTests.swift`). Uses Python
3 standard library only so it runs anywhere with zero external dependencies.
"""

from __future__ import annotations

import argparse
import datetime as dt
import email.utils
import fnmatch
import hashlib
import json
import os
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Dict, Optional, Tuple

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"

# The first match counts, so the CLI tarballs come before the wider desktop pattern.
# Maps asset filename glob -> UpdateAssetKey in Sources/AfterTalkClient/Update/UpdateManifest.swift.
ASSET_PATTERNS: Tuple[Tuple[str, str], ...] = (
    ("AfterTalk-*-macOS.dmg", "macos-dmg"),
    ("aftertalk_*_amd64.deb", "debian-apt-amd64"),
    ("aftertalk_*_arm64.deb", "debian-apt-arm64"),
    ("aftertalk-cli_*_amd64.deb", "debian-apt-cli-amd64"),
    ("aftertalk-cli_*_arm64.deb", "debian-apt-cli-arm64"),
    ("AfterTalk-*-linux-x86_64.AppImage", "linux-appimage-x86_64"),
    ("AfterTalk-*-linux-aarch64.AppImage", "linux-appimage-aarch64"),
    ("AfterTalk-*-linux-x86_64.AppImage.zsync", "linux-appimage-zsync-x86_64"),
    ("AfterTalk-*-linux-aarch64.AppImage.zsync", "linux-appimage-zsync-aarch64"),
    ("AfterTalk-CLI-*-linux-x86_64.tar.gz", "linux-cli-tarball-x86_64"),
    ("AfterTalk-CLI-*-linux-aarch64.tar.gz", "linux-cli-tarball-aarch64"),
    ("AfterTalk-*-linux-x86_64.tar.gz", "linux-tarball-x86_64"),
    ("AfterTalk-*-linux-aarch64.tar.gz", "linux-tarball-aarch64"),
)


def parse_sha256sums(path: Path) -> Dict[str, str]:
    """Parse a GNU `sha256sum` file into `{filename: lowercase_hex_digest}`."""
    result: Dict[str, str] = {}
    if not path.is_file():
        return result
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) != 2:
            continue
        digest, name = parts[0].lower(), parts[1].lstrip("*").strip()
        if len(digest) == 64:
            result[os.path.basename(name)] = digest
    return result


def compute_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_published_at(raw: Optional[str]) -> dt.datetime:
    if not raw:
        return dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
    normalized = raw.strip()
    if normalized.endswith("Z"):
        normalized = normalized[:-1] + "+00:00"
    parsed = dt.datetime.fromisoformat(normalized)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc).replace(microsecond=0)


MAX_NOTES_LINES = 20

# One line of GitHub's generated notes: "* feat(gui): add a thing by @someone in https://github.com/…/pull/1".
GENERATED_NOTE = re.compile(
    r"[*-] (?P<type>[a-z]+)(?:\([^)]*\))?!?: (?P<title>.+) by @\S+ in https://\S+"
)


def concise_generated_notes(text: str) -> list[str]:
    """What is new for a user in GitHub's generated notes: first the features, then the fixes.

    The other kinds of change, such as tests and documents, are left out.
    """
    titles: Dict[str, list[str]] = {"feat": [], "fix": [], "perf": []}
    for line in text.splitlines():
        match = GENERATED_NOTE.fullmatch(line.strip())
        if match and match["type"] in titles:
            title = match["title"]
            titles[match["type"]].append(f"• {title[0].upper()}{title[1:]}")
    lines = titles["feat"] + titles["fix"] + titles["perf"]
    if len(lines) > MAX_NOTES_LINES:
        more = len(lines) - (MAX_NOTES_LINES - 1)
        lines = lines[: MAX_NOTES_LINES - 1] + [f"• And {more} more changes"]
    return lines


def extract_concise_notes(notes_path: Optional[Path], version: str) -> str:
    """Turn release notes text into clean bullet lines suitable for dialogs and CLI."""
    if not notes_path or not notes_path.is_file():
        return f"AfterTalk {version} release."
    lines = concise_generated_notes(notes_path.read_text(encoding="utf-8"))
    if lines:
        return "\n".join(lines)
    for raw in notes_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith(("#", "```", "**Full Changelog**")):
            continue
        if line.startswith("- ") or line.startswith("* "):
            line = "• " + line[2:].strip()
        lines.append(line)
        if len(lines) >= MAX_NOTES_LINES:
            break
    return "\n".join(lines) if lines else f"AfterTalk {version} release."


def match_asset_key(filename: str) -> Optional[str]:
    for pattern, key in ASSET_PATTERNS:
        if fnmatch.fnmatch(filename, pattern):
            return key
    return None


def build_appcast_xml(
    *,
    version: str,
    build_number: str,
    tag: str,
    repo: str,
    published_at: dt.datetime,
    dmg_url: str,
    dmg_size: int,
    ed_signature: Optional[str],
    min_system_version: str,
    release_url: str,
    release_notes: str,
) -> bytes:
    """Build a standards-compliant Sparkle 2 RSS 2.0 `appcast.xml` using ElementTree."""
    ET.register_namespace("sparkle", SPARKLE_NS)
    ET.register_namespace("dc", DC_NS)

    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "AfterTalk Updates"
    ET.SubElement(channel, "link").text = f"https://github.com/{repo}/releases"
    ET.SubElement(channel, "description").text = "Signed release updates for AfterTalk for macOS."
    ET.SubElement(channel, "language").text = "en"

    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"AfterTalk {version}"
    ET.SubElement(item, "link").text = release_url
    ET.SubElement(item, "pubDate").text = email.utils.format_datetime(published_at, usegmt=True)
    ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = build_number
    ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = min_system_version
    ET.SubElement(item, f"{{{SPARKLE_NS}}}releaseNotesLink").text = release_url
    if release_notes:
        ET.SubElement(item, "description").text = release_notes

    enclosure_attrs = {
        "url": dmg_url,
        "length": str(dmg_size),
        "type": "application/octet-stream",
    }
    if ed_signature:
        enclosure_attrs[f"{{{SPARKLE_NS}}}edSignature"] = ed_signature
    ET.SubElement(item, "enclosure", enclosure_attrs)

    ET.indent(rss, space="  ")
    return ET.tostring(rss, encoding="utf-8", xml_declaration=True) + b"\n"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Generate latest.json and Sparkle appcast.xml")
    parser.add_argument("--tag", required=True, help="Release tag (e.g. v1.3.0)")
    parser.add_argument("--version", required=True, help="Release version without leading v (e.g. 1.3.0)")
    parser.add_argument("--repo", default="codebutler/AfterTalk", help="GitHub owner/repo")
    parser.add_argument("--assets-dir", required=True, help="Directory containing release assets")
    parser.add_argument("--notes-file", default=None, help="Optional release notes markdown/text file")
    parser.add_argument("--output-manifest", required=True, help="Output path for latest.json")
    parser.add_argument("--output-appcast", default=None, help="Optional output path for Sparkle appcast.xml")
    parser.add_argument("--build-number", default=None, help="CFBundleVersion / sparkle:version (default: version)")
    parser.add_argument("--min-system-version", default="26.0", help="sparkle:minimumSystemVersion")
    parser.add_argument("--sparkle-signature", default=None, help="Sparkle EdDSA signature string")
    parser.add_argument("--sparkle-signature-file", default=None, help="File containing Sparkle EdDSA signature")
    parser.add_argument("--allow-unsigned-appcast", action="store_true", help="Write appcast.xml even without EdDSA signature (testing only)")
    parser.add_argument("--published-at", default=None, help="Optional ISO 8601 UTC timestamp")
    args = parser.parse_args(argv)

    assets_dir = Path(args.assets_dir)
    if not assets_dir.is_dir():
        print(f"Error: assets directory not found: {assets_dir}", file=sys.stderr)
        return 1

    published_at = parse_published_at(args.published_at)
    published_iso = published_at.strftime("%Y-%m-%dT%H:%M:%SZ")
    release_url = f"https://github.com/{args.repo}/releases/tag/{args.tag}"
    download_base = f"https://github.com/{args.repo}/releases/download/{args.tag}"
    checksums = parse_sha256sums(assets_dir / "SHA256SUMS.txt")
    release_notes = extract_concise_notes(Path(args.notes_file) if args.notes_file else None, args.version)

    downloads: Dict[str, Dict[str, object]] = {}
    dmg_info: Optional[Tuple[str, int]] = None

    for entry in sorted(assets_dir.iterdir(), key=lambda p: p.name):
        if not entry.is_file():
            continue
        key = match_asset_key(entry.name)
        if not key:
            continue
        size = entry.stat().st_size
        sha256 = checksums.get(entry.name) or compute_sha256(entry)
        url = f"{download_base}/{entry.name}"
        downloads[key] = {
            "url": url,
            "sha256": sha256,
            "size": size,
        }
        if key == "macos-dmg":
            dmg_info = (url, size)

    ed_signature = (args.sparkle_signature or "").strip()
    if not ed_signature and args.sparkle_signature_file:
        sig_path = Path(args.sparkle_signature_file)
        if sig_path.is_file():
            ed_signature = sig_path.read_text(encoding="utf-8").strip()

    appcast_written = False
    if args.output_appcast:
        if dmg_info is None:
            print("Warning: macOS .dmg asset not found; skipping Sparkle appcast.xml generation.", file=sys.stderr)
        elif not ed_signature and not args.allow_unsigned_appcast:
            print("Warning: SPARKLE_PRIVATE_ED_KEY signature not present; skipping Sparkle appcast.xml generation.", file=sys.stderr)
        else:
            dmg_url, dmg_size = dmg_info
            # Strip pre-release suffix for sparkle:shortVersionString if numeric bundle version is used
            build_number = (args.build_number or args.version).strip()
            appcast_bytes = build_appcast_xml(
                version=args.version,
                build_number=build_number,
                tag=args.tag,
                repo=args.repo,
                published_at=published_at,
                dmg_url=dmg_url,
                dmg_size=dmg_size,
                ed_signature=ed_signature or None,
                min_system_version=args.min_system_version,
                release_url=release_url,
                release_notes=release_notes,
            )
            out_appcast = Path(args.output_appcast)
            out_appcast.parent.mkdir(parents=True, exist_ok=True)
            out_appcast.write_bytes(appcast_bytes)
            appcast_written = True
            print(f"Wrote Sparkle appcast: {out_appcast}")

    if appcast_written:
        downloads["appcast"] = {
            "url": f"{download_base}/appcast.xml",
        }

    manifest = {
        "schemaVersion": 1,
        "version": args.version,
        "tag": args.tag,
        "publishedAt": published_iso,
        "releaseURL": release_url,
        "releaseNotes": release_notes,
        "downloads": downloads,
    }

    out_manifest = Path(args.output_manifest)
    out_manifest.parent.mkdir(parents=True, exist_ok=True)
    out_manifest.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"Wrote update manifest: {out_manifest} ({len(downloads)} assets)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))

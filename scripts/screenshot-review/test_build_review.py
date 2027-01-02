#!/usr/bin/env python3
"""Unit tests for per-run emitted capture tracking and atomic website sync in build_review.py."""

from __future__ import annotations

import contextlib
import io
import json
import struct
import sys
import tempfile
import unittest
import unittest.mock
import zlib
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import build_review  # noqa: E402


def make_solid_png(
    width: int,
    height: int,
    border_rgb: tuple[int, int, int] = (102, 102, 153),
    center_rgb: tuple[int, int, int] = (220, 220, 220),
    pad_px: int = 0,
) -> bytes:
    """Create a valid 8-bit RGBA PNG in memory using Python stdlib only."""
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # Filter type 0 (None)
        in_y = pad_px <= y < (height - pad_px)
        for x in range(width):
            in_x = pad_px <= x < (width - pad_px)
            r, g, b = center_rgb if (in_x and in_y) else border_rgb
            raw.extend((r, g, b, 255))

    def chunk(typ: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(typ + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + typ + payload + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), level=6))
        + chunk(b"IEND", b"")
    )


def snapshot_tree(root: Path) -> dict[str, bytes]:
    """Snapshot every regular file under `root` as relative_path -> bytes."""
    snap: dict[str, bytes] = {}
    for p in sorted(root.rglob("*")):
        if p.is_file():
            snap[str(p.relative_to(root))] = p.read_bytes()
    return snap


class SyncWebsiteAssetsTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="test-build-review-")
        self.root = Path(self._tmp.name)
        self.repo_root = self.root / "repo"
        self.out_light = self.root / "review" / "screenshots" / "light"
        self.out_dark = self.root / "review" / "screenshots" / "dark"
        self.web_public = self.repo_root / "website" / "public"
        self.web_light = self.web_public / "gui" / "light"
        self.web_dark = self.web_public / "gui" / "dark"
        self.web_icons = self.web_public / "icons"
        self.src_icons = self.repo_root / "Sources" / "AfterTalkGUI" / "Resources" / "Icons"

        for d in (self.out_light, self.out_dark, self.web_light, self.web_dark, self.web_icons, self.src_icons):
            d.mkdir(parents=True, exist_ok=True)

        self.pad_px = 4
        self.metadata = {
            "website_sync": {
                "crop_offscreen_pad_px": self.pad_px,
                "external_preserved": ["external-only.png"],
                "metal_gui": {
                    "alpha.png": "screen-alpha",
                    "beta.png": "screen-beta",
                },
                "wasm_admin": {
                    "browser-admin-pair.png": "browser-admin-pair",
                },
                "icons_skip": ["skipped_32.png"],
            }
        }

        # Seed existing committed website files (distinct bytes from new captures)
        old_metal = make_solid_png(12, 10, border_rgb=(10, 20, 30), center_rgb=(10, 20, 30))
        old_wasm = make_solid_png(20, 14, border_rgb=(40, 50, 60), center_rgb=(40, 50, 60))
        old_ext = make_solid_png(16, 16, border_rgb=(70, 80, 90), center_rgb=(70, 80, 90))
        old_icon = make_solid_png(8, 8, border_rgb=(1, 2, 3), center_rgb=(1, 2, 3))
        new_icon = make_solid_png(8, 8, border_rgb=(200, 100, 50), center_rgb=(200, 100, 50))
        old_skipped_icon = make_solid_png(8, 8, border_rgb=(9, 9, 9), center_rgb=(9, 9, 9))
        new_skipped_icon = make_solid_png(8, 8, border_rgb=(250, 250, 250), center_rgb=(250, 250, 250))

        for theme_dir in (self.web_light, self.web_dark):
            (theme_dir / "alpha.png").write_bytes(old_metal)
            (theme_dir / "beta.png").write_bytes(old_metal)
            (theme_dir / "browser-admin-pair.png").write_bytes(old_wasm)
            (theme_dir / "external-only.png").write_bytes(old_ext)

        (self.web_icons / "shared_32.png").write_bytes(old_icon)
        (self.src_icons / "shared_32.png").write_bytes(new_icon)
        (self.web_icons / "skipped_32.png").write_bytes(old_skipped_icon)
        (self.src_icons / "skipped_32.png").write_bytes(new_skipped_icon)

        # Write valid captured Metal & WASM PNGs into reused review output dir
        self.fresh_light_alpha = make_solid_png(
            20, 18, border_rgb=(102, 102, 153), center_rgb=(240, 240, 240), pad_px=self.pad_px
        )
        self.fresh_dark_alpha = make_solid_png(
            20, 18, border_rgb=(102, 102, 153), center_rgb=(40, 40, 44), pad_px=self.pad_px
        )
        self.fresh_light_beta = make_solid_png(
            24, 16, border_rgb=(102, 102, 153), center_rgb=(235, 235, 240), pad_px=self.pad_px
        )
        self.fresh_dark_beta = make_solid_png(
            24, 16, border_rgb=(102, 102, 153), center_rgb=(32, 32, 38), pad_px=self.pad_px
        )
        self.fresh_light_wasm = make_solid_png(30, 20, border_rgb=(245, 245, 245), center_rgb=(245, 245, 245))
        self.fresh_dark_wasm = make_solid_png(30, 20, border_rgb=(30, 30, 35), center_rgb=(30, 30, 35))

        (self.out_light / "screen-alpha.png").write_bytes(self.fresh_light_alpha)
        (self.out_dark / "screen-alpha.png").write_bytes(self.fresh_dark_alpha)
        (self.out_light / "screen-beta.png").write_bytes(self.fresh_light_beta)
        (self.out_dark / "screen-beta.png").write_bytes(self.fresh_dark_beta)
        (self.out_light / "browser-admin-pair.png").write_bytes(self.fresh_light_wasm)
        (self.out_dark / "browser-admin-pair.png").write_bytes(self.fresh_dark_wasm)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _run_sync(
        self,
        *,
        with_wasm: bool,
        wasm_captured: bool,
        emitted_captures: set[tuple[str, str]],
    ) -> tuple[int, str, str]:
        out_buf = io.StringIO()
        err_buf = io.StringIO()
        with contextlib.redirect_stdout(out_buf), contextlib.redirect_stderr(err_buf):
            rc = build_review.sync_website_assets(
                repo_root=self.repo_root,
                out_light=self.out_light,
                out_dark=self.out_dark,
                metadata=self.metadata,
                with_wasm=with_wasm,
                wasm_captured=wasm_captured,
                emitted_captures=emitted_captures,
            )
        return rc, out_buf.getvalue(), err_buf.getvalue()

    def test_stale_png_in_reused_output_dir_fails_atomically(self) -> None:
        """Stale PNG left on disk from an earlier run (not in emitted_captures) must fail with zero writes."""
        before = snapshot_tree(self.web_public)

        # All PNGs exist on disk in out_light/out_dark, but dark/screen-beta was NOT emitted in this run.
        emitted = {
            ("light", "screen-alpha"),
            ("dark", "screen-alpha"),
            ("light", "screen-beta"),
        }
        rc, _stdout, stderr = self._run_sync(
            with_wasm=False,
            wasm_captured=False,
            emitted_captures=emitted,
        )

        self.assertNotEqual(rc, 0)
        self.assertIn("beta.png", stderr)
        self.assertIn("(dark, screen-beta)", stderr)
        self.assertIn("stale", stderr.lower())
        self.assertEqual(snapshot_tree(self.web_public), before)

    def test_with_wasm_failure_modifies_zero_website_files(self) -> None:
        """When --with-wasm fails, Metal screenshots and shared icons must NOT be modified."""
        before = snapshot_tree(self.web_public)

        emitted = {
            ("light", "screen-alpha"),
            ("dark", "screen-alpha"),
            ("light", "screen-beta"),
            ("dark", "screen-beta"),
        }
        rc, _stdout, stderr = self._run_sync(
            with_wasm=True,
            wasm_captured=False,
            emitted_captures=emitted,
        )

        self.assertNotEqual(rc, 0)
        self.assertIn("Browser /admin/ capture failed", stderr)
        self.assertIn("browser-admin-pair", stderr)
        self.assertEqual(snapshot_tree(self.web_public), before)

    def test_mid_batch_crop_validation_failure_modifies_zero_website_files(self) -> None:
        """If a later PNG fails offscreen lavender backdrop validation during crop, zero tracked files change."""
        before = snapshot_tree(self.web_public)

        # Overwrite screen-beta dark with a non-lavender top-left border so batch_crop_pngs fails on item #4
        # AFTER already successfully cropping alpha (light & dark) and beta (light) into staging.
        bad_border_png = make_solid_png(
            24, 16, border_rgb=(10, 10, 10), center_rgb=(32, 32, 38), pad_px=self.pad_px
        )
        (self.out_dark / "screen-beta.png").write_bytes(bad_border_png)

        emitted = {
            ("light", "screen-alpha"),
            ("dark", "screen-alpha"),
            ("light", "screen-beta"),
            ("dark", "screen-beta"),
        }
        rc, _stdout, stderr = self._run_sync(
            with_wasm=False,
            wasm_captured=False,
            emitted_captures=emitted,
        )

        self.assertNotEqual(rc, 0)
        self.assertIn("crop failed", stderr.lower())
        self.assertEqual(snapshot_tree(self.web_public), before)

    def test_dimension_mismatch_fails_atomically(self) -> None:
        """Light/Dark dimension mismatch must fail upfront with zero tracked files changed."""
        before = snapshot_tree(self.web_public)

        wrong_size = make_solid_png(
            28, 16, border_rgb=(102, 102, 153), center_rgb=(32, 32, 38), pad_px=self.pad_px
        )
        (self.out_dark / "screen-beta.png").write_bytes(wrong_size)

        emitted = {
            ("light", "screen-alpha"),
            ("dark", "screen-alpha"),
            ("light", "screen-beta"),
            ("dark", "screen-beta"),
        }
        rc, _stdout, stderr = self._run_sync(
            with_wasm=False,
            wasm_captured=False,
            emitted_captures=emitted,
        )

        self.assertNotEqual(rc, 0)
        self.assertIn("dimension mismatch", stderr.lower())
        self.assertEqual(snapshot_tree(self.web_public), before)

    def test_unmapped_website_png_fails_atomically(self) -> None:
        """An unmapped committed PNG in website/public/gui/ must abort before modifying anything."""
        extra = make_solid_png(12, 12, border_rgb=(5, 5, 5), center_rgb=(5, 5, 5))
        (self.web_light / "mystery.png").write_bytes(extra)
        (self.web_dark / "mystery.png").write_bytes(extra)
        before = snapshot_tree(self.web_public)

        emitted = {
            ("light", "screen-alpha"),
            ("dark", "screen-alpha"),
            ("light", "screen-beta"),
            ("dark", "screen-beta"),
        }
        rc, _stdout, stderr = self._run_sync(
            with_wasm=False,
            wasm_captured=False,
            emitted_captures=emitted,
        )

        self.assertNotEqual(rc, 0)
        self.assertIn("mystery.png", stderr)
        self.assertEqual(snapshot_tree(self.web_public), before)

    def test_every_committed_website_picture_is_mapped(self) -> None:
        """Otherwise --sync-website stops at its first check, for everyone."""
        metadata = json.loads(build_review.METADATA_PATH.read_text())
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as errors:
            # Nothing was captured, so this never writes.
            build_review.sync_website_assets(
                repo_root=SCRIPT_DIR.parents[1], out_light=self.out_light, out_dark=self.out_dark, metadata=metadata,
                with_wasm=False, wasm_captured=False, emitted_captures=set(),
            )
        self.assertNotIn("Unmapped", errors.getvalue())
        self.assertNotIn("mismatch", errors.getvalue())

    def test_failed_widget_gallery_is_counted(self) -> None:
        def crash(binary, capture_dir, home_dir, env, extra_args):
            return 139, "Segmentation fault"

        with unittest.mock.patch.object(build_review, "run_gui_invocation", crash), \
                contextlib.redirect_stderr(io.StringIO()):
            result = build_review.capture_widget_gallery(
                Path("AfterTalkGUI"), self.root / "scratch", self.out_light, self.out_dark
            )
        self.assertEqual(result, (0, set(), 2))

    def test_complete_valid_run_syncs_metal_wasm_and_icons(self) -> None:
        """A complete valid current-run emitted set atomically updates gui/{light,dark}/ and shared icons."""
        ext_light_before = (self.web_light / "external-only.png").read_bytes()
        ext_dark_before = (self.web_dark / "external-only.png").read_bytes()
        skipped_icon_before = (self.web_icons / "skipped_32.png").read_bytes()

        emitted = {
            ("light", "screen-alpha"),
            ("dark", "screen-alpha"),
            ("light", "screen-beta"),
            ("dark", "screen-beta"),
            ("light", "browser-admin-pair"),
            ("dark", "browser-admin-pair"),
        }
        rc, stdout, stderr = self._run_sync(
            with_wasm=True,
            wasm_captured=True,
            emitted_captures=emitted,
        )

        self.assertEqual(rc, 0, msg=f"Unexpected stderr:\n{stderr}")
        self.assertIn("Sync complete", stdout)

        # Verify Metal GUI outputs were cropped by pad_px on all four edges
        for name, expected_size in (("alpha.png", (12, 10)), ("beta.png", (16, 8))):
            for theme_dir in (self.web_light, self.web_dark):
                info = build_review.read_png_info(theme_dir / name)
                self.assertEqual((info["width"], info["height"]), expected_size)

        # Verify WASM Browser Admin outputs were synced verbatim
        self.assertEqual((self.web_light / "browser-admin-pair.png").read_bytes(), self.fresh_light_wasm)
        self.assertEqual((self.web_dark / "browser-admin-pair.png").read_bytes(), self.fresh_dark_wasm)

        # Verify external preserved screenshots were not touched
        self.assertEqual((self.web_light / "external-only.png").read_bytes(), ext_light_before)
        self.assertEqual((self.web_dark / "external-only.png").read_bytes(), ext_dark_before)

        # Verify shared icon updated while skipped icon stayed untouched
        self.assertEqual(
            (self.web_icons / "shared_32.png").read_bytes(),
            (self.src_icons / "shared_32.png").read_bytes(),
        )
        self.assertEqual((self.web_icons / "skipped_32.png").read_bytes(), skipped_icon_before)

    def test_collect_pass_outputs_returns_exact_emitted_pairs(self) -> None:
        """collect_pass_outputs should return the exact set of (theme, slug) tuples emitted in that pass."""
        cap_dir = self.root / "cap"
        (cap_dir / "light").mkdir(parents=True)
        (cap_dir / "dark").mkdir(parents=True)
        sample = make_solid_png(16, 16)
        (cap_dir / "light" / "01-foo.png").write_bytes(sample)
        (cap_dir / "dark" / "01-foo.png").write_bytes(sample)
        (cap_dir / "ignored.png").write_bytes(sample)
        (cap_dir / "bar-dark.png").write_bytes(sample)

        pass_cfg = {
            "id": "unit-pass",
            "files": {
                "01-foo": "mapped-foo",
                "ignored.png": None,
            },
        }
        discovered: dict[str, dict] = {}
        copied, emitted = build_review.collect_pass_outputs(
            pass_cfg=pass_cfg,
            capture_dir=cap_dir,
            forced_theme=None,
            out_light=self.out_light,
            out_dark=self.out_dark,
            discovered_meta=discovered,
            known_screens={},
            repo_root=self.repo_root,
        )

        self.assertEqual(copied, 3)
        self.assertEqual(
            emitted,
            {
                ("light", "mapped-foo"),
                ("dark", "mapped-foo"),
                ("dark", "bar"),
            },
        )
        self.assertIn("bar", discovered)
        self.assertNotIn("ignored", discovered)


if __name__ == "__main__":
    unittest.main()

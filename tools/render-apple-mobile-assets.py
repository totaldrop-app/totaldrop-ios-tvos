#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later

"""Deterministic pure-stdlib generator and verifier for TotalDrop iOS & tvOS Beam Drop icons.

Renders the canonical Monochrome Ink Beam Drop geometry (ADR 0030:
`M56.00 13.00L77.39 34.39L28.12 83.66A35.00 35.00 0 0 1 31.25 37.75ZM83.88 41.34A35.00 35.00 0 0 1 34.84 90.38Z`,
Chalk White `#F2F4F8` on solid Obsidian Ink `#14161D`) into strictly opaque RGB
PNG assets (PNG color type 2, zero alpha channel — required by Apple App Store
Connect for iOS and tvOS icons):
  - ui-swiftui-ios/Resources/AppIcon-1024.png (1024x1024 opaque RGB)
  - ui-swiftui-ios/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png (1024x1024 opaque RGB)
  - ui-swiftui-tvos/Resources/AppIcon-tvOS-1280x768.png (1280x768 opaque RGB)

Zero third-party dependencies (runs identically on Linux and macOS CI runners).

Usage:
  python3 tools/render-apple-mobile-assets.py --write
  python3 tools/render-apple-mobile-assets.py --check
"""

from __future__ import annotations

import argparse
import math
import struct
import sys
import zlib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
IOS_ICON_PATH = REPO_ROOT / "ui-swiftui-ios" / "Resources" / "AppIcon-1024.png"
IOS_XCASSETS_ICON_PATH = (
    REPO_ROOT
    / "ui-swiftui-ios"
    / "Resources"
    / "Assets.xcassets"
    / "AppIcon.appiconset"
    / "AppIcon-1024.png"
)
TVOS_ICON_PATH = REPO_ROOT / "ui-swiftui-tvos" / "Resources" / "AppIcon-tvOS-1280x768.png"

# Canonical Beam Drop geometry (112x112 viewBox) and Monochrome Ink palette (ADR 0030).
VIEWBOX = 112.0
BELLY_CX = 56.0
BELLY_CY = 62.5
BELLY_R = 35.0
APEX_Y = 13.0
TANGENT_Y = 37.75
BEAM_SUM = 118.5
BEAM_HALF_SUM_DELTA = (9.5 * math.sqrt(2.0)) * 0.5  # 6.7175144...

# Monochrome Ink palette (ADR 0030, sRGB)
OBSIDIAN_INK_RGB = (0x14, 0x16, 0x1D)
CHALK_WHITE_RGB = (0xF2, 0xF4, 0xF8)

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
PNG_COLOR_TYPE_RGB = 2


def png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def encode_rgb_png(width: int, height: int, rgb_rows: list[bytes]) -> bytes:
    """Encode a deterministic opaque 8-bit RGB PNG (color type 2, no alpha)."""
    ihdr = struct.pack(">IIBBBBB", width, height, 8, PNG_COLOR_TYPE_RGB, 0, 0, 0)
    raw = bytearray()
    for row in rgb_rows:
        raw.append(0)  # Filter type 0 (None)
        raw.extend(row)
    idat = zlib.compress(bytes(raw), level=9)
    return (
        PNG_SIGNATURE
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", idat)
        + png_chunk(b"IEND", b"")
    )


def render_beam_drop_rgb_png(width: int, height: int, mark_fraction: float) -> bytes:
    """Analytically render the ADR 0030 Beam Drop mark onto an Obsidian Ink RGB canvas.

    Uses bounding-box culling outside the droplet footprint and 2x2 analytical
    supersampling along the droplet silhouette and 45-degree negative-space beam
    so pure-Python rendering completes in under a second and is byte-deterministic.
    """
    ss = 2
    inv_ss = 1.0 / ss
    inv_samples = 1.0 / (ss * ss)

    cx = width * 0.5
    cy = height * 0.5
    mark_span = min(width, height) * mark_fraction
    scale_to_vb = VIEWBOX / mark_span
    vb_half = VIEWBOX * 0.5
    r_sq = BELLY_R * BELLY_R

    # Conservative pixel bounding box of the droplet (with 2px AA margin).
    x_vb_min = BELLY_CX - BELLY_R
    x_vb_max = BELLY_CX + BELLY_R
    y_vb_min = APEX_Y
    y_vb_max = BELLY_CY + BELLY_R

    x_start = max(0, int(cx + (x_vb_min - vb_half) / scale_to_vb) - 2)
    x_end = min(width, int(cx + (x_vb_max - vb_half) / scale_to_vb) + 3)
    y_start = max(0, int(cy + (y_vb_min - vb_half) / scale_to_vb) - 2)
    y_end = min(height, int(cy + (y_vb_max - vb_half) / scale_to_vb) + 3)

    bg_r, bg_g, bg_b = OBSIDIAN_INK_RGB
    fg_r, fg_g, fg_b = CHALK_WHITE_RGB
    bg_pixel = bytes(OBSIDIAN_INK_RGB)
    full_bg_row = bg_pixel * width

    rows: list[bytes] = []
    for y in range(height):
        if y < y_start or y >= y_end:
            rows.append(full_bg_row)
            continue

        row = bytearray(full_bg_row)
        sub_y = []
        for sy in range(ss):
            py = y + (sy + 0.5) * inv_ss
            vy = (py - cy) * scale_to_vb + vb_half
            dy = vy - BELLY_CY
            in_cone_y = APEX_Y <= vy <= TANGENT_Y
            cone_half_w = vy - APEX_Y
            sub_y.append((vy, dy * dy, in_cone_y, cone_half_w))

        for x in range(x_start, x_end):
            mark_hits = 0
            for sx in range(ss):
                px = x + (sx + 0.5) * inv_ss
                vx = (px - cx) * scale_to_vb + vb_half
                dx = vx - BELLY_CX
                dx_abs = abs(dx)
                dx_sq = dx * dx
                for vy, dy_sq, in_cone_y, cone_half_w in sub_y:
                    in_droplet = (dx_sq + dy_sq <= r_sq) or (in_cone_y and dx_abs <= cone_half_w)
                    if in_droplet and abs((vx + vy) - BEAM_SUM) > BEAM_HALF_SUM_DELTA:
                        mark_hits += 1

            if mark_hits == 0:
                continue

            off = x * 3
            if mark_hits == ss * ss:
                row[off] = fg_r
                row[off + 1] = fg_g
                row[off + 2] = fg_b
            else:
                cov = mark_hits * inv_samples
                inv_cov = 1.0 - cov
                row[off] = min(255, max(0, int(round(bg_r * inv_cov + fg_r * cov))))
                row[off + 1] = min(255, max(0, int(round(bg_g * inv_cov + fg_g * cov))))
                row[off + 2] = min(255, max(0, int(round(bg_b * inv_cov + fg_b * cov))))

        rows.append(bytes(row))

    return encode_rgb_png(width, height, rows)


def verify_opaque_rgb_png(data: bytes, expected_w: int, expected_h: int, label: str) -> None:
    """Verify PNG signature, IHDR dimensions, 8-bit depth, and opaque RGB color type."""
    if not data.startswith(PNG_SIGNATURE) or len(data) < 33:
        raise ValueError(f"{label}: invalid or truncated PNG header")
    ihdr_len = struct.unpack(">I", data[8:12])[0]
    ihdr_type = data[12:16]
    if ihdr_type != b"IHDR" or ihdr_len != 13:
        raise ValueError(f"{label}: missing valid IHDR chunk")
    w, h, bit_depth, color_type, compression, filter_method, interlace = struct.unpack(
        ">IIBBBBB", data[16:29]
    )
    if (w, h) != (expected_w, expected_h):
        raise ValueError(f"{label}: dimensions {(w, h)} != {(expected_w, expected_h)}")
    if bit_depth != 8:
        raise ValueError(f"{label}: bit depth {bit_depth} != 8")
    if color_type != PNG_COLOR_TYPE_RGB:
        raise ValueError(
            f"{label}: PNG color type {color_type} != 2 (opaque RGB required by App Store Connect; no alpha channel)"
        )
    if (compression, filter_method, interlace) != (0, 0, 0):
        raise ValueError(f"{label}: unexpected PNG compression/filter/interlace settings")


ASSETS: tuple[tuple[Path, int, int, float], ...] = (
    (IOS_ICON_PATH, 1024, 1024, 0.68),
    (IOS_XCASSETS_ICON_PATH, 1024, 1024, 0.68),
    (TVOS_ICON_PATH, 1280, 768, 0.60),
)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--write", action="store_true", help="Generate iOS and tvOS opaque RGB icons")
    mode.add_argument("--check", action="store_true", help="Verify icons match deterministically")
    args = parser.parse_args()

    summaries: list[str] = []
    for path, width, height, mark_fraction in ASSETS:
        rel = path.relative_to(REPO_ROOT).as_posix()
        expected = render_beam_drop_rgb_png(width, height, mark_fraction)
        verify_opaque_rgb_png(expected, width, height, rel)

        if args.write:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(expected)
            summaries.append(f"{rel} ({width}x{height} opaque RGB, {len(expected)} bytes)")
        else:
            if not path.is_file():
                print(f"error: missing {rel}", file=sys.stderr)
                return 1
            actual = path.read_bytes()
            verify_opaque_rgb_png(actual, width, height, rel)
            if actual != expected:
                print(
                    f"error: {rel} drifted from deterministic generator "
                    f"(run `python3 tools/render-apple-mobile-assets.py --write`)",
                    file=sys.stderr,
                )
                return 1
            summaries.append(f"{rel} ({width}x{height} opaque RGB, {len(actual)} bytes)")

    verb = "wrote" if args.write else "apple-mobile Beam Drop assets OK:"
    print(f"{verb} " + "; ".join(summaries))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

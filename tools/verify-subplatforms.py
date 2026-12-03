#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later

"""CI verifier for isolated `subplatforms/<format>/<arch>/` units in `totaldrop-ios-tvos` (ADR 0020)."""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
EXPECTED_REPO = "totaldrop-ios-tvos"
EXPECTED_PLATFORM = "apple-mobile"
EXPECTED_UNITS = 6


def main() -> int:
    sub_root = REPO_ROOT / "subplatforms"
    if not sub_root.is_dir():
        print(f"error: missing {sub_root}", file=sys.stderr)
        return 1

    recipes = sorted(sub_root.glob("*/*/RECIPE.toml"))
    if len(recipes) != EXPECTED_UNITS:
        print(
            f"error: expected {EXPECTED_UNITS} subplatform units in {EXPECTED_REPO}, found {len(recipes)}",
            file=sys.stderr,
        )
        return 1

    has_dash = shutil.which("dash") is not None
    portable_tested = 0

    for recipe_path in recipes:
        unit_dir = recipe_path.parent
        fmt = unit_dir.parent.name
        arch = unit_dir.name
        data = tomllib.loads(recipe_path.read_text(encoding="utf-8"))

        expected_unit_id = f"{EXPECTED_PLATFORM}-{fmt}-{arch}"
        assert data["unit_id"] == expected_unit_id, f"unit_id mismatch in {recipe_path}"
        assert data["repository"] == EXPECTED_REPO, f"repository mismatch in {recipe_path}"
        assert data["platform"] == EXPECTED_PLATFORM
        assert data["format"] == fmt
        assert data["arch"] == arch
        assert data["reproducible"] is True
        assert data["provenance"] == "sigstore-oidc"
        assert data["checksums_file"] == "SHA256SUMS"
        assert data["l10n_locales"] == 35

        workflow = REPO_ROOT / data["workflow"]
        if not workflow.is_file():
            print(f"error: missing workflow {workflow}", file=sys.stderr)
            return 1

        build_rel = (unit_dir / "build.sh").relative_to(REPO_ROOT).as_posix()
        verify_rel = (unit_dir / "verify.sh").relative_to(REPO_ROOT).as_posix()
        for rel_script in (build_rel, verify_rel):
            subprocess.run(["sh", "-n", rel_script], cwd=REPO_ROOT, check=True)
            if has_dash:
                subprocess.run(["dash", "-n", rel_script], cwd=REPO_ROOT, check=True)

        subprocess.run(["sh", build_rel, "--check-recipe"], cwd=REPO_ROOT, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["sh", verify_rel, "--check-recipe"], cwd=REPO_ROOT, check=True, stdout=subprocess.DEVNULL)

        # End-to-end staged archive build + SHA256SUMS + determinism verification on portable & iOS units
        if fmt in ("ios-ipa", "tar-gz", "static-tar-gz", "wasm32-simd128", "wasm32-baseline"):
            with tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                stage_in = tmp_path / "stage"
                out_a = tmp_path / "out_a"
                out_b = tmp_path / "out_b"
                stage_in.mkdir()
                (stage_in / "Payload").mkdir()
                (stage_in / "Payload" / "README.txt").write_bytes(b"totaldrop-staged-smoke\n")
                for out_dir in (out_a, out_b):
                    subprocess.run(
                        ["sh", build_rel, "--package-staged", stage_in.as_posix(), out_dir.as_posix()],
                        cwd=REPO_ROOT,
                        check=True,
                        stdout=subprocess.DEVNULL,
                    )
                    subprocess.run(
                        ["sh", verify_rel, out_dir.as_posix()],
                        cwd=REPO_ROOT,
                        check=True,
                        stdout=subprocess.DEVNULL,
                    )
                art_name = data["artifact_name"]
                bytes_a = (out_a / art_name).read_bytes()
                bytes_b = (out_b / art_name).read_bytes()
                assert bytes_a == bytes_b, f"non-deterministic artifact output for {expected_unit_id}"
                if art_name.endswith(".ipa"):
                    assert bytes_a[:4] == b"PK\x03\x04", f"{expected_unit_id} .ipa must be a ZIP archive"
                portable_tested += 1

    print(
        f"subplatforms OK ({EXPECTED_REPO}): {len(recipes)}/{EXPECTED_UNITS} isolated units verified "
        f"(deterministic archive smoke tests={portable_tested})."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

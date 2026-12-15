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
        wf_text = workflow.read_text(encoding="utf-8")
        for forbidden in ("id-token: write", "attestations: write", "actions/attest-build-provenance"):
            if forbidden in wf_text:
                print(
                    f"error: {data['workflow']} must not grant OIDC/attestation privileges ({forbidden}) "
                    f"on PR-triggered metadata-only staging jobs",
                    file=sys.stderr,
                )
                return 1

        build_rel = (unit_dir / "build.sh").relative_to(REPO_ROOT).as_posix()
        verify_rel = (unit_dir / "verify.sh").relative_to(REPO_ROOT).as_posix()
        for rel_script in (build_rel, verify_rel):
            subprocess.run(["sh", "-n", rel_script], cwd=REPO_ROOT, check=True)
            if has_dash:
                subprocess.run(["dash", "-n", rel_script], cwd=REPO_ROOT, check=True)

        subprocess.run(["sh", build_rel, "--check-recipe"], cwd=REPO_ROOT, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["sh", verify_rel, "--check-recipe"], cwd=REPO_ROOT, check=True, stdout=subprocess.DEVNULL)

        # End-to-end staged archive build, determinism, SHA256SUMS, and archive integrity verification
        if fmt in ("ios-ipa", "tvos-ipa", "tar-gz", "static-tar-gz", "wasm32-simd128", "wasm32-baseline"):
            with tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                stage_in = tmp_path / "stage"
                out_dir_1 = tmp_path / "out1"
                out_dir_2 = tmp_path / "out2"
                stage_in.mkdir()
                (stage_in / "SOURCE_COMMIT.txt").write_text(f"unit={expected_unit_id}\n", encoding="utf-8")
                for out_dir in (out_dir_1, out_dir_2):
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
                b1 = (out_dir_1 / art_name).read_bytes()
                b2 = (out_dir_2 / art_name).read_bytes()
                assert b1 == b2, f"non-deterministic archive bytes in {expected_unit_id}"
                # Regression test: empty 20-byte gzip (macOS BSD tar --sort=name failure mode) must be rejected.
                bad_dir = tmp_path / "bad"
                bad_dir.mkdir()
                empty_gzip = bytes.fromhex("1f8b080000000000000303000000000000000000")
                (bad_dir / art_name).write_bytes(empty_gzip)
                (bad_dir / "SHA256SUMS").write_text(
                    f"59869db34853933b239f1e2219cf7d431da006aa919635478511fabbfc8849d2  {art_name}\n",
                    encoding="utf-8",
                )
                bad_res = subprocess.run(
                    ["sh", verify_rel, bad_dir.as_posix()],
                    cwd=REPO_ROOT,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                assert bad_res.returncode != 0, f"{verify_rel} accepted a 20-byte empty gzip file"
                portable_tested += 1

    print(
        f"subplatforms OK ({EXPECTED_REPO}): {len(recipes)}/{EXPECTED_UNITS} isolated units verified "
        f"(portable archive smoke tests={portable_tested})."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

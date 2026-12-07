#!/bin/sh
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Isolated sub-platform artifact & provenance verifier for `apple-mobile-tvos-ipa-sim-x86_64` (ADR 0020).

set -eu

UNIT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$UNIT_DIR/../../.." && pwd)
RECIPE="$UNIT_DIR/RECIPE.toml"
WORKFLOW="$REPO_ROOT/.github/workflows/pkg-tvos-ipa-sim-x86_64.yml"

if [ "${1:-}" = "--check-recipe" ]; then
  [ -f "$RECIPE" ] || { echo "missing $RECIPE" >&2; exit 1; }
  [ -f "$WORKFLOW" ] || { echo "missing workflow $WORKFLOW" >&2; exit 1; }
  sh -n "$UNIT_DIR/build.sh"
  sh -n "$UNIT_DIR/verify.sh"
  grep -q 'apple-mobile-tvos-ipa-sim-x86_64' "$WORKFLOW"
  ! grep -q 'id-token: write' "$WORKFLOW"
  echo "verify check ok: apple-mobile-tvos-ipa-sim-x86_64"
  exit 0
fi

ART_DIR="${1:?usage: verify.sh [--check-recipe | <artifact-dir>]}"
ART_FILE="$ART_DIR/TotalDrop-tvOS-Sim-0.3.0-beta.6-x86_64.tar.gz"
[ -f "$ART_FILE" ] || { echo "missing artifact $ART_FILE" >&2; exit 1; }
[ -s "$ART_FILE" ] || { echo "empty artifact $ART_FILE" >&2; exit 1; }
[ -f "$ART_DIR/SHA256SUMS" ] || { echo "missing $ART_DIR/SHA256SUMS" >&2; exit 1; }
python3 - "$ART_FILE" <<'PY'
import sys, tarfile
from pathlib import Path, PurePosixPath

p = Path(sys.argv[1])
if p.read_bytes()[:2] != b"\x1f\x8b":
    raise SystemExit(f"error: {p.name} is not a gzip archive")
with tarfile.open(p, "r:gz") as tf:
    members = tf.getmembers()
    if not members:
        raise SystemExit(f"error: {p.name} contains no tar entries")
    for m in members:
        pp = PurePosixPath(m.name)
        if pp.is_absolute() or ".." in pp.parts:
            raise SystemExit(f"error: unsafe tar entry path {m.name!r}")
PY
(
  cd "$ART_DIR"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c SHA256SUMS
  else
    shasum -a 256 -c SHA256SUMS
  fi
)
echo "artifact verified: $ART_FILE"

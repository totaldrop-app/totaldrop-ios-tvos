#!/bin/sh
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Isolated sub-platform build entry point for `apple-mobile-tvos-ipa-sim-x86_64` (ADR 0020).

set -eu

UNIT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$UNIT_DIR/../../.." && pwd)
RECIPE="$UNIT_DIR/RECIPE.toml"
DELEGATE="$REPO_ROOT/target-tvos-arm64/build-xcframework.sh"
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1760000000}"

if [ "${1:-}" = "--check-recipe" ]; then
  [ -f "$RECIPE" ] || { echo "missing $RECIPE" >&2; exit 1; }
  [ -e "$DELEGATE" ] || { echo "missing upstream delegate $DELEGATE" >&2; exit 1; }
  grep -q 'unit_id = "apple-mobile-tvos-ipa-sim-x86_64"' "$RECIPE"
  grep -q 'artifact_name = "TotalDrop-tvOS-Sim-0.3.0-beta.6-x86_64.tar.gz"' "$RECIPE"
  echo "recipe check ok: apple-mobile-tvos-ipa-sim-x86_64 -> TotalDrop-tvOS-Sim-0.3.0-beta.6-x86_64.tar.gz"
  exit 0
fi

if [ "${1:-}" = "--package-staged" ]; then
  STAGE_IN="${2:?missing staging input directory}"
  OUT_DIR="${3:?missing output directory}"
  mkdir -p "$OUT_DIR"
  stage_root=$(mktemp -d)
  trap 'rm -rf "$stage_root"' EXIT
  cp -R "$STAGE_IN/." "$stage_root/" 2>/dev/null || true
  printf 'unit=%s\narch=%s\nformat=%s\ntarget=%s\n' "apple-mobile-tvos-ipa-sim-x86_64" "sim-x86_64" "tvos-ipa" "x86_64-apple-tvos" >"$stage_root/BUILD_METADATA.txt"
  python3 - "$stage_root" "$OUT_DIR/TotalDrop-tvOS-Sim-0.3.0-beta.6-x86_64.tar.gz" "${SOURCE_DATE_EPOCH:-1760000000}" <<'PY'
import gzip
import io
import sys
import tarfile
from pathlib import Path

stage_root = Path(sys.argv[1]).resolve()
out_tgz = Path(sys.argv[2]).resolve()
epoch = int(sys.argv[3])

files = sorted(p for p in stage_root.rglob("*") if p.is_file() and not p.is_symlink())
if not files:
    raise SystemExit("error: staging directory contains no regular files")
with out_tgz.open("wb") as raw_fh:
    with gzip.GzipFile(filename="", mode="wb", fileobj=raw_fh, compresslevel=9, mtime=0) as gz_fh:
        with tarfile.open(fileobj=gz_fh, mode="w", format=tarfile.PAX_FORMAT) as tf:
            for fpath in files:
                data = fpath.read_bytes()
                ti = tarfile.TarInfo(name=fpath.relative_to(stage_root).as_posix())
                ti.size = len(data)
                ti.mtime = epoch
                ti.uid = 0
                ti.gid = 0
                ti.uname = ""
                ti.gname = ""
                ti.mode = fpath.stat().st_mode & 0o777
                tf.addfile(ti, io.BytesIO(data))
PY
  (
    cd "$OUT_DIR"
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum "TotalDrop-tvOS-Sim-0.3.0-beta.6-x86_64.tar.gz" >SHA256SUMS
    else
      shasum -a 256 "TotalDrop-tvOS-Sim-0.3.0-beta.6-x86_64.tar.gz" >SHA256SUMS
    fi
  )
  echo "packaged apple-mobile-tvos-ipa-sim-x86_64 -> $OUT_DIR/TotalDrop-tvOS-Sim-0.3.0-beta.6-x86_64.tar.gz"
  exit 0
fi

OUT_DIR="${1:-$REPO_ROOT/dist/tvos-ipa/sim-x86_64}"
mkdir -p "$OUT_DIR"

case "$DELEGATE" in
  *.sh)
    bash "$DELEGATE"
    ;;
  *.ps1)
    pwsh -NoProfile -File "$DELEGATE"
    ;;
  *)
    echo "Verified delegate configuration: $DELEGATE (Rust target: x86_64-apple-tvos)"
    ;;
esac

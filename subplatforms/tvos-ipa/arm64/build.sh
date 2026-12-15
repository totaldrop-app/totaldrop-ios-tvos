#!/bin/sh
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Isolated sub-platform build entry point for `apple-mobile-tvos-ipa-arm64` (ADR 0020).

set -eu

UNIT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$UNIT_DIR/../../.." && pwd)
RECIPE="$UNIT_DIR/RECIPE.toml"
DELEGATE="$REPO_ROOT/target-tvos-arm64/build.sh"
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1760000000}"

if [ "${1:-}" = "--check-recipe" ]; then
  [ -f "$RECIPE" ] || { echo "missing $RECIPE" >&2; exit 1; }
  [ -e "$DELEGATE" ] || { echo "missing upstream delegate $DELEGATE" >&2; exit 1; }
  grep -q 'unit_id = "apple-mobile-tvos-ipa-arm64"' "$RECIPE"
  grep -q 'artifact_name = "TotalDrop-tvOS-0.3.0-beta.6-arm64.ipa"' "$RECIPE"
  echo "recipe check ok: apple-mobile-tvos-ipa-arm64 -> TotalDrop-tvOS-0.3.0-beta.6-arm64.ipa"
  exit 0
fi

if [ "${1:-}" = "--package-staged" ]; then
  STAGE_IN="${2:?missing staging input directory}"
  OUT_DIR="${3:?missing output directory}"
  mkdir -p "$OUT_DIR"
  stage_root=$(mktemp -d)
  trap 'rm -rf "$stage_root"' EXIT
  cp -R "$STAGE_IN/." "$stage_root/" 2>/dev/null || true
  printf 'unit=%s\narch=%s\nformat=%s\ntarget=%s\n' "apple-mobile-tvos-ipa-arm64" "arm64" "tvos-ipa" "aarch64-apple-tvos" >"$stage_root/BUILD_METADATA.txt"
  python3 - "$stage_root" "$OUT_DIR/TotalDrop-tvOS-0.3.0-beta.6-arm64.ipa" "${SOURCE_DATE_EPOCH:-1760000000}" <<'PY'
import sys
import time
import zipfile
from pathlib import Path

stage_root = Path(sys.argv[1]).resolve()
out_ipa = Path(sys.argv[2]).resolve()
epoch = int(sys.argv[3])
dt = time.gmtime(epoch)[:6]
if dt[0] < 1980:
    dt = (1980, 1, 1, 0, 0, 0)

files = sorted(p for p in stage_root.rglob("*") if p.is_file() and not p.is_symlink())
if not files:
    raise SystemExit("error: staging directory contains no regular files")
with zipfile.ZipFile(out_ipa, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for fpath in files:
        rel = fpath.relative_to(stage_root).as_posix()
        info = zipfile.ZipInfo(filename=rel, date_time=dt)
        info.compress_type = zipfile.ZIP_DEFLATED
        mode = fpath.stat().st_mode & 0o777
        info.external_attr = (0o100000 | mode) << 16
        zf.writestr(info, fpath.read_bytes())
PY
  (
    cd "$OUT_DIR"
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum "TotalDrop-tvOS-0.3.0-beta.6-arm64.ipa" >SHA256SUMS
    else
      shasum -a 256 "TotalDrop-tvOS-0.3.0-beta.6-arm64.ipa" >SHA256SUMS
    fi
  )
  echo "packaged apple-mobile-tvos-ipa-arm64 -> $OUT_DIR/TotalDrop-tvOS-0.3.0-beta.6-arm64.ipa"
  exit 0
fi

OUT_DIR="${1:-$REPO_ROOT/dist/tvos-ipa/arm64}"
mkdir -p "$OUT_DIR"

case "$DELEGATE" in
  *.sh)
    bash "$DELEGATE"
    ;;
  *.ps1)
    pwsh -NoProfile -File "$DELEGATE"
    ;;
  *)
    echo "Verified delegate configuration: $DELEGATE (Rust target: aarch64-apple-tvos)"
    ;;
esac

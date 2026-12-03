#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Assembles a runnable iOS `TotalDropIOS.app` + embedded `ShareExtension.appex`
# via XcodeGen (`ui-swiftui-ios/project.yml`) linked against
# `dist/TotalDropAppleMobileFFI.xcframework` and packages a deterministic ZIP `.ipa`
# + `SHA256SUMS` (ADR 0009, ADR 0020).
#
# Modes:
#   --device-unsigned  Account-free iphoneos build + unsigned reproducible .ipa (CI default)
#   --simulator        Account-free iphonesimulator .app build
#   --signed-archive   Signed xcarchive + TestFlight/App Store .ipa (requires CI secrets)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
IOS_DIR="${ROOT_DIR}/ui-swiftui-ios"
DIST_DIR="${ROOT_DIR}/dist"
XCF_PATH="${DIST_DIR}/TotalDropAppleMobileFFI.xcframework"
APP_VERSION="${TOTALDROP_APP_VERSION:-0.3.0-beta.6}"
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1760000000}"

MODE="device-unsigned"
OUT_IPA=""
EXPORT_OPTIONS_PLIST=""
ARCHIVE_PATH="${DIST_DIR}/TotalDropIOS.xcarchive"

while [ $# -gt 0 ]; do
  case "$1" in
    --device-unsigned)
      MODE="device-unsigned"
      ;;
    --simulator)
      MODE="simulator"
      ;;
    --signed-archive)
      MODE="signed-archive"
      ;;
    --output-ipa)
      shift
      OUT_IPA="${1:?missing value for --output-ipa}"
      ;;
    --export-options)
      shift
      EXPORT_OPTIONS_PLIST="${1:?missing value for --export-options}"
      ;;
    *)
      echo "usage: $0 [--device-unsigned|--simulator|--signed-archive] [--output-ipa PATH] [--export-options PLIST]" >&2
      exit 2
      ;;
  esac
  shift
done

if [ ! -d "${XCF_PATH}" ]; then
  echo "error: missing ${XCF_PATH} (run ./target-tvos-arm64/build-xcframework.sh --ios-only first)" >&2
  exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "==> Installing xcodegen via Homebrew"
  HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install xcodegen
fi

echo "==> Generating TotalDropIOS.xcodeproj from ui-swiftui-ios/project.yml"
(
  cd "${IOS_DIR}"
  xcodegen generate --spec project.yml --project .
)

DERIVED_DATA="${DIST_DIR}/DerivedData-iOS"
rm -rf "${DERIVED_DATA}"

write_sha256() {
  local dir="$1"
  local file="$2"
  local out="$3"
  (
    cd "${dir}"
    if command -v shasum >/dev/null 2>&1; then
      shasum -a 256 "${file}" > "${out}"
    else
      sha256sum "${file}" > "${out}"
    fi
  )
}

package_deterministic_ipa() {
  local app_bundle="$1"
  local ipa_out="$2"
  mkdir -p "$(dirname "${ipa_out}")"
  python3 - "$app_bundle" "$ipa_out" "$SOURCE_DATE_EPOCH" <<'PY'
import sys
import time
import zipfile
from pathlib import Path

app_bundle = Path(sys.argv[1]).resolve()
ipa_out = Path(sys.argv[2]).resolve()
epoch = int(sys.argv[3])
dt = time.gmtime(epoch)[:6]
if dt[0] < 1980:
    dt = (1980, 1, 1, 0, 0, 0)

files = sorted(p for p in app_bundle.rglob("*") if p.is_file() and not p.is_symlink())
with zipfile.ZipFile(ipa_out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for fpath in files:
        rel = Path("Payload") / app_bundle.name / fpath.relative_to(app_bundle)
        info = zipfile.ZipInfo(filename=rel.as_posix(), date_time=dt)
        info.compress_type = zipfile.ZIP_DEFLATED
        mode = fpath.stat().st_mode & 0o777
        info.external_attr = (0o100000 | mode) << 16
        zf.writestr(info, fpath.read_bytes())
print(f"Packaged deterministic IPA: {ipa_out} ({len(files)} files)")
PY
  write_sha256 "$(dirname "${ipa_out}")" "$(basename "${ipa_out}")" "$(basename "${ipa_out}").sha256"
}

case "${MODE}" in
  device-unsigned)
    OUT_IPA="${OUT_IPA:-${DIST_DIR}/TotalDrop-iOS-${APP_VERSION}-arm64-unsigned.ipa}"
    echo "==> Building unsigned TotalDropIOS.app + ShareExtension.appex (iphoneos arm64)"
    xcodebuild build \
      -project "${IOS_DIR}/TotalDropIOS.xcodeproj" \
      -scheme TotalDropIOS \
      -configuration Release \
      -destination "generic/platform=iOS" \
      -derivedDataPath "${DERIVED_DATA}" \
      CODE_SIGNING_ALLOWED=NO \
      CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY="" \
      AD_HOC_CODE_SIGNING_ALLOWED=NO
    APP_BUNDLE="${DERIVED_DATA}/Build/Products/Release-iphoneos/TotalDropIOS.app"
    if [ ! -d "${APP_BUNDLE}" ]; then
      echo "error: expected built app bundle at ${APP_BUNDLE}" >&2
      exit 1
    fi
    if [ ! -d "${APP_BUNDLE}/PlugIns/ShareExtension.appex" ]; then
      echo "error: expected embedded ShareExtension at ${APP_BUNDLE}/PlugIns/ShareExtension.appex" >&2
      exit 1
    fi
    package_deterministic_ipa "${APP_BUNDLE}" "${OUT_IPA}"
    ;;

  simulator)
    echo "==> Building TotalDropIOS.app + ShareExtension.appex (iphonesimulator)"
    xcodebuild build \
      -project "${IOS_DIR}/TotalDropIOS.xcodeproj" \
      -scheme TotalDropIOS \
      -configuration Release \
      -destination "generic/platform=iOS Simulator" \
      -derivedDataPath "${DERIVED_DATA}" \
      CODE_SIGNING_ALLOWED=NO
    APP_BUNDLE="${DERIVED_DATA}/Build/Products/Release-iphonesimulator/TotalDropIOS.app"
    if [ ! -d "${APP_BUNDLE}" ]; then
      echo "error: expected simulator app bundle at ${APP_BUNDLE}" >&2
      exit 1
    fi
    rm -rf "${DIST_DIR}/TotalDropIOS-Simulator.app"
    cp -R "${APP_BUNDLE}" "${DIST_DIR}/TotalDropIOS-Simulator.app"
    echo "==> Simulator bundle ready at ${DIST_DIR}/TotalDropIOS-Simulator.app"
    ;;

  signed-archive)
    : "${DEVELOPMENT_TEAM:?DEVELOPMENT_TEAM must be set for --signed-archive}"
    : "${CODE_SIGN_IDENTITY:?CODE_SIGN_IDENTITY must be set for --signed-archive}"
    : "${APP_PROVISIONING_PROFILE:?APP_PROVISIONING_PROFILE must be set for --signed-archive}"
    : "${EXT_PROVISIONING_PROFILE:?EXT_PROVISIONING_PROFILE must be set for --signed-archive}"
    if [ -z "${EXPORT_OPTIONS_PLIST}" ] || [ ! -f "${EXPORT_OPTIONS_PLIST}" ]; then
      echo "error: --export-options PLIST is required for --signed-archive" >&2
      exit 1
    fi
    rm -rf "${ARCHIVE_PATH}" "${DIST_DIR}/export"
    echo "==> Archiving signed TotalDropIOS.xcarchive"
    xcodebuild archive \
      -project "${IOS_DIR}/TotalDropIOS.xcodeproj" \
      -scheme TotalDropIOS \
      -configuration Release \
      -destination "generic/platform=iOS" \
      -archivePath "${ARCHIVE_PATH}" \
      CODE_SIGN_STYLE=Manual \
      DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM}" \
      CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY}" \
      TOTALDROP_APP_PROVISIONING_PROFILE="${APP_PROVISIONING_PROFILE}" \
      TOTALDROP_EXT_PROVISIONING_PROFILE="${EXT_PROVISIONING_PROFILE}"
    echo "==> Exporting App Store / TestFlight IPA"
    xcodebuild -exportArchive \
      -archivePath "${ARCHIVE_PATH}" \
      -exportPath "${DIST_DIR}/export" \
      -exportOptionsPlist "${EXPORT_OPTIONS_PLIST}"
    EXPORTED_IPA="$(find "${DIST_DIR}/export" -maxdepth 1 -name '*.ipa' | head -n 1)"
    if [ -z "${EXPORTED_IPA}" ]; then
      echo "error: xcodebuild -exportArchive did not produce an .ipa" >&2
      exit 1
    fi
    OUT_IPA="${OUT_IPA:-${DIST_DIR}/TotalDrop-iOS-${APP_VERSION}-arm64.ipa}"
    cp "${EXPORTED_IPA}" "${OUT_IPA}"
    write_sha256 "$(dirname "${OUT_IPA}")" "$(basename "${OUT_IPA}")" "SHA256SUMS"
    echo "==> Signed IPA ready at ${OUT_IPA}"
    ;;
esac

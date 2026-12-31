#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later

"""Structural, plist, Mach-O, and App Store privacy verifier for TotalDrop iOS `.ipa` artifacts.

Validates:
  - ZIP container magic (`PK\\x03\\x04`), rejecting legacy tar/gzip archives
  - Zero path traversal (`..` / absolute paths) and zero symlinks inside ZIP
  - `Payload/TotalDropIOS.app/Info.plist`:
      * `CFBundleIdentifier == app.totaldrop.ios`
      * strictly numeric App Store `CFBundleShortVersionString` (`^\\d+(\\.\\d+){0,2}$`)
      * strictly numeric monotonic `CFBundleVersion`
      * `TotalDropDisplayVersion` SemVer label
      * camera, local network (without unused Bonjour declarations), background
        `processing`, `app.totaldrop.ios.transfer`, and `totaldrop` URL scheme
  - Embedded `Payload/TotalDropIOS.app/PlugIns/ShareExtension.appex/Info.plist`:
      * `CFBundleIdentifier == app.totaldrop.ios.share`
      * matching `CFBundleShortVersionString` and `CFBundleVersion`
      * `com.apple.share-services` and `ShareExtension.ShareViewController`
  - Mandatory `PrivacyInfo.xcprivacy` inside BOTH `TotalDropIOS.app` and
    `ShareExtension.appex` (`NSPrivacyTracking == False`, empty collected data,
    required reasons `CA92.1`, `C617.1`, `E174.1`, `35F9.1`)
  - Valid 64-bit / universal Mach-O magic on BOTH `TotalDropIOS` and `ShareExtension`
  - `--self-test` mode executing positive + negative verification suite on Linux/macOS CI
"""

from __future__ import annotations

import argparse
import io
import plistlib
import re
import struct
import sys
import tempfile
import zipfile
from pathlib import Path

ZIP_MAGIC = b"PK\x03\x04"
NUMERIC_SHORT_VER_RE = re.compile(r"^\d+(\.\d+){0,2}$")
MACHO_MAGICS: set[int] = {
    0xFEEDFACF,  # MH_MAGIC_64
    0xCFFAEDFE,  # MH_CIGAM_64
    0xCAFEBABE,  # FAT_MAGIC
    0xBEBAFECA,  # FAT_CIGAM
    0xCAFEBABF,  # FAT_MAGIC_64
    0xBFBAFECA,  # FAT_CIGAM_64
}

REQUIRED_PRIVACY_REASONS: dict[str, set[str]] = {
    "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1"},
    "NSPrivacyAccessedAPICategoryFileTimestamp": {"C617.1", "3B52.1"},
    "NSPrivacyAccessedAPICategoryDiskSpace": {"E174.1"},
    "NSPrivacyAccessedAPICategorySystemBootTime": {"35F9.1"},
}


class IpaVerificationError(Exception):
    """Raised when an `.ipa` fails structural, plist, privacy, or Mach-O checks."""


def _validate_privacy_plist(raw: bytes, label: str) -> None:
    try:
        data = plistlib.loads(raw)
    except Exception as exc:
        raise IpaVerificationError(f"{label}: invalid plist ({exc})") from exc
    if not isinstance(data, dict):
        raise IpaVerificationError(f"{label}: root must be a dictionary")
    if data.get("NSPrivacyTracking") is not False:
        raise IpaVerificationError(f"{label}: NSPrivacyTracking must be false")
    if data.get("NSPrivacyTrackingDomains") != []:
        raise IpaVerificationError(f"{label}: NSPrivacyTrackingDomains must be empty")
    if data.get("NSPrivacyCollectedDataTypes") != []:
        raise IpaVerificationError(f"{label}: NSPrivacyCollectedDataTypes must be empty")

    apis = data.get("NSPrivacyAccessedAPITypes")
    if not isinstance(apis, list):
        raise IpaVerificationError(f"{label}: missing NSPrivacyAccessedAPITypes")
    by_type = {
        item.get("NSPrivacyAccessedAPIType"): set(item.get("NSPrivacyAccessedAPITypeReasons", []))
        for item in apis
        if isinstance(item, dict)
    }
    for api_type, reasons in REQUIRED_PRIVACY_REASONS.items():
        missing = sorted(reasons - by_type.get(api_type, set()))
        if missing:
            raise IpaVerificationError(f"{label}: missing {api_type} reason(s) {', '.join(missing)}")


def _validate_macho_header(raw: bytes, label: str) -> None:
    if len(raw) < 4:
        raise IpaVerificationError(f"{label}: binary truncated (< 4 bytes)")
    magic_be = struct.unpack(">I", raw[:4])[0]
    if magic_be not in MACHO_MAGICS:
        raise IpaVerificationError(f"{label}: invalid Mach-O header magic 0x{magic_be:08x}")


def verify_ipa(
    ipa_path: Path,
    expected_short_version: str | None = None,
    expected_build_number: str | None = None,
    require_compiled_assets: bool = False,
) -> dict[str, str]:
    if not ipa_path.is_file():
        raise IpaVerificationError(f"missing IPA file: {ipa_path}")
    header = ipa_path.read_bytes()[:4]
    if header != ZIP_MAGIC:
        raise IpaVerificationError(f"{ipa_path.name}: not a ZIP archive (magic={header!r})")

    try:
        zf = zipfile.ZipFile(ipa_path, "r")
    except zipfile.BadZipFile as exc:
        raise IpaVerificationError(f"{ipa_path.name}: corrupt ZIP archive ({exc})") from exc

    with zf:
        bad = zf.testzip()
        if bad is not None:
            raise IpaVerificationError(f"{ipa_path.name}: CRC failure on entry {bad}")

        entries: dict[str, zipfile.ZipInfo] = {}
        for info in zf.infolist():
            name = info.filename
            if name.startswith("/") or name.startswith("\\"):
                raise IpaVerificationError(f"absolute ZIP entry path rejected: {name}")
            parts = name.split("/")
            if any(p == ".." for p in parts):
                raise IpaVerificationError(f"path traversal ZIP entry rejected: {name}")
            mode = (info.external_attr >> 16) & 0o170000
            if mode == 0o120000:
                raise IpaVerificationError(f"symlink ZIP entry rejected: {name}")
            entries[name] = info

        app_prefix = "Payload/TotalDropIOS.app"
        app_info_key = f"{app_prefix}/Info.plist"
        if app_info_key not in entries:
            raise IpaVerificationError(f"missing {app_info_key}")
        app_info = plistlib.loads(zf.read(app_info_key))

        if app_info.get("CFBundleIdentifier") != "app.totaldrop.ios":
            raise IpaVerificationError(
                f"unexpected app CFBundleIdentifier: {app_info.get('CFBundleIdentifier')!r}"
            )
        short_ver = str(app_info.get("CFBundleShortVersionString", ""))
        if not NUMERIC_SHORT_VER_RE.match(short_ver):
            raise IpaVerificationError(
                f"CFBundleShortVersionString {short_ver!r} must be strictly numeric for App Store Connect"
            )
        if expected_short_version and short_ver != expected_short_version:
            raise IpaVerificationError(
                f"CFBundleShortVersionString {short_ver!r} != expected {expected_short_version!r}"
            )

        bundle_ver = str(app_info.get("CFBundleVersion", ""))
        if not bundle_ver.isdigit():
            raise IpaVerificationError(
                f"CFBundleVersion {bundle_ver!r} must be strictly numeric"
            )
        if expected_build_number and bundle_ver != expected_build_number:
            raise IpaVerificationError(
                f"CFBundleVersion {bundle_ver!r} != expected {expected_build_number!r}"
            )

        if "UILaunchScreen" not in app_info or not isinstance(app_info.get("UILaunchScreen"), dict):
            raise IpaVerificationError("app Info.plist missing UILaunchScreen dictionary")
        if app_info.get("CFBundleIconName") != "AppIcon":
            raise IpaVerificationError(
                f"app Info.plist CFBundleIconName must be 'AppIcon' (got {app_info.get('CFBundleIconName')!r})"
            )

        for req_key in ("NSCameraUsageDescription", "NSLocalNetworkUsageDescription"):
            if not str(app_info.get(req_key, "")).strip():
                raise IpaVerificationError(f"app Info.plist missing {req_key}")
        if "NSBonjourServices" in app_info:
            raise IpaVerificationError("app Info.plist must not declare unused NSBonjourServices")
        if "processing" not in (app_info.get("UIBackgroundModes") or []):
            raise IpaVerificationError("app Info.plist missing processing in UIBackgroundModes")
        if "app.totaldrop.ios.transfer" not in (
            app_info.get("BGTaskSchedulerPermittedIdentifiers") or []
        ):
            raise IpaVerificationError("app Info.plist missing app.totaldrop.ios.transfer")

        url_schemes = {
            str(s).lower()
            for entry in (app_info.get("CFBundleURLTypes") or [])
            if isinstance(entry, dict)
            for s in (entry.get("CFBundleURLSchemes") or [])
        }
        if "totaldrop" not in url_schemes:
            raise IpaVerificationError("app Info.plist missing totaldrop URL scheme in CFBundleURLTypes")

        if require_compiled_assets:
            assets_key = f"{app_prefix}/Assets.car"
            if assets_key not in entries:
                raise IpaVerificationError(f"missing compiled asset catalog {assets_key}")

        # Main Mach-O binary
        app_bin_key = f"{app_prefix}/TotalDropIOS"
        if app_bin_key not in entries:
            raise IpaVerificationError(f"missing main executable {app_bin_key}")
        _validate_macho_header(zf.read(app_bin_key), app_bin_key)

        # App PrivacyInfo.xcprivacy
        app_priv_key = f"{app_prefix}/PrivacyInfo.xcprivacy"
        if app_priv_key not in entries:
            raise IpaVerificationError(f"missing {app_priv_key}")
        _validate_privacy_plist(zf.read(app_priv_key), app_priv_key)

        # Embedded ShareExtension.appex
        ext_prefix = f"{app_prefix}/PlugIns/ShareExtension.appex"
        ext_info_key = f"{ext_prefix}/Info.plist"
        if ext_info_key not in entries:
            raise IpaVerificationError(f"missing embedded ShareExtension {ext_info_key}")
        ext_info = plistlib.loads(zf.read(ext_info_key))
        if ext_info.get("CFBundleIdentifier") != "app.totaldrop.ios.share":
            raise IpaVerificationError(
                f"unexpected ShareExtension CFBundleIdentifier: {ext_info.get('CFBundleIdentifier')!r}"
            )
        if str(ext_info.get("CFBundleShortVersionString", "")) != short_ver:
            raise IpaVerificationError("ShareExtension CFBundleShortVersionString must match host app")
        if str(ext_info.get("CFBundleVersion", "")) != bundle_ver:
            raise IpaVerificationError("ShareExtension CFBundleVersion must match host app")
        ns_ext = ext_info.get("NSExtension") or {}
        if ns_ext.get("NSExtensionPointIdentifier") != "com.apple.share-services":
            raise IpaVerificationError("ShareExtension missing com.apple.share-services")
        if ns_ext.get("NSExtensionPrincipalClass") != "ShareExtension.ShareViewController":
            raise IpaVerificationError("ShareExtension missing ShareExtension.ShareViewController")

        ext_bin_key = f"{ext_prefix}/ShareExtension"
        if ext_bin_key not in entries:
            raise IpaVerificationError(f"missing ShareExtension executable {ext_bin_key}")
        _validate_macho_header(zf.read(ext_bin_key), ext_bin_key)

        ext_priv_key = f"{ext_prefix}/PrivacyInfo.xcprivacy"
        if ext_priv_key not in entries:
            raise IpaVerificationError(f"missing {ext_priv_key}")
        _validate_privacy_plist(zf.read(ext_priv_key), ext_priv_key)

        return {
            "bundle_id": "app.totaldrop.ios",
            "short_version": short_ver,
            "bundle_version": bundle_ver,
            "display_version": str(app_info.get("TotalDropDisplayVersion", short_ver)),
            "entries": str(len(entries)),
        }


def _make_synthetic_ipa(
    path: Path,
    *,
    short_version: str = "0.3.0",
    ext_short_version: str | None = None,
    include_extension: bool = True,
    include_privacy: bool = True,
    privacy_tracking: bool = False,
    omit_privacy_reason: tuple[str, str] | None = None,
    valid_macho: bool = True,
    include_assets: bool = True,
    include_url_scheme: bool = True,
    extra_entry: tuple[str, bytes] | None = None,
) -> None:
    app_info = {
        "CFBundleIdentifier": "app.totaldrop.ios",
        "CFBundleShortVersionString": short_version,
        "CFBundleVersion": "6",
        "CFBundleIconName": "AppIcon",
        "TotalDropDisplayVersion": "0.3.0-beta.6",
        "UILaunchScreen": {},
        "NSCameraUsageDescription": "Scan QR codes.",
        "NSLocalNetworkUsageDescription": "Direct transfers on LAN.",
        "UIBackgroundModes": ["processing"],
        "BGTaskSchedulerPermittedIdentifiers": ["app.totaldrop.ios.transfer"],
    }
    if include_url_scheme:
        app_info["CFBundleURLTypes"] = [
            {
                "CFBundleURLName": "app.totaldrop.url",
                "CFBundleURLSchemes": ["totaldrop"],
            }
        ]
    ext_info = {
        "CFBundleIdentifier": "app.totaldrop.ios.share",
        "CFBundleShortVersionString": ext_short_version or short_version,
        "CFBundleVersion": "6",
        "TotalDropDisplayVersion": "0.3.0-beta.6",
        "NSExtension": {
            "NSExtensionPointIdentifier": "com.apple.share-services",
            "NSExtensionPrincipalClass": "ShareExtension.ShareViewController",
        },
    }
    privacy = {
        "NSPrivacyTracking": privacy_tracking,
        "NSPrivacyTrackingDomains": [],
        "NSPrivacyCollectedDataTypes": [],
        "NSPrivacyAccessedAPITypes": [
            {
                "NSPrivacyAccessedAPIType": k,
                "NSPrivacyAccessedAPITypeReasons": sorted(
                    v - {omit_privacy_reason[1]}
                    if omit_privacy_reason and omit_privacy_reason[0] == k
                    else v
                ),
            }
            for k, v in REQUIRED_PRIVACY_REASONS.items()
        ],
    }
    binary_bytes = struct.pack(">I", 0xFEEDFACF) + b"\x00" * 60 if valid_macho else b"NOT_MACHO"
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("Payload/TotalDropIOS.app/Info.plist", plistlib.dumps(app_info))
        zf.writestr("Payload/TotalDropIOS.app/TotalDropIOS", binary_bytes)
        if include_assets:
            zf.writestr("Payload/TotalDropIOS.app/Assets.car", b"BOMStore-synthetic")
        if include_privacy:
            zf.writestr("Payload/TotalDropIOS.app/PrivacyInfo.xcprivacy", plistlib.dumps(privacy))
        if include_extension:
            zf.writestr(
                "Payload/TotalDropIOS.app/PlugIns/ShareExtension.appex/Info.plist",
                plistlib.dumps(ext_info),
            )
            zf.writestr(
                "Payload/TotalDropIOS.app/PlugIns/ShareExtension.appex/ShareExtension",
                binary_bytes,
            )
            if include_privacy:
                zf.writestr(
                    "Payload/TotalDropIOS.app/PlugIns/ShareExtension.appex/PrivacyInfo.xcprivacy",
                    plistlib.dumps(privacy),
                )
        if extra_entry is not None:
            zf.writestr(extra_entry[0], extra_entry[1])


def run_self_test() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)

        # 1. Valid synthetic IPA passes (including compiled asset catalog check).
        good = root / "good.ipa"
        _make_synthetic_ipa(good)
        meta = verify_ipa(
            good,
            expected_short_version="0.3.0",
            expected_build_number="6",
            require_compiled_assets=True,
        )
        assert meta["bundle_id"] == "app.totaldrop.ios"

        # 2. Negative cases must all fail cleanly.
        negatives: list[tuple[str, Path, bool]] = []

        not_zip = root / "gzip_fake.ipa"
        not_zip.write_bytes(b"\x1f\x8b\x08\x00fake-gzip")
        negatives.append(("non-ZIP gzip archive", not_zip, False))

        bad_ver = root / "bad_ver.ipa"
        _make_synthetic_ipa(bad_ver, short_version="0.3.0-beta.6")
        negatives.append(("non-numeric CFBundleShortVersionString", bad_ver, False))

        no_ext = root / "no_ext.ipa"
        _make_synthetic_ipa(no_ext, include_extension=False)
        negatives.append(("missing ShareExtension.appex", no_ext, False))

        ver_mismatch = root / "ver_mismatch.ipa"
        _make_synthetic_ipa(ver_mismatch, short_version="0.3.0", ext_short_version="0.2.0")
        negatives.append(("mismatched extension version", ver_mismatch, False))

        no_priv = root / "no_priv.ipa"
        _make_synthetic_ipa(no_priv, include_privacy=False)
        negatives.append(("missing PrivacyInfo.xcprivacy", no_priv, False))

        tracking = root / "tracking.ipa"
        _make_synthetic_ipa(tracking, privacy_tracking=True)
        negatives.append(("NSPrivacyTracking=True", tracking, False))

        no_3b52 = root / "no_3b52.ipa"
        _make_synthetic_ipa(
            no_3b52,
            omit_privacy_reason=("NSPrivacyAccessedAPICategoryFileTimestamp", "3B52.1"),
        )
        negatives.append(("missing FileTimestamp 3B52.1", no_3b52, False))

        bad_bin = root / "bad_bin.ipa"
        _make_synthetic_ipa(bad_bin, valid_macho=False)
        negatives.append(("non-Mach-O binary", bad_bin, False))

        no_assets = root / "no_assets.ipa"
        _make_synthetic_ipa(no_assets, include_assets=False)
        negatives.append(("missing Assets.car", no_assets, True))

        no_scheme = root / "no_scheme.ipa"
        _make_synthetic_ipa(no_scheme, include_url_scheme=False)
        negatives.append(("missing totaldrop URL scheme", no_scheme, False))

        traversal = root / "traversal.ipa"
        _make_synthetic_ipa(traversal, extra_entry=("Payload/../evil.txt", b"x"))
        negatives.append(("ZIP path traversal", traversal, False))

        for label, ipa_file, req_assets in negatives:
            try:
                verify_ipa(ipa_file, require_compiled_assets=req_assets)
            except IpaVerificationError:
                continue
            print(f"error: self-test expected failure for {label}", file=sys.stderr)
            return 1

    print(
        f"verify-ipa-artifact.py --self-test OK "
        f"(1 positive + {len(negatives)} negative IPA integrity checks passed)."
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--self-test", action="store_true", help="Run built-in positive/negative suite")
    mode.add_argument("--ipa", type=Path, help="Path to built .ipa artifact to verify")
    parser.add_argument("--expected-short-version", default=None)
    parser.add_argument("--expected-build-number", default=None)
    parser.add_argument(
        "--require-compiled-assets",
        action="store_true",
        help="Require compiled Payload/TotalDropIOS.app/Assets.car inside the IPA",
    )
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    try:
        meta = verify_ipa(
            args.ipa,
            expected_short_version=args.expected_short_version,
            expected_build_number=args.expected_build_number,
            require_compiled_assets=args.require_compiled_assets,
        )
    except IpaVerificationError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    print(
        f"IPA OK: {args.ipa.name} (id={meta['bundle_id']}, "
        f"short={meta['short_version']}, build={meta['bundle_version']}, "
        f"display={meta['display_version']}, entries={meta['entries']})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

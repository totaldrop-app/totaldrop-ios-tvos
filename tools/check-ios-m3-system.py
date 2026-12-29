#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later

"""Static system-integration and App Store privacy audit for iOS Milestone 3 (M3).

Verifies:
  - `target-ios-arm64/PrivacyInfo.xcprivacy` is valid XML plist declaring
    `NSPrivacyTracking == False`, `NSPrivacyCollectedDataTypes == []`, and
    required reason codes (`CA92.1`, `C617.1`, `3B52.1`, `E174.1`, `35F9.1`).
  - `target-ios-arm64/Info.plist` declares `NSCameraUsageDescription`,
    `NSLocalNetworkUsageDescription` (omitting unused `NSBonjourServices`),
    `UIBackgroundModes` (`processing`), `BGTaskSchedulerPermittedIdentifiers`
    (`app.totaldrop.ios.transfer`), and `totaldrop` URL scheme.
  - `target-ios-arm64/ShareExtension-Info.plist` and
    `target-ios-arm64/ShareExtension-entitlements.plist` declare
    `com.apple.share-services`, `ShareExtension.ShareViewController`, and
    `group.app.totaldrop.ios`.
  - Swift M3 files (`ShareViewController.swift`, `BackgroundLifecycle.swift`,
    `TransferNotificationService.swift`) are present and wired in `Package.swift`.
"""

from __future__ import annotations

import plistlib
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
TARGET_IOS = REPO_ROOT / "target-ios-arm64"
IOS_PKG = REPO_ROOT / "ui-swiftui-ios"


def fail(msg: str) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def load_plist(path: Path) -> dict:
    if not path.is_file():
        fail(f"missing {path.relative_to(REPO_ROOT)}")
    try:
        with path.open("rb") as fh:
            data = plistlib.load(fh)
    except Exception as exc:
        fail(f"invalid XML plist {path.relative_to(REPO_ROOT)}: {exc}")
    if not isinstance(data, dict):
        fail(f"plist root must be dict in {path.relative_to(REPO_ROOT)}")
    return data


def check_privacy_manifest() -> None:
    data = load_plist(TARGET_IOS / "PrivacyInfo.xcprivacy")
    if data.get("NSPrivacyTracking") is not False:
        fail("PrivacyInfo.xcprivacy: NSPrivacyTracking must be false")
    if data.get("NSPrivacyTrackingDomains") != []:
        fail("PrivacyInfo.xcprivacy: NSPrivacyTrackingDomains must be empty")
    if data.get("NSPrivacyCollectedDataTypes") != []:
        fail("PrivacyInfo.xcprivacy: NSPrivacyCollectedDataTypes must be empty")

    apis = data.get("NSPrivacyAccessedAPITypes")
    if not isinstance(apis, list):
        fail("PrivacyInfo.xcprivacy: missing NSPrivacyAccessedAPITypes array")
    by_type = {
        item.get("NSPrivacyAccessedAPIType"): set(item.get("NSPrivacyAccessedAPITypeReasons", []))
        for item in apis
        if isinstance(item, dict)
    }
    expected = {
        "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1"},
        "NSPrivacyAccessedAPICategoryFileTimestamp": {"C617.1", "3B52.1"},
        "NSPrivacyAccessedAPICategoryDiskSpace": {"E174.1"},
        "NSPrivacyAccessedAPICategorySystemBootTime": {"35F9.1"},
    }
    for api_type, reasons in expected.items():
        missing = sorted(reasons - by_type.get(api_type, set()))
        if missing:
            fail(f"PrivacyInfo.xcprivacy: missing {api_type} reason(s) {', '.join(missing)}")


def check_ios_info_plist() -> None:
    data = load_plist(TARGET_IOS / "Info.plist")
    for key in ("NSCameraUsageDescription", "NSLocalNetworkUsageDescription"):
        val = data.get(key)
        if not isinstance(val, str) or len(val.strip()) < 10:
            fail(f"target-ios-arm64/Info.plist: missing or too-short {key}")
    if "NSBonjourServices" in data:
        fail("target-ios-arm64/Info.plist: unused NSBonjourServices must be omitted (no mDNS/Bonjour in core)")

    import json

    localizable_path = REPO_ROOT / "ui-swiftui-ios" / "Resources" / "Localizable.xcstrings"
    info_xcstrings_path = REPO_ROOT / "ui-swiftui-ios" / "Resources" / "InfoPlist.xcstrings"
    if not info_xcstrings_path.is_file():
        fail("missing ui-swiftui-ios/Resources/InfoPlist.xcstrings (35-language system permission strings)")
    canonical_locales = sorted(
        json.loads(localizable_path.read_text(encoding="utf-8"))["strings"]["verificationTitle"]["localizations"].keys()
    )
    info_xc = json.loads(info_xcstrings_path.read_text(encoding="utf-8"))
    for key in ("NSCameraUsageDescription", "NSLocalNetworkUsageDescription"):
        locs = (info_xc.get("strings") or {}).get(key, {}).get("localizations") or {}
        missing = [lang for lang in canonical_locales if not (locs.get(lang, {}).get("stringUnit", {}).get("value") or "").strip()]
        if missing:
            fail(f"InfoPlist.xcstrings: {key} missing locales: {missing}")

    bg_modes = data.get("UIBackgroundModes")
    if not isinstance(bg_modes, list) or "processing" not in bg_modes:
        fail("target-ios-arm64/Info.plist: UIBackgroundModes must include processing")
    bg_ids = data.get("BGTaskSchedulerPermittedIdentifiers")
    if not isinstance(bg_ids, list) or "app.totaldrop.ios.transfer" not in bg_ids:
        fail(
            "target-ios-arm64/Info.plist: BGTaskSchedulerPermittedIdentifiers must include app.totaldrop.ios.transfer"
        )
    url_types = data.get("CFBundleURLTypes")
    schemes = [
        scheme
        for entry in (url_types if isinstance(url_types, list) else [])
        if isinstance(entry, dict)
        for scheme in (entry.get("CFBundleURLSchemes") or [])
    ]
    if "totaldrop" not in schemes:
        fail("target-ios-arm64/Info.plist: CFBundleURLTypes must register totaldrop scheme")


def check_share_extension_plists() -> None:
    info = load_plist(TARGET_IOS / "ShareExtension-Info.plist")
    if info.get("CFBundleIdentifier") != "app.totaldrop.ios.share":
        fail("ShareExtension-Info.plist: CFBundleIdentifier must be app.totaldrop.ios.share")
    ext = info.get("NSExtension")
    if not isinstance(ext, dict):
        fail("ShareExtension-Info.plist: missing NSExtension dictionary")
    if ext.get("NSExtensionPointIdentifier") != "com.apple.share-services":
        fail("ShareExtension-Info.plist: NSExtensionPointIdentifier must be com.apple.share-services")
    if ext.get("NSExtensionPrincipalClass") != "ShareExtension.ShareViewController":
        fail(
            "ShareExtension-Info.plist: NSExtensionPrincipalClass must be ShareExtension.ShareViewController"
        )

    ent = load_plist(TARGET_IOS / "ShareExtension-entitlements.plist")
    groups = ent.get("com.apple.security.application-groups")
    if not isinstance(groups, list) or "group.app.totaldrop.ios" not in groups:
        fail(
            "ShareExtension-entitlements.plist: com.apple.security.application-groups must include group.app.totaldrop.ios"
        )


def check_swift_wiring() -> None:
    required_files = (
        IOS_PKG / "Sources" / "ShareExtension" / "ShareViewController.swift",
        IOS_PKG / "Sources" / "TotalDropIOS" / "BackgroundLifecycle.swift",
        IOS_PKG / "Sources" / "TotalDropIOS" / "TransferNotificationService.swift",
    )
    for path in required_files:
        if not path.is_file():
            fail(f"missing required M3 Swift file: {path.relative_to(REPO_ROOT)}")

    pkg_text = (IOS_PKG / "Package.swift").read_text(encoding="utf-8")
    if '.linkedFramework("UserNotifications")' not in pkg_text:
        fail("ui-swiftui-ios/Package.swift: missing UserNotifications framework link")

    bg_text = (IOS_PKG / "Sources" / "TotalDropIOS" / "BackgroundLifecycle.swift").read_text(
        encoding="utf-8"
    )
    for needle in ("beginBackgroundTask", "isIdleTimerDisabled", "buildCheckpointJSON", "parseCheckpoint"):
        if needle not in bg_text:
            fail(f"BackgroundLifecycle.swift missing required M3 symbol: {needle!r}")

    notif_text = (
        IOS_PKG / "Sources" / "TotalDropIOS" / "TransferNotificationService.swift"
    ).read_text(encoding="utf-8")
    for needle in ("guard !isAppInForeground", "UNUserNotificationCenter"):
        if needle not in notif_text:
            fail(f"TransferNotificationService.swift missing required M3 invariant: {needle!r}")


def main() -> int:
    check_privacy_manifest()
    check_ios_info_plist()
    check_share_extension_plists()
    check_swift_wiring()
    print(
        "iOS M3 system-integration & PrivacyInfo.xcprivacy audit OK "
        "(0 tracking/data collection, 4 API categories, 5 required reason codes, 35-lang InfoPlist.xcstrings, no unused Bonjour, ShareExtension/BGTask wired)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

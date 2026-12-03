#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later

"""Static UI, l10n, Kose mark, and C ABI parity audit for iOS Milestone 2 (M2).

Verifies:
  - Every `model.l10n("<key>")` and `model.formatMessage("<key>")` key in
    `ui-swiftui-ios/Sources/TotalDropIOS/*.swift` exists in `l10n/app/app_en.arb`.
  - Zero hardcoded user-facing English literals in `SendView.swift`,
    `ReceiveView.swift`, and `TotalDropIOSApp.swift` SwiftUI controls.
  - Exact `docs/tasarim.md` §2 constants and Reduced Motion / RTL invariants in
    `KoseMark.swift`.
  - Required M2 safety/UX flows (`cancelTransferTitle`, `privacyModeConfirmTitle`,
    `PhotosPicker`, `QRCodeScannerSheet`, `QRImageDecoder`, `IOSSettingsStore`,
    LTR isolation for transfer codes and verification words).
  - Exact symbol parity between `totaldrop_apple_mobile_ffi.h` and
    `tools/verify-xcframework.py` `REQUIRED_EXPORTED_SYMBOLS`.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
IOS_SRC = REPO_ROOT / "ui-swiftui-ios" / "Sources" / "TotalDropIOS"
ARB_EN = REPO_ROOT / "l10n" / "app" / "app_en.arb"
HEADER_PATH = (
    REPO_ROOT / "crates" / "totaldrop-apple-mobile-ffi" / "include" / "totaldrop_apple_mobile_ffi.h"
)
VERIFY_XCF_PATH = REPO_ROOT / "tools" / "verify-xcframework.py"

UI_CALL_PREFIX_RE = re.compile(
    r'\b(?:Text|Label|Button|Section|Toggle|DisclosureGroup|navigationTitle|accessibilityLabel|accessibilityHint)\s*\(\s*"'
)
L10N_KEY_RE = re.compile(r'\b(?:l10n|formatMessage)\s*\(\s*"([A-Za-z0-9_]+)"')
HEADER_SYM_RE = re.compile(r"\b(totaldrop_mobile_[a-z0-9_]+)\s*\(")
VERIFY_SYM_RE = re.compile(r'"(totaldrop_mobile_[a-z0-9_]+)"')


def fail(msg: str) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def extract_static_text_outside_interpolations(line: str, quote_pos: int) -> str:
    """Scan a Swift string literal starting at `quote_pos` (`\"`), returning only
    static text segments outside `\\(...)` interpolations."""
    i = quote_pos + 1
    n = len(line)
    static_chunks: list[str] = []
    while i < n:
        ch = line[i]
        if ch == "\\":
            if i + 1 < n and line[i + 1] == "(":
                # Skip balanced `(...)` inside interpolation, respecting nested strings.
                i += 2
                depth = 1
                in_nested_str = False
                while i < n and depth > 0:
                    c = line[i]
                    if in_nested_str:
                        if c == "\\" and i + 1 < n:
                            i += 2
                            continue
                        if c == '"':
                            in_nested_str = False
                    else:
                        if c == '"':
                            in_nested_str = True
                        elif c == "(":
                            depth += 1
                        elif c == ")":
                            depth -= 1
                    i += 1
                continue
            i += 2
            continue
        if ch == '"':
            break
        static_chunks.append(ch)
        i += 1
    return "".join(static_chunks)


def check_l10n_keys() -> int:
    arb = json.loads(ARB_EN.read_text(encoding="utf-8"))
    valid_keys = {k for k in arb if not k.startswith("@")}
    checked = 0
    for swift_file in sorted(IOS_SRC.glob("*.swift")):
        text = swift_file.read_text(encoding="utf-8")
        for match in L10N_KEY_RE.finditer(text):
            key = match.group(1)
            checked += 1
            if key not in valid_keys:
                fail(f"{swift_file.relative_to(REPO_ROOT)}: unknown l10n key {key!r} not in l10n/app/app_en.arb")
    if checked < 40:
        fail(f"expected >= 40 l10n key references across TotalDropIOS, found only {checked}")
    return checked


def check_no_hardcoded_ui_strings() -> None:
    for name in ("SendView.swift", "ReceiveView.swift", "TotalDropIOSApp.swift"):
        path = IOS_SRC / name
        if not path.is_file():
            fail(f"missing {path.relative_to(REPO_ROOT)}")
        text = path.read_text(encoding="utf-8")
        for idx, line in enumerate(text.splitlines(), start=1):
            stripped = line.strip()
            if stripped.startswith("//"):
                continue
            for match in UI_CALL_PREFIX_RE.finditer(line):
                static_text = extract_static_text_outside_interpolations(line, match.end() - 1)
                if re.search(r"[A-Za-z]", static_text):
                    fail(
                        f"{path.relative_to(REPO_ROOT)}:{idx}: hardcoded UI string literal {static_text!r} "
                        f"(must use 35-language totaldrop-l10n key)"
                    )


def check_kose_mark_invariants() -> None:
    path = IOS_SRC / "KoseMark.swift"
    if not path.is_file():
        fail("missing ui-swiftui-ios/Sources/TotalDropIOS/KoseMark.swift")
    text = path.read_text(encoding="utf-8")
    required_tokens = (
        "canvasSize: Double = 112.0",
        "centerX: Double = 55.0",
        "centerY: Double = 57.0",
        "radius: Double = 42.0",
        "cornerX: Double = 97.0",
        "cornerY: Double = 15.0",
        "cycleSeconds: Double = 3.2",
        "quarterSeconds: Double = 0.8",
        "turnSeconds: Double = 0.6",
        "0x6D",
        "0x4A",
        "0xE0",
        "0xA6",
        "0x8B",
        "0xFF",
        "accessibilityReduceMotion",
        ".environment(\\.layoutDirection, .leftToRight)",
    )
    for token in required_tokens:
        if token not in text:
            fail(f"KoseMark.swift missing required docs/tasarim.md invariant: {token!r}")


def check_m2_flows() -> None:
    send_text = (IOS_SRC / "SendView.swift").read_text(encoding="utf-8")
    recv_text = (IOS_SRC / "ReceiveView.swift").read_text(encoding="utf-8")
    app_text = (IOS_SRC / "TotalDropIOSApp.swift").read_text(encoding="utf-8")

    for label, text, needles in (
        (
            "SendView.swift",
            send_text,
            (
                "PhotosPicker",
                "StagedPhotoMedia",
                "KoseMarkView",
                "cancelTransferTitle",
                "sendTextTooLong" if False else "tooLongMessage",
                "sendClipboard",
                ".environment(\\.layoutDirection, .leftToRight)",
            ),
        ),
        (
            "ReceiveView.swift",
            recv_text,
            (
                "QRCodeScannerSheet",
                "QRImageDecoder",
                "PhotosPicker",
                "codeSuggestions",
                "KoseMarkView",
                "cancelTransferTitle",
                "receiveTextHidden",
                ".environment(\\.layoutDirection, .leftToRight)",
            ),
        ),
        (
            "TotalDropIOSApp.swift",
            app_text,
            (
                "IOSSettingsStore",
                "privacyModeConfirmTitle",
                "validateServerURL",
                "inspectSendText",
                "codeSuggestions",
                "formatMessage",
            ),
        ),
    ):
        for needle in needles:
            if needle not in text:
                fail(f"{label} missing required M2 integration: {needle!r}")


def check_c_abi_symbol_parity() -> int:
    hdr_syms = set(HEADER_SYM_RE.findall(HEADER_PATH.read_text(encoding="utf-8")))
    verify_syms = set(VERIFY_SYM_RE.findall(VERIFY_XCF_PATH.read_text(encoding="utf-8")))
    if hdr_syms != verify_syms:
        missing = sorted(hdr_syms - verify_syms)
        extra = sorted(verify_syms - hdr_syms)
        fail(
            f"C ABI symbol mismatch between header and verify-xcframework.py: "
            f"missing_in_verifier={missing}, extra_in_verifier={extra}"
        )
    if len(hdr_syms) < 23:
        fail(f"expected >= 23 totaldrop_mobile_* C ABI exports, found {len(hdr_syms)}")
    return len(hdr_syms)


def main() -> int:
    l10n_refs = check_l10n_keys()
    check_no_hardcoded_ui_strings()
    check_kose_mark_invariants()
    check_m2_flows()
    sym_count = check_c_abi_symbol_parity()
    print(
        f"iOS M2 UI & C ABI static audit OK: {l10n_refs} valid l10n key refs, "
        f"0 hardcoded English UI strings, KoseMark spec verified, {sym_count} C ABI symbols aligned."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

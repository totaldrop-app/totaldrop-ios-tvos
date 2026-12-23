#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later

"""Static UI, l10n, Beam Drop mark (ADR 0030), T19, and C ABI parity audit for iOS Milestone 2 (M2).

Verifies:
  - Every `model.l10n("<key>")` and `model.formatMessage("<key>")` key in
    `ui-swiftui-ios/Sources/TotalDropIOS/*.swift` exists in `l10n/app/app_en.arb`.
  - Zero hardcoded user-facing English literals in `SendView.swift`,
    `ReceiveView.swift`, and `TotalDropIOSApp.swift` SwiftUI controls.
  - Exact ADR 0030 Beam Drop / Beam Pulse constants and Reduced Motion / RTL
    invariants in `BeamDropMark.swift`, plus T19 no-auto-connect checks.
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


def check_beam_drop_mark_invariants() -> None:
    path = IOS_SRC / "BeamDropMark.swift"
    if not path.is_file():
        fail("missing ui-swiftui-ios/Sources/TotalDropIOS/BeamDropMark.swift")
    if (IOS_SRC / "KoseMark.swift").exists():
        fail("retired KoseMark.swift must be removed in favour of ADR 0030 BeamDropMark.swift")
    text = path.read_text(encoding="utf-8")
    required_tokens = (
        "canvasSize: Double = 112.0",
        "centerX: Double = 56.0",
        "centerY: Double = 62.5",
        "radius: Double = 35.0",
        "apexX: Double = 56.0",
        "apexY: Double = 13.0",
        "beamWidth: Double = 9.5",
        "cycleSeconds: Double = 2.4",
        "phaseSeconds: Double = 0.8",
        "maxPulseOffset: Double = 2.0",
        "0x14",
        "0x16",
        "0x1D",
        "0xF2",
        "0xF4",
        "0xF8",
        "accessibilityReduceMotion",
        ".environment(\\.layoutDirection, .leftToRight)",
    )
    for token in required_tokens:
        if token not in text:
            fail(f"BeamDropMark.swift missing required ADR 0030 invariant: {token!r}")


def check_m2_flows() -> None:
    send_text = (IOS_SRC / "SendView.swift").read_text(encoding="utf-8")
    recv_text = (IOS_SRC / "ReceiveView.swift").read_text(encoding="utf-8")
    app_text = (IOS_SRC / "TotalDropIOSApp.swift").read_text(encoding="utf-8")

    # T19 security invariant: links and scanned QR codes must only fill receiveCodeInput,
    # never auto-connect to the rendezvous server without explicit user tap on Connect.
    # Enforce both static checks and presence of the behavioral Swift spy test verifying
    # `bridge.startReceive` is never invoked by link or QR routing.
    if re.search(r"applyScannedQRPayload\([^)]*\)\s*\{\s*model\.connectToSender\(\)", recv_text):
        fail("ReceiveView.swift: T19 violation — scanned QR code must not auto-call connectToSender()")
    handle_url_block = re.search(
        r"public func handleUniversalLink\(_ url: URL\) \{(.*?)\n    \}",
        app_text,
        flags=re.S,
    )
    if handle_url_block and "connectToSender()" in handle_url_block.group(1):
        fail("TotalDropIOSApp.swift: T19 violation — handleUniversalLink must not auto-call connectToSender()")
    tests_text = (
        REPO_ROOT / "ui-swiftui-ios" / "Tests" / "TotalDropIOSTests" / "MobileBridgeTests.swift"
    ).read_text(encoding="utf-8")
    for marker in (
        "func universalLinkAndQRNeverAutoConnect(",
        "startReceiveCount == 0",
        "model.handleUniversalLink(",
        "model.applyScannedQRPayload(",
    ):
        if marker not in tests_text:
            fail(f"MobileBridgeTests.swift missing behavioral T19 spy assertion: {marker!r}")

    for label, text, needles in (
        (
            "SendView.swift",
            send_text,
            (
                "PhotosPicker",
                "StagedPhotoMedia",
                "BeamDropMarkView",
                "cancelTransferTitle",
                "tooLongMessage",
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
                "BeamDropMarkView",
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


def _extract_required_exported_symbols(path: Path) -> set[str]:
    import ast

    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    for node in tree.body:
        target_name = None
        value = None
        if isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name):
            target_name = node.target.id
            value = node.value
        elif isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            target_name = node.targets[0].id
            value = node.value
        if target_name == "REQUIRED_EXPORTED_SYMBOLS" and isinstance(value, (ast.Tuple, ast.List)):
            return {
                elt.value
                for elt in value.elts
                if isinstance(elt, ast.Constant) and isinstance(elt.value, str)
            }
    fail("tools/verify-xcframework.py missing REQUIRED_EXPORTED_SYMBOLS tuple assignment")
    return set()


def check_c_abi_symbol_parity() -> int:
    hdr_syms = set(HEADER_SYM_RE.findall(HEADER_PATH.read_text(encoding="utf-8")))
    verify_syms = _extract_required_exported_symbols(VERIFY_XCF_PATH)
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
    check_beam_drop_mark_invariants()
    check_m2_flows()
    sym_count = check_c_abi_symbol_parity()
    print(
        f"iOS M2 UI & C ABI static audit OK: {l10n_refs} valid l10n key refs, "
        f"0 hardcoded English UI strings, BeamDropMark (ADR 0030) & T19 verified, {sym_count} C ABI symbols aligned."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

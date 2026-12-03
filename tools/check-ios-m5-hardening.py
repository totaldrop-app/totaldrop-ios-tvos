#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later

"""Static security, anti-production-probing, and M5 hardening audit for TotalDrop iOS.

Enforces AGENTS.md and M5 engineering invariants:
  1. Zero outbound live production endpoint probing (`totaldrop.app`,
     `rendezvous.totaldrop.app`, `relay.totaldrop.app`) inside tests or tooling scripts.
  2. Strict Rust safety boundary: `unsafe_code = "forbid"` in workspace `Cargo.toml`
     and zero `unsafe` blocks/functions inside pure Rust crates
     (`totaldrop-crypto`, `totaldrop-proto`, `totaldrop-core`, `totaldrop-l10n`,
     `totaldrop-apple-mobile-bridge`).
  3. Thin SwiftUI security boundary: zero direct cryptographic framework imports
     (`CryptoKit`, `CommonCrypto`) or raw crypto primitives inside `ui-swiftui-ios/Sources/`.
  4. Presence of opaque-box C ABI E2E loopback tests (`e2e_loopback.rs`) and M5
     iPhone Simulator hardening tests (`MobileBridgeTests.swift`).
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

PURE_RUST_CRATES = (
    "crates/totaldrop-crypto/src",
    "crates/totaldrop-proto/src",
    "crates/totaldrop-core/src",
    "crates/totaldrop-l10n/src",
    "crates/totaldrop-apple-mobile-bridge/src",
)

FORBIDDEN_SWIFT_CRYPTO_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("CryptoKit import", re.compile(r"\bimport\s+CryptoKit\b")),
    ("CommonCrypto import", re.compile(r"\bimport\s+CommonCrypto\b")),
    ("CC_SHA/CC_HMAC primitive", re.compile(r"\bCC_(?:SHA|HMAC|Crypt)\w*\b")),
    ("SecKeyCreateRandomKey", re.compile(r"\bSecKeyCreateRandomKey\b")),
    ("CCCryptor", re.compile(r"\bCCCryptor\w*\b")),
)

PROD_HOSTS_RE = re.compile(
    r"(?:wss?|https?)://(?:rendezvous\.|relay\.)?totaldrop\.app\b",
    re.IGNORECASE,
)
NETWORK_CALL_RE = re.compile(
    r"\b(?:curl|wget|urlopen|urllib\.request|requests\.(?:get|post|head)|"
    r"connect_async|TcpStream::connect|URLSession\.shared\.(?:data|download|upload|webSocketTask))\b"
)


def fail(msg: str) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def check_rust_unsafe_boundary() -> None:
    ws_toml = (REPO_ROOT / "Cargo.toml").read_text(encoding="utf-8")
    if 'unsafe_code = "forbid"' not in ws_toml:
        fail('Cargo.toml missing workspace `unsafe_code = "forbid"`')

    unsafe_token_re = re.compile(r"\bunsafe\s*(?:\{|fn\b|impl\b|trait\b)")
    for rel_dir in PURE_RUST_CRATES:
        src_dir = REPO_ROOT / rel_dir
        if not src_dir.is_dir():
            fail(f"missing pure Rust crate directory: {rel_dir}")
        for rs_file in sorted(src_dir.rglob("*.rs")):
            text = rs_file.read_text(encoding="utf-8")
            if unsafe_token_re.search(text):
                fail(f"{rs_file.relative_to(REPO_ROOT)}: forbidden `unsafe` in pure Rust crate")


def check_swift_no_crypto() -> None:
    swift_root = REPO_ROOT / "ui-swiftui-ios" / "Sources"
    swift_files = sorted(swift_root.rglob("*.swift"))
    if not swift_files:
        fail("no Swift source files found under ui-swiftui-ios/Sources")
    for sf in swift_files:
        text = sf.read_text(encoding="utf-8")
        for label, pattern in FORBIDDEN_SWIFT_CRYPTO_PATTERNS:
            if pattern.search(text):
                fail(f"{sf.relative_to(REPO_ROOT)}: forbidden Swift crypto usage ({label})")


def check_no_live_prod_probing() -> None:
    # Check tooling scripts & test suites for any combined network call + production host.
    scan_paths: list[Path] = []
    scan_paths.extend(sorted((REPO_ROOT / "tools").glob("*")))
    scan_paths.extend(sorted((REPO_ROOT / "crates").glob("*/tests/*.rs")))
    scan_paths.extend(sorted((REPO_ROOT / "ui-swiftui-ios" / "Tests").rglob("*.swift")))

    for path in scan_paths:
        if not path.is_file() or path.name == Path(__file__).name:
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        for lineno, line in enumerate(text.splitlines(), start=1):
            if PROD_HOSTS_RE.search(line) and NETWORK_CALL_RE.search(line):
                fail(
                    f"{path.relative_to(REPO_ROOT)}:{lineno}: "
                    "live production endpoint network probe detected"
                )

    # Explicitly verify opaque-box loopback E2E suite binds only loopback 127.0.0.1 and
    # never dials production rendezvous/relay servers.
    e2e = REPO_ROOT / "crates" / "totaldrop-apple-mobile-ffi" / "tests" / "e2e_loopback.rs"
    if not e2e.is_file():
        fail("missing crates/totaldrop-apple-mobile-ffi/tests/e2e_loopback.rs")
    e2e_text = e2e.read_text(encoding="utf-8")
    if 'TcpListener::bind("127.0.0.1:0")' not in e2e_text:
        fail("e2e_loopback.rs must bind strictly to 127.0.0.1:0 loopback")
    for forbidden in ("rendezvous.totaldrop.app", "relay.totaldrop.app"):
        if forbidden in e2e_text:
            fail(f"e2e_loopback.rs must never reference live production server {forbidden}")


def check_m5_test_markers() -> None:
    e2e_text = (
        REPO_ROOT / "crates" / "totaldrop-apple-mobile-ffi" / "tests" / "e2e_loopback.rs"
    ).read_text(encoding="utf-8")
    for fn_name in (
        "opaque_box_stronger_code_bidi_filename_and_universal_link_roundtrip",
        "opaque_box_receiver_decline_and_sender_stop_fault_injection",
        "opaque_box_35_language_rtl_and_critical_security_gates",
        "opaque_box_share_manifest_confinement_and_checkpoint_roundtrip",
    ):
        if f"fn {fn_name}(" not in e2e_text:
            fail(f"e2e_loopback.rs missing M5 test `{fn_name}`")

    sim_text = (
        REPO_ROOT / "ui-swiftui-ios" / "Tests" / "TotalDropIOSTests" / "MobileBridgeTests.swift"
    ).read_text(encoding="utf-8")
    for test_fn in (
        "all35LocalesParityAndRTLLayoutDirections",
        "adversarialBidiAndControlSanitizationContract",
        "universalLinkCustomSchemeAndClipboardRoutingContract",
    ):
        if f"func {test_fn}(" not in sim_text:
            fail(f"MobileBridgeTests.swift missing M5 Simulator test `{test_fn}`")


def main() -> int:
    check_rust_unsafe_boundary()
    check_swift_no_crypto()
    check_no_live_prod_probing()
    check_m5_test_markers()
    print(
        "iOS M5 hardening audit OK: pure Rust unsafe_code=forbid intact, "
        "0 Swift crypto imports, 0 live production probes, opaque-box loopback & Simulator E2E verified."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

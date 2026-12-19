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

import argparse
import re
import sys
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

PURE_RUST_CRATES = (
    "crates/totaldrop-crypto",
    "crates/totaldrop-proto",
    "crates/totaldrop-core",
    "crates/totaldrop-l10n",
    "crates/totaldrop-apple-mobile-bridge",
)

REQUIRED_RUST_E2E_TESTS = (
    "opaque_box_stronger_code_bidi_filename_and_universal_link_roundtrip",
    "opaque_box_receiver_decline_and_sender_stop_fault_injection",
    "opaque_box_35_language_rtl_and_critical_security_gates",
    "opaque_box_share_manifest_confinement_and_checkpoint_roundtrip",
)

REQUIRED_SWIFT_SIM_TESTS = (
    "all35LocalesParityAndRTLLayoutDirections",
    "adversarialBidiAndControlSanitizationContract",
    "universalLinkCustomSchemeAndClipboardRoutingContract",
    "universalLinkAndQRNeverAutoConnect",
)

FORBIDDEN_SWIFT_CRYPTO_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("CryptoKit import", re.compile(r"\bimport\s+CryptoKit\b")),
    ("CommonCrypto import", re.compile(r"\bimport\s+CommonCrypto\b")),
    ("CC_SHA/CC_HMAC primitive", re.compile(r"\bCC_(?:SHA|HMAC|Crypt)\w*\b")),
    ("SecKeyCreateRandomKey", re.compile(r"\bSecKeyCreateRandomKey\b")),
    ("CCCryptor", re.compile(r"\bCCCryptor\w*\b")),
)

PROD_HOSTS_RE = re.compile(
    r"(?:wss?|https?)://(?:rendezvous\.|relay\.)?totaldrop\.app\b|\bstun\.cloudflare\.com\b",
    re.IGNORECASE,
)
NETWORK_CALL_RE = re.compile(
    r"\b(?:curl|wget|urlopen|urllib\.request|requests\.(?:get|post|head)|"
    r"connect_async|TcpStream::connect|URLSession\.shared\.(?:data|download|upload|webSocketTask))\b"
)


def fail(msg: str) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def strip_c_style_comments(text: str) -> str:
    """Remove `/* ... */` and `// ...` comments while preserving line structure."""
    without_block = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//[^\n]*", "", without_block)


def check_rust_unsafe_boundary() -> None:
    ws_data = tomllib.loads((REPO_ROOT / "Cargo.toml").read_text(encoding="utf-8"))
    unsafe_lint = ws_data.get("workspace", {}).get("lints", {}).get("rust", {}).get("unsafe_code")
    if unsafe_lint != "forbid":
        fail(
            f'Cargo.toml workspace.lints.rust.unsafe_code must be "forbid" (got {unsafe_lint!r})'
        )

    unsafe_token_re = re.compile(r"\bunsafe\s*(?:\{|fn\b|impl\b|trait\b)")
    for crate_rel in PURE_RUST_CRATES:
        crate_dir = REPO_ROOT / crate_rel
        manifest = crate_dir / "Cargo.toml"
        if not manifest.is_file():
            fail(f"missing pure Rust crate manifest: {crate_rel}/Cargo.toml")
        crate_data = tomllib.loads(manifest.read_text(encoding="utf-8"))
        if crate_data.get("lints", {}).get("workspace") is not True:
            fail(
                f"{crate_rel}/Cargo.toml must set `[lints] workspace = true` "
                'so workspace `unsafe_code = "forbid"` is enforced by rustc'
            )

        src_dir = crate_dir / "src"
        if not src_dir.is_dir():
            fail(f"missing pure Rust crate src directory: {crate_rel}/src")
        for rs_file in sorted(src_dir.rglob("*.rs")):
            text = strip_c_style_comments(rs_file.read_text(encoding="utf-8"))
            if unsafe_token_re.search(text):
                fail(f"{rs_file.relative_to(REPO_ROOT)}: forbidden `unsafe` in pure Rust crate")


def check_swift_no_crypto() -> None:
    swift_root = REPO_ROOT / "ui-swiftui-ios" / "Sources"
    swift_files = sorted(swift_root.rglob("*.swift"))
    if not swift_files:
        fail("no Swift source files found under ui-swiftui-ios/Sources")
    for sf in swift_files:
        text = strip_c_style_comments(sf.read_text(encoding="utf-8"))
        for label, pattern in FORBIDDEN_SWIFT_CRYPTO_PATTERNS:
            if pattern.search(text):
                fail(f"{sf.relative_to(REPO_ROOT)}: forbidden Swift crypto usage ({label})")


def check_no_live_prod_probing() -> None:
    # Whole-file check across tooling scripts & test suites so a production host
    # URL on one line and a network call on another cannot bypass the audit.
    scan_paths: list[Path] = []
    scan_paths.extend(sorted((REPO_ROOT / "tools").glob("*")))
    scan_paths.extend(sorted((REPO_ROOT / "crates").glob("*/tests/*.rs")))
    scan_paths.extend(sorted((REPO_ROOT / "ui-swiftui-ios" / "Tests").rglob("*.swift")))
    tvos_tests = REPO_ROOT / "ui-swiftui-tvos" / "Tests"
    if tvos_tests.is_dir():
        scan_paths.extend(sorted(tvos_tests.rglob("*.swift")))

    for path in scan_paths:
        if not path.is_file() or path.name == Path(__file__).name:
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        if PROD_HOSTS_RE.search(text) and NETWORK_CALL_RE.search(text):
            fail(
                f"{path.relative_to(REPO_ROOT)}: "
                "file contains both a live production host URL and a network call"
            )

    # Also audit inline `#[cfg(test)]` modules inside `crates/*/src/**/*.rs`
    # without flagging production default host constants outside tests.
    for rs_path in sorted((REPO_ROOT / "crates").glob("*/src/**/*.rs")):
        if not rs_path.is_file():
            continue
        text = rs_path.read_text(encoding="utf-8", errors="replace")
        cfg_test = re.search(r"#\[cfg\(test\)\]", text)
        if cfg_test is None:
            continue
        test_slice = text[cfg_test.start() :]
        if PROD_HOSTS_RE.search(test_slice) and NETWORK_CALL_RE.search(test_slice):
            fail(
                f"{rs_path.relative_to(REPO_ROOT)}: "
                "#[cfg(test)] block contains both a live production host URL and a network call"
            )

    # Explicitly verify opaque-box loopback E2E suite binds only loopback 127.0.0.1 and
    # never dials production rendezvous/relay/STUN servers.
    e2e = REPO_ROOT / "crates" / "totaldrop-apple-mobile-ffi" / "tests" / "e2e_loopback.rs"
    if not e2e.is_file():
        fail("missing crates/totaldrop-apple-mobile-ffi/tests/e2e_loopback.rs")
    e2e_text = e2e.read_text(encoding="utf-8")
    if 'TcpListener::bind("127.0.0.1:0")' not in e2e_text:
        fail("e2e_loopback.rs must bind strictly to 127.0.0.1:0 loopback")
    for forbidden in ("rendezvous.totaldrop.app", "relay.totaldrop.app", "stun.cloudflare.com"):
        if forbidden in e2e_text:
            fail(f"e2e_loopback.rs must never reference live production server {forbidden}")


def check_m5_tests(rust_test_log: Path | None) -> None:
    e2e_raw = (
        REPO_ROOT / "crates" / "totaldrop-apple-mobile-ffi" / "tests" / "e2e_loopback.rs"
    ).read_text(encoding="utf-8")
    e2e_code = strip_c_style_comments(e2e_raw)
    for fn_name in REQUIRED_RUST_E2E_TESTS:
        attr_block = re.search(
            rf"((?:#\[[^\]]+\]\s*)+)fn\s+{re.escape(fn_name)}\s*\(",
            e2e_code,
        )
        if not attr_block or "#[test]" not in attr_block.group(1):
            fail(f"e2e_loopback.rs missing active `#[test]` for `{fn_name}`")
        if re.search(r"#\[\s*ignore\b", attr_block.group(1)):
            fail(f"e2e_loopback.rs must not `#[ignore]` M5 test `{fn_name}`")

    if rust_test_log is not None:
        log_text = rust_test_log.read_text(encoding="utf-8", errors="replace")
        for fn_name in REQUIRED_RUST_E2E_TESTS:
            if not re.search(rf"test\s+{re.escape(fn_name)}\s+\.\.\.\s+ok\b", log_text):
                fail(f"{rust_test_log}: required M5 Rust test `{fn_name}` did not run and pass")

    sim_raw = (
        REPO_ROOT / "ui-swiftui-ios" / "Tests" / "TotalDropIOSTests" / "MobileBridgeTests.swift"
    ).read_text(encoding="utf-8")
    sim_code = strip_c_style_comments(sim_raw)
    for test_fn in REQUIRED_SWIFT_SIM_TESTS:
        swift_match = re.search(
            rf"(@Test\([^\n]*\)(?:\s*@[A-Za-z0-9_]+)*)\s*func\s+{re.escape(test_fn)}\s*\(",
            sim_code,
            flags=re.S,
        )
        if not swift_match:
            fail(f"MobileBridgeTests.swift missing active `@Test` for `{test_fn}`")
        if ".disabled(" in swift_match.group(1):
            fail(f"MobileBridgeTests.swift must not disable M5 Simulator test `{test_fn}`")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--rust-test-log",
        type=Path,
        default=None,
        help="Optional `cargo test --test e2e_loopback` output log to verify executed tests passed.",
    )
    args = parser.parse_args()

    check_rust_unsafe_boundary()
    check_swift_no_crypto()
    check_no_live_prod_probing()
    check_m5_tests(args.rust_test_log)
    print(
        "iOS M5 hardening audit OK: workspace unsafe_code=forbid + lints.workspace=true intact, "
        "0 Swift crypto imports, 0 live production probes, opaque-box loopback & Simulator E2E verified."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

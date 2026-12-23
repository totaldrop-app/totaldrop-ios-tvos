#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
# SPDX-License-Identifier: GPL-3.0-or-later

"""Deterministic 35-language Apple App Store Connect listing generator & verifier.

Reads the canonical 35-language TotalDrop ARB catalog under `l10n/app/app_*.arb`
plus `l10n/status.json` (`ADR 0008`), maps each locale to App Store Connect metadata
fields, enforces Apple's strict character limits, guards against competitor-name
keyword spam and CSV spreadsheet formula injection, and emits deterministic:
  - packaging/appstore-listings/appstore-listings.json
  - packaging/appstore-listings/appstore-listings.csv

Usage:
  python3 tools/generate-appstore-listings.py --write
  python3 tools/generate-appstore-listings.py --check
"""

from __future__ import annotations

import argparse
import csv
import io
import json
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
L10N_APP_DIR = REPO_ROOT / "l10n" / "app"
L10N_STATUS_PATH = REPO_ROOT / "l10n" / "status.json"
OUT_DIR = REPO_ROOT / "packaging" / "appstore-listings"
JSON_OUT = OUT_DIR / "appstore-listings.json"
CSV_OUT = OUT_DIR / "appstore-listings.csv"

APP_NAME = "TotalDrop"
SUPPORT_URL = "https://totaldrop.app/"
PRIVACY_POLICY_URL = "https://totaldrop.app/privacy/"
MARKETING_URL = "https://totaldrop.app/"

MAX_NAME_LEN = 30
MAX_SUBTITLE_LEN = 30
MAX_PROMO_LEN = 170
MAX_DESCRIPTION_LEN = 4000
MAX_KEYWORDS_LEN = 100

RTL_LOCALES: frozenset[str] = frozenset({"ar", "fa", "he", "ur"})

# Mapping from the 35 canonical TotalDrop locales (ADR 0008) to App Store Connect
# localization codes. Locales mapped to None are full in-app 35-language locales
# that Apple App Store Connect does not yet expose as dedicated storefront listings.
CANONICAL_LOCALE_MAP: list[tuple[str, str | None]] = [
    ("ar", "ar-SA"),
    ("bn", None),
    ("cs", "cs"),
    ("da", "da"),
    ("de", "de-DE"),
    ("el", "el"),
    ("en", "en-US"),
    ("es", "es-ES"),
    ("fa", None),
    ("fi", "fi"),
    ("fr", "fr-FR"),
    ("he", "he"),
    ("hi", "hi"),
    ("hu", "hu"),
    ("id", "id"),
    ("it", "it"),
    ("ja", "ja"),
    ("ko", "ko"),
    ("ms", "ms"),
    ("nb", "no"),
    ("nl", "nl-NL"),
    ("pl", "pl"),
    ("pt-BR", "pt-BR"),
    ("pt-PT", "pt-PT"),
    ("ro", "ro"),
    ("ru", "ru"),
    ("sv", "sv"),
    ("sw", None),
    ("th", "th"),
    ("tr", "tr"),
    ("uk", "uk"),
    ("ur", None),
    ("vi", "vi"),
    ("zh-Hans", "zh-Hans"),
    ("zh-Hant", "zh-Hant"),
]

# Apple App Store Review Guideline 2.3.7 prohibits third-party trademarks / competitor
# names in App Store metadata and keywords.
FORBIDDEN_COMPETITOR_TOKENS: frozenset[str] = frozenset(
    {
        "airdrop",
        "localsend",
        "wormhole",
        "snapdrop",
        "pairdrop",
        "shareit",
        "xender",
        "whatsapp",
        "telegram",
        "dropbox",
        "icloud",
        "wetransfer",
        "google drive",
        "onedrive",
    }
)

CSV_FORMULA_PREFIXES = ("=", "+", "-", "@", "\t", "\r")


def load_arb(locale: str) -> dict[str, str]:
    filename = f"app_{locale.replace('-', '_')}.arb"
    path = L10N_APP_DIR / filename
    if not path.is_file():
        raise FileNotFoundError(f"missing canonical ARB catalog: {path.relative_to(REPO_ROOT)}")
    raw = json.loads(path.read_text(encoding="utf-8"))
    return {k: str(v) for k, v in raw.items() if not k.startswith("@")}


def clean_whitespace(text: str) -> str:
    return re.sub(r"\s+", " ", text).strip()


def trim_to_limit(text: str, limit: int) -> str:
    text = clean_whitespace(text)
    if len(text) <= limit:
        return text
    # Prefer cutting at the last whitespace boundary when it preserves >= 60% of the limit.
    cut = text[:limit].rstrip()
    if " " in cut:
        word_cut = cut.rsplit(" ", 1)[0].rstrip(" ,;:-–—·.")
        if len(word_cut) >= int(limit * 0.6):
            return word_cut
    return cut.rstrip(" ,;:-–—·")


def build_subtitle(catalog: dict[str, str], en_catalog: dict[str, str]) -> str:
    for key in ("metainfoSummary", "desktopGenericName", "appTagline"):
        candidate = clean_whitespace(catalog.get(key, ""))
        if candidate and len(candidate) <= MAX_SUBTITLE_LEN:
            return candidate
    for key in ("desktopGenericName", "metainfoSummary", "appTagline"):
        candidate = clean_whitespace(catalog.get(key, ""))
        if candidate:
            return trim_to_limit(candidate, MAX_SUBTITLE_LEN)
    return trim_to_limit(en_catalog["desktopGenericName"], MAX_SUBTITLE_LEN)


def build_promotional_text(catalog: dict[str, str], en_catalog: dict[str, str]) -> str:
    tagline = clean_whitespace(catalog.get("appTagline") or en_catalog["appTagline"])
    footer = clean_whitespace(catalog.get("homeFooter") or en_catalog["homeFooter"])
    combined = f"{tagline} {footer}" if footer and footer not in tagline else tagline
    return trim_to_limit(combined, MAX_PROMO_LEN)


def build_description(catalog: dict[str, str], en_catalog: dict[str, str]) -> str:
    def pick(key: str) -> str:
        return clean_whitespace(catalog.get(key) or en_catalog.get(key, ""))

    paragraphs = [
        pick("metainfoAbout"),
        f"• {pick('metainfoWords')}\n• {pick('metainfoVerified')}\n• {pick('homeFooter')}",
        pick("settingsPrivacyBody"),
        pick("settingsAboutBody"),
    ]
    joined = "\n\n".join(p for p in paragraphs if p)
    if len(joined) > MAX_DESCRIPTION_LEN:
        joined = joined[:MAX_DESCRIPTION_LEN].rstrip()
    return joined


def build_keywords(catalog: dict[str, str], en_catalog: dict[str, str]) -> str:
    raw = catalog.get("desktopKeywords") or en_catalog.get("desktopKeywords", "")
    # Split on semicolons, commas, Arabic/CJK commas, and remove duplicates preserving order.
    parts = re.split(r"[;,،、]+", raw)
    tokens: list[str] = []
    seen: set[str] = set()
    for part in [*parts, "totaldrop", "p2p", "encrypted", "qr"]:
        tok = clean_whitespace(part)
        if not tok:
            continue
        low = tok.casefold()
        if low in seen:
            continue
        if any(bad in low for bad in FORBIDDEN_COMPETITOR_TOKENS):
            continue
        candidate = ",".join([*tokens, tok])
        if len(candidate.encode("utf-8")) <= MAX_KEYWORDS_LEN:
            tokens.append(tok)
            seen.add(low)
    return ",".join(tokens)


def guard_csv_cell(value: str) -> str:
    if value and value[0] in CSV_FORMULA_PREFIXES:
        return f"'{value}"
    return value


def validate_listing(entry: dict[str, object]) -> None:
    locale = str(entry["locale"])
    name = str(entry["name"])
    subtitle = str(entry["subtitle"])
    promo = str(entry["promotionalText"])
    description = str(entry["description"])
    keywords = str(entry["keywords"])

    if not name or len(name) > MAX_NAME_LEN:
        raise ValueError(f"{locale}: invalid name length ({len(name)})")
    if not subtitle or len(subtitle) > MAX_SUBTITLE_LEN:
        raise ValueError(f"{locale}: subtitle exceeds {MAX_SUBTITLE_LEN} chars ({len(subtitle)}): {subtitle!r}")
    if not promo or len(promo) > MAX_PROMO_LEN:
        raise ValueError(f"{locale}: promotionalText exceeds {MAX_PROMO_LEN} chars ({len(promo)})")
    if not description or len(description) > MAX_DESCRIPTION_LEN:
        raise ValueError(f"{locale}: description exceeds {MAX_DESCRIPTION_LEN} chars ({len(description)})")
    kw_bytes = len(keywords.encode("utf-8"))
    if not keywords or kw_bytes > MAX_KEYWORDS_LEN:
        raise ValueError(f"{locale}: keywords exceed {MAX_KEYWORDS_LEN} UTF-8 bytes ({kw_bytes})")

    for field_name, text in (
        ("name", name),
        ("subtitle", subtitle),
        ("promotionalText", promo),
        ("description", description),
        ("keywords", keywords),
    ):
        low = text.casefold()
        for forbidden in FORBIDDEN_COMPETITOR_TOKENS:
            if forbidden in low:
                raise ValueError(f"{locale}: forbidden competitor term {forbidden!r} in {field_name}")


def generate_listings() -> dict[str, object]:
    status = json.loads(L10N_STATUS_PATH.read_text(encoding="utf-8"))
    languages_meta: dict[str, dict[str, object]] = status.get("languages", {})
    en_catalog = load_arb("en")

    entries: list[dict[str, object]] = []
    for locale, asc_locale in CANONICAL_LOCALE_MAP:
        catalog = en_catalog if locale == "en" else load_arb(locale)
        lang_status = languages_meta.get(locale, {})
        reviewed = True if locale == "en" else bool(lang_status.get("reviewed", False))
        entry: dict[str, object] = {
            "locale": locale,
            "appStoreConnectLocale": asc_locale,
            "appStoreConnectSupported": asc_locale is not None,
            "rtl": locale in RTL_LOCALES,
            "reviewed": reviewed,
            "name": APP_NAME,
            "subtitle": build_subtitle(catalog, en_catalog),
            "promotionalText": build_promotional_text(catalog, en_catalog),
            "description": build_description(catalog, en_catalog),
            "keywords": build_keywords(catalog, en_catalog),
            "supportUrl": SUPPORT_URL,
            "privacyPolicyUrl": PRIVACY_POLICY_URL,
            "marketingUrl": MARKETING_URL,
        }
        validate_listing(entry)
        entries.append(entry)

    if len(entries) != 35:
        raise ValueError(f"expected 35 canonical listings, generated {len(entries)}")

    asc_count = sum(1 for item in entries if item["appStoreConnectSupported"])
    return {
        "schemaVersion": 1,
        "bundleIdentifier": "app.totaldrop.ios",
        "localeCount": len(entries),
        "appStoreConnectLocaleCount": asc_count,
        "limits": {
            "name": MAX_NAME_LEN,
            "subtitle": MAX_SUBTITLE_LEN,
            "promotionalText": MAX_PROMO_LEN,
            "description": MAX_DESCRIPTION_LEN,
            "keywords": MAX_KEYWORDS_LEN,
        },
        "listings": entries,
    }


def render_json(payload: dict[str, object]) -> str:
    return json.dumps(payload, indent=2, ensure_ascii=False) + "\n"


def render_csv(payload: dict[str, object]) -> str:
    fieldnames = [
        "locale",
        "appStoreConnectLocale",
        "appStoreConnectSupported",
        "rtl",
        "reviewed",
        "name",
        "subtitle",
        "promotionalText",
        "keywords",
        "supportUrl",
        "privacyPolicyUrl",
        "marketingUrl",
        "description",
    ]
    buf = io.StringIO()
    writer = csv.DictWriter(buf, fieldnames=fieldnames, lineterminator="\n")
    writer.writeheader()
    listings = payload["listings"]
    assert isinstance(listings, list)
    for item in listings:
        row = {
            key: guard_csv_cell("" if item[key] is None else str(item[key]))
            for key in fieldnames
        }
        writer.writerow(row)
    return buf.getvalue()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--write", action="store_true", help="Regenerate App Store listing artifacts")
    mode.add_argument("--check", action="store_true", help="Verify checked-in App Store listings are fresh and valid")
    args = parser.parse_args()

    payload = generate_listings()
    expected_json = render_json(payload)
    expected_csv = render_csv(payload)

    if args.write:
        OUT_DIR.mkdir(parents=True, exist_ok=True)
        JSON_OUT.write_text(expected_json, encoding="utf-8")
        CSV_OUT.write_text(expected_csv, encoding="utf-8")
        print(
            f"wrote {JSON_OUT.relative_to(REPO_ROOT)} and {CSV_OUT.relative_to(REPO_ROOT)} "
            f"({payload['localeCount']} canonical locales, "
            f"{payload['appStoreConnectLocaleCount']} App Store Connect storefronts)."
        )
        return 0

    for target, expected in ((JSON_OUT, expected_json), (CSV_OUT, expected_csv)):
        if not target.is_file():
            print(
                f"error: missing {target.relative_to(REPO_ROOT)} "
                "(run: python3 tools/generate-appstore-listings.py --write)",
                file=sys.stderr,
            )
            return 1
        actual = target.read_text(encoding="utf-8")
        if actual != expected:
            print(
                f"error: {target.relative_to(REPO_ROOT)} is out of sync with l10n/app/*.arb "
                "(run: python3 tools/generate-appstore-listings.py --write)",
                file=sys.stderr,
            )
            return 1

    print(
        f"appstore-listings OK: {payload['localeCount']} canonical locales "
        f"({payload['appStoreConnectLocaleCount']} App Store Connect storefronts, "
        f"4 RTL locales, zero limit/competitor violations)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

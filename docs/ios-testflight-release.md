# TotalDrop for iOS — TestFlight & App Store Release Runbook

This runbook documents how TotalDrop for iPhone (`app.totaldrop.ios` + embedded
`app.totaldrop.ios.share`) is built, verified, sideloaded locally without a paid
Apple account, and shipped to TestFlight and the App Store in compliance with
**ADR 0009**, **ADR 0019**, and **ADR 0020**.

---

## 1. Versioning Contract (App Store Connect `ITMS-90060`)

Apple App Store Connect rejects pre-release suffixes inside
`CFBundleShortVersionString` (error `ITMS-90060`). TotalDrop splits marketing
and pre-release labels consistently across every manifest:

| Field | Value | Location |
|---|---|---|
| `CFBundleShortVersionString` | `0.3.0` (strictly numeric `^\d+(\.\d+){0,2}$`) | `target-ios-arm64/Info.plist`, `target-ios-arm64/ShareExtension-Info.plist`, `ui-swiftui-ios/project.yml` (`MARKETING_VERSION`) |
| `CFBundleVersion` | `6` (strictly numeric, strictly monotonic per upload) | Same plists + `crates/totaldrop-apple-mobile-ffi/src/lib.rs` (`BUNDLE_VERSION`) |
| `TotalDropDisplayVersion` / Rust `APP_VERSION` | `0.3.0-beta.6` | Same plists + `crates/totaldrop-apple-mobile-ffi/Cargo.toml` |

Both `TotalDropIOS.app` and its embedded `PlugIns/ShareExtension.appex` MUST
carry identical `CFBundleShortVersionString` and `CFBundleVersion` values.
Enforced automatically by `python3 tools/check-versions.py` and
`python3 tools/verify-ipa-artifact.py`.

---

## 2. Account-Free Local & Cloud CI Build (ADR 0009)

Every pull request runs on pinned `macos-15` without requiring an Apple
Developer Program membership or signing certificates:

```bash
# 1. Build iOS device + universal simulator Rust staticlibs & XCFramework
./target-tvos-arm64/build-xcframework.sh --ios-only
python3 tools/verify-xcframework.py \
  --xcframework dist/TotalDropAppleMobileFFI.xcframework \
  --check-native

# 2. Generate TotalDropIOS.xcodeproj from ui-swiftui-ios/project.yml and build unsigned .ipa
./tools/build-ios-app.sh --device-unsigned

# 3. Structurally verify ZIP magic, plists, Mach-O headers, Assets.car, ShareExtension, and PrivacyInfo.xcprivacy
python3 tools/verify-ipa-artifact.py \
  --ipa dist/TotalDrop-iOS-0.3.0-beta.6-arm64-unsigned.ipa \
  --expected-short-version 0.3.0 \
  --expected-build-number 6 \
  --require-compiled-assets
```

You can also trigger the cloud dry-run at any time via **GitHub Actions ->
Release iOS (TestFlight & App Store) -> Run workflow -> `mode: unsigned-dry-run`**.

---

## 3. Free 7-Day Physical iPhone Sideload (Personal Apple ID)

Before enrolling in the Apple Developer Program, either maintainer (`@ozdil` or
`@sadikkuzu`) can test on a physical iPhone with a free Apple ID:

1. Run `./target-tvos-arm64/build-xcframework.sh --ios-only` on macOS 15 + Xcode 16.
2. Run `cd ui-swiftui-ios && xcodegen generate --spec project.yml --project .`.
3. Open `ui-swiftui-ios/TotalDropIOS.xcodeproj` in Xcode.
4. Select **Signing & Capabilities** on both `TotalDropIOS` and `ShareExtension`:
   - Enable **Automatically manage signing** and select your Personal Team.
   - Temporarily replace the Bundle Identifier prefix if `app.totaldrop.ios` is
     already reserved on another team, and remove `Associated Domains` if your
     free personal team does not support that capability.
5. Select your connected iPhone and press **Run (`Cmd+R`)**.
6. On iPhone: **Settings -> General -> VPN & Device Management -> Trust** your
   Apple ID certificate. (Free personal profiles expire after 7 days.)

Never commit local Xcode signing changes to Git (`ui-swiftui-ios/TotalDropIOS.xcodeproj/` is gitignored).

---

## 4. Apple Developer Program & GitHub Environment Setup

When ready to publish internal TestFlight builds for `@ozdil` and `@sadikkuzu`:

### 4.1 Apple Developer Portal Identifiers & Profiles
1. Register App Group: `group.app.totaldrop.ios`
2. Register App ID `app.totaldrop.ios` with capabilities:
   - App Groups (`group.app.totaldrop.ios`)
   - Associated Domains (`applinks:totaldrop.app`)
   - Push / User Notifications (local notifications only — no APNs server needed)
3. Register App ID `app.totaldrop.ios.share` with capability:
   - App Groups (`group.app.totaldrop.ios`)
4. Create an **Apple Distribution** certificate and export it as `.p12` with a
   strong passphrase.
5. Create two **App Store Connect** provisioning profiles:
   - Host app (`app.totaldrop.ios`) -> e.g. `TotalDrop iOS AppStore`
   - Share Extension (`app.totaldrop.ios.share`) -> e.g. `TotalDrop iOS Share AppStore`
6. In **App Store Connect -> Users and Access -> Integrations -> App Store Connect API**,
   create an **App Manager** API key and download `AuthKey_<KEY_ID>.p8`.

### 4.2 GitHub Environment Secrets (`apple-ios-release`)
Create a protected GitHub Environment named `apple-ios-release` requiring review
by the co-maintainer (`@ozdil` / `@sadikkuzu`), and configure these secrets:

| Secret | Description |
|---|---|
| `APPLE_TEAM_ID` | 10-character Apple Developer Team ID |
| `APPLE_SIGNING_IDENTITY` | Exact certificate Common Name (e.g. `Apple Distribution: ...`) |
| `APPLE_DIST_CERT_P12_B64` | Base64-encoded `.p12` distribution certificate |
| `APPLE_DIST_CERT_PASSWORD` | Passphrase protecting the `.p12` archive |
| `APPLE_APP_PROFILE_B64` | Base64-encoded `.mobileprovision` for `app.totaldrop.ios` |
| `APPLE_APP_PROFILE_NAME` | Profile name for `app.totaldrop.ios` |
| `APPLE_EXT_PROFILE_B64` | Base64-encoded `.mobileprovision` for `app.totaldrop.ios.share` |
| `APPLE_EXT_PROFILE_NAME` | Profile name for `app.totaldrop.ios.share` |
| `ASC_API_KEY_ID` | App Store Connect API Key ID |
| `ASC_API_ISSUER_ID` | App Store Connect API Issuer UUID |
| `ASC_API_KEY_P8_B64` | Base64-encoded `AuthKey_<KEY_ID>.p8` private key |

Signing keys, certificates, and provisioning profiles MUST NEVER be committed to
any repository (blocked by CI `Secrets` / `gitleaks`).

---

## 5. Export Compliance (US EAR §742.15(b) Open-Source Encryption)

TotalDrop uses custom end-to-end cryptography implemented in Rust
(`CPace`, `Noise XXpsk3`, `ML-KEM-768`, `ChaCha20-Poly1305`, `BLAKE3`,
`Ed25519`). Because it implements encryption outside Apple OS
frameworks, **do not falsely set `ITSAppUsesNonExemptEncryption = false`**.

Instead, before the first TestFlight / App Store release:
1. **Completed (`2026-12-29`):** One-time **EAR `15 CFR §742.15(b)(2)`
   publicly available encryption source-code notification** email sent to BIS
   (`crypt@bis.doc.gov`) and NSA (`enc@nsa.gov`) pointing to
   `https://github.com/totaldrop-app/totaldrop-ios-tvos`,
   `https://github.com/totaldrop-app/totaldrop-core`,
   `https://github.com/totaldrop-app/totaldrop`, and the `totaldrop-app` org
   URL (`https://github.com/totaldrop-app`; receipt archived outside git). Since
   the 2021 rule (`86 FR 16488`), notification applies only to non-standard
   cryptography; sending this courtesy notice eliminates ambiguity for `CPace`,
   `Noise`, and `BLAKE3`. Re-notify only if the source-code URL changes.
2. In App Store Connect -> **App Encryption Documentation**, select that the app
   uses publicly available open-source encryption software notified under EAR
   `§742.15(b)(2)` and retain the archived notification receipt for at least
   **10 years** (EAR requires 5 years under `15 CFR §762.6`; 10 years aligns
   with OFAC's updated recordkeeping rule under `31 CFR §501.601`,
   `89 FR 74832`).
3. **France** is excluded from initial App Store storefront availability until
   a French ANSSI `LCEN Art. 30` declaration is filed.

---

## 6. Releasing to TestFlight

1. Ensure all milestone PRs are reviewed and rebase-merged into `main` with 100%
   green CI.
2. Verify `packaging/appstore-listings/appstore-listings.{json,csv}` are fresh
   (`python3 tools/generate-appstore-listings.py --check`).
3. Create and push the annotated release tag on `main`:
   ```bash
   git tag -a ios-v0.3.0-beta.6 -m "TotalDrop for iOS 0.3.0-beta.6"
   git push origin ios-v0.3.0-beta.6
   ```
4. Approve the `apple-ios-release` deployment gate in GitHub Actions.
5. The workflow builds the XCFramework, archives + exports the signed `.ipa`,
   verifies the `.ipa` with `tools/verify-ipa-artifact.py`, attests Sigstore OIDC
   build provenance, and uploads the build to TestFlight via `xcrun altool`.
6. In App Store Connect -> **TestFlight -> Internal Testing**, verify the build
   with `@ozdil` and `@sadikkuzu` on physical iPhones before promoting to
   external testers or App Store Review.

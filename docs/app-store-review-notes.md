# App Store Review Notes — TotalDrop for iOS (`app.totaldrop.ios`)

Use the reviewer sections below in the **App Review Information -> Notes** field
when submitting TotalDrop for iOS to Apple App Store Review (or External
TestFlight Beta App Review). Do **not** paste the submitter-only checklist at
the end.

---

## Reviewer Overview

TotalDrop is a free, open-source, end-to-end encrypted peer-to-peer file and
text transfer app (source code: https://github.com/totaldrop-app/totaldrop-ios-tvos
and https://github.com/totaldrop-app/totaldrop-core).

- **No account or sign-in required:** TotalDrop never asks for an email address,
  phone number, or account. Leave the Demo Account fields unchecked.
- **Zero tracking / zero in-app data collection:** The app itself contains no
  analytics, crash telemetry, advertising IDs, or third-party tracking SDKs
  (`PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false` and
  `NSPrivacyCollectedDataTypes = []`). Standard edge-infrastructure request
  sampling retained by Cloudflare is described below under **Infrastructure
  Note**.

---

## How to Test End-to-End Transfers

You can test TotalDrop between two iOS devices, or between an iPhone and any
desktop, mobile, or CLI device running TotalDrop (`https://totaldrop.app/download/`):

1. **Device A (Sender):**
   - Open TotalDrop on the **Send** tab.
   - Choose **Files** or **Photos** (or switch to **Text** and type a short note).
   - Tap **Send**. TotalDrop generates a one-time short code (for example
     `7-maple-river`) and a scannable QR code.
2. **Device B (Receiver):**
   - Open TotalDrop on the **Receive** tab.
   - Either tap the **QR Scan** button (Camera permission) to scan Device A's QR
     code, or type the short code manually.
   - Tap **Connect** to start the encrypted handshake.
   - Both devices display the same **4 verification words** derived from the
     cryptographic handshake transcript so users can confirm there is no
     person-in-the-middle.
   - Tap **Accept** on Device B. Files are verified by BLAKE3 hash on arrival and
     saved to the Files app (`On My iPhone -> TotalDrop`), or copied/displayed
     for text transfers.
3. **Share Extension (`ShareExtension.appex`):**
   - Open **Photos** or **Files**, select an item, tap the iOS **Share** sheet,
     and pick **TotalDrop**.
   - The extension stages the shared payload into the shared App Group container
     (`group.app.totaldrop.ios`) and attempts to open the host app (falling back
     to a manual-open prompt when iOS restricts extension launches).

---

## Export Compliance

**`ITSAppUsesNonExemptEncryption = true`:** TotalDrop implements end-to-end
encryption in Rust (`CPace`, `Noise XXpsk3`, `ML-KEM-768`, `ChaCha20-Poly1305`,
`BLAKE3`, `Ed25519`). Publicly available source-code courtesy notification under
U.S. EAR `15 CFR §742.15(b)(2)` (covering `CPace`/`Noise`/`BLAKE3` ambiguity)
was sent on `2026-12-29` (receipt archived outside git). **France** is
excluded from initial App Store availability until an ANSSI `LCEN Art. 30`
declaration is filed.

---

## Explanation of Requested Permissions & Capabilities

| Permission / Capability | Purpose |
|---|---|
| **Camera (`NSCameraUsageDescription`)** | Used exclusively on demand when the user taps the QR scanner button on the Receive tab to read another device's transfer QR code. Never accessed at launch or in the background. |
| **Local Network (`NSLocalNetworkUsageDescription`)** | Used to establish fast direct encrypted transfers when both devices are on the same Wi-Fi/LAN before falling back to the encrypted relay. |
| **Background Processing (`UIBackgroundModes: processing`, `app.totaldrop.ios.transfer`)** | Used solely to allow a short grace window for an active user-initiated transfer when the user switches apps or locks the screen, and to record an interrupted-transfer notice if iOS terminates the task (interrupted transfers are not auto-resumed; `BGProcessingTaskRequest` runs only when scheduled later by iOS). |
| **Local Notifications (`UNUserNotificationCenter`)** | Optional local completion/failure notification posted only when a transfer finishes while the app is backgrounded. Notification text is intended to omit filenames and transfer codes. |
| **Required Reason APIs (`PrivacyInfo.xcprivacy`)** | `UserDefaults` (`CA92.1` — user settings), `FileTimestamp` (`C617.1` — staged file metadata inside the app/App Group container; `3B52.1` — metadata on user-selected files), `DiskSpace` (`E174.1` — Share Extension pre-copy free-space check), `SystemBootTime` (`35F9.1` — monotonic elapsed-time and transfer timeout measurement). |

---

## Infrastructure Note (For Reviewers)

TotalDrop's rendezvous and relay Workers disable application logs
(`observability.enabled = false` / API `null`) and never see transfer words,
file names, file contents, or encryption keys. Because Cloudflare (our edge
infrastructure operator) retains mandatory sampled HTTP/security request logs
carrying IP-derived country/ASN, requested URL, timestamp, response size, and
client name (`User-Agent`) for **at least 31 days** on the Free plan, our
App Store Connect App Privacy label conservatively declares
`Location -> Coarse Location` (not linked to you, no tracking).

---

## App Store Privacy Nutrition Label Checklist (Submitter-Only — Do Not Paste Verbatim)

Select the following conservative declaration in App Store Connect **App
Privacy**. Note that `PrivacyInfo.xcprivacy` (`NSPrivacyCollectedDataTypes = []`)
covers on-device app/SDK collection only, while App Store Connect
`Location -> Coarse Location` conservatively covers Cloudflare's mandatory
adaptive edge request sampling:

- **Tracking:** `No`
- **Data Linked to You:** None
- **Data Not Linked to You:** `Location -> Coarse Location` (IP-derived
  country/ASN from Cloudflare's edge request samples retained for at least 31
  days; purpose: *App Functionality* / edge security & fault handling only).
- **Pending Counsel Check (`totaldrop-app/totaldrop#1011`):** Confirm whether
  Cloudflare's sampled requested URL, timestamp, response size, and
  `User-Agent` metadata warrant any additional App Privacy diagnostics or usage
  categories before public App Store submission.

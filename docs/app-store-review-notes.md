# App Store Review Notes — TotalDrop for iOS (`app.totaldrop.ios`)

Use these notes verbatim in the **App Review Information -> Notes** field when
submitting TotalDrop for iOS to Apple App Store Review (or External TestFlight
Beta App Review).

---

## Reviewer Overview

TotalDrop is a free, open-source, end-to-end encrypted peer-to-peer file and
text transfer app (source code: https://github.com/totaldrop-app/totaldrop-ios-tvos
and https://github.com/totaldrop-app/totaldrop-core).

- **No account or sign-in required:** TotalDrop never asks for an email address,
  phone number, or account. Leave the Demo Account fields unchecked.
- **Zero tracking / zero data collection:** TotalDrop collects no analytics,
  crash telemetry, advertising IDs, or user data (`PrivacyInfo.xcprivacy` declares
  `NSPrivacyTracking = false` and `NSPrivacyCollectedDataTypes = []`).

---

## How to Test End-to-End Transfers

You can test TotalDrop between two iOS devices, or between an iPhone and any
desktop/web browser running TotalDrop (`https://totaldrop.app`):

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
     (`group.app.totaldrop.ios`) and opens the host app ready to send.

---

## Explanation of Requested Permissions & Capabilities

| Permission / Capability | Purpose |
|---|---|
| **Camera (`NSCameraUsageDescription`)** | Used exclusively on demand when the user taps the QR scanner button on the Receive tab to read another device's transfer QR code. Never accessed at launch or in the background. |
| **Local Network (`NSLocalNetworkUsageDescription`)** | Used to establish fast direct encrypted transfers when both devices are on the same Wi-Fi/LAN before falling back to the encrypted relay. |
| **Background Processing (`UIBackgroundModes: processing`, `app.totaldrop.ios.transfer`)** | Used solely to let an active user-initiated file transfer finish cleanly or save a resumable checkpoint when the user briefly switches apps or locks the screen. |
| **Local Notifications (`UNUserNotificationCenter`)** | Optional local completion/failure notification posted only when a transfer finishes while the app is backgrounded. Notification text never includes filenames or transfer codes. |
| **Required Reason APIs (`PrivacyInfo.xcprivacy`)** | `UserDefaults` (`CA92.1` — user settings), `FileTimestamp` (`C617.1` — staged file metadata inside the app container), `DiskSpace` (`E174.1` — pre-receive free-space check), `SystemBootTime` (`35F9.1` — monotonic elapsed-time and transfer timeout measurement). |

---

## App Store Privacy Nutrition Label Checklist

Select **"No, we do not collect data from this app"** in App Store Connect App
Privacy. TotalDrop's stateless rendezvous and relay servers see only transient
network IP addresses required to route encrypted packets and retain zero logs,
zero file names, zero file contents, and zero encryption keys.

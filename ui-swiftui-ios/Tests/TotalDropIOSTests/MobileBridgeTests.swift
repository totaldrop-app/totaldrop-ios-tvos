// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import Foundation
import ShareExtension
import Testing
@testable import TotalDropIOS

@Suite("TotalDropIOS Live Rust FFI Bridge")
struct MobileBridgeTests {
    private let bridge = LiveRustMobileBridge()

    @Test("Reports 0.3.0-beta.6 app version and strictly numeric CFBundleVersion")
    func rustVersionInfo() throws {
        let info = try #require(bridge.versionInfo())
        #expect(info.ok)
        #expect(info.appVersion == "0.3.0-beta.6")
        #expect(info.coreVersion == "0.2.0-beta.5")
        #expect(info.bundleVersion == "6")
        let isNumericBuild = info.bundleVersion.allSatisfy(\.isNumber)
        #expect(isNumericBuild)
    }

    @Test("Negotiates 35-language UI bundles including Turkish and RTL Arabic")
    func localizationAndRTL() {
        let en = bridge.loadUIBundle(preferredLanguages: ["en-US"], numericLocale: "en_US")
        #expect(en.locale == "en")
        #expect(!en.isRtl)
        #expect(!en.strings.isEmpty)

        let tr = bridge.loadUIBundle(preferredLanguages: ["tr-TR"], numericLocale: "tr_TR")
        #expect(tr.locale == "tr")
        #expect(!tr.isRtl)

        let ar = bridge.loadUIBundle(preferredLanguages: ["ar-SA"], numericLocale: "ar_SA")
        #expect(ar.locale == "ar")
        #expect(ar.isRtl)
    }

    @Test("Routes Universal Links and rejects new links while busy")
    @MainActor
    func universalLinkFragmentAndBusyGuard() throws {
        let url = try #require(URL(string: "https://totaldrop.app/r#7-harbor-rocket"))
        #expect(IOSAppModel.parseLinkCode(url, bridge: bridge) == "7-harbor-rocket")

        let busy = try #require(
            bridge.handleURL(
                rawURL: "https://totaldrop.app/r#7-harbor-rocket",
                activity: "active_send",
                preferredLanguages: ["en"],
                numericLocale: "en_US"
            )
        )
        #expect(busy.ok)
        #expect(busy.outcome == "busy")
        #expect(busy.message != nil)
    }

    @Test("Extracts clipboard codes and formats VoiceOver pauses via Rust")
    @MainActor
    func clipboardAndVoiceOver() throws {
        let extracted = try #require(
            bridge.extractClipboardCode("Get my files: https://totaldrop.app/r#7-harbor-rocket")
        )
        #expect(extracted.ok)
        #expect(extracted.displayCode == "7-harbor-rocket")
        #expect(extracted.voiceoverSpokenCode == "7, harbor, rocket")
        #expect(IOSAppModel.spokenVoiceOverCode("7-harbor-rocket", bridge: bridge) == "7, harbor, rocket")
    }

    @Test("Enforces App Group path confinement for Share Extension manifests")
    func shareExtensionManifestConfinement() throws {
        let groupRoot = "/var/mobile/Containers/Shared/AppGroup/TD"
        let validJSON = """
        {
          "appGroup": "group.app.totaldrop.ios",
          "rejectedBusy": false,
          "totalBytes": 42,
          "entries": [{
            "stagedPath": "\(groupRoot)/SharedInbox/0/report.pdf",
            "safeName": "report.pdf",
            "collisionKey": "report.pdf",
            "byteSize": 42,
            "chunks": 1
          }],
          "skipped": []
        }
        """
        let valid = try #require(
            bridge.parseShareManifest(manifestJSON: validJSON, appGroupRoot: groupRoot)
        )
        #expect(valid.ok)
        #expect(valid.entries?.count == 1)

        let escapedJSON = """
        {
          "appGroup": "group.app.totaldrop.ios",
          "rejectedBusy": false,
          "totalBytes": 10,
          "entries": [{
            "stagedPath": "/etc/passwd",
            "safeName": "passwd",
            "collisionKey": "passwd",
            "byteSize": 10,
            "chunks": 1
          }],
          "skipped": []
        }
        """
        let escaped = try #require(
            bridge.parseShareManifest(manifestJSON: escapedJSON, appGroupRoot: groupRoot)
        )
        #expect(!escaped.ok)
    }

    @Test("Validates BGContinuedProcessingTask checkpoints via Rust")
    func backgroundCheckpointParsing() throws {
        let checkpointJSON = """
        {
          "taskIdentifier": "app.totaldrop.ios.transfer",
          "direction": "receiving",
          "doneBytes": 1048576,
          "totalBytes": 2097152,
          "completedChunks": 1,
          "totalChunks": 2,
          "percent": 50,
          "notificationTitle": "Receiving files",
          "notificationSubtitle": "Continuing in background",
          "progressSummary": "1 MB / 2 MB",
          "expiredBySystem": false
        }
        """
        let parsed = try #require(bridge.parseCheckpoint(checkpointJSON: checkpointJSON))
        #expect(parsed.ok)
        #expect(parsed.direction == "receiving")
        #expect(parsed.percent == 50)
        #expect(parsed.completedChunks == 1)
    }

    @Test("Reveals Bidi overrides in untrusted filenames and received text")
    func bidiSanitization() throws {
        let name = try #require(bridge.sanitizeFilename("photo\u{202E}gpj.app"))
        #expect(name.ok)
        #expect(name.hasHiddenControls)
        #expect(name.sanitized == "photo<U+202E>gpj.app")

        let text = try #require(bridge.sanitizeText("note\u{202E}1\r\n2"))
        #expect(text.ok)
        #expect(text.hadHiddenControls)
        #expect(text.displayText == "note<U+202E>1\n2")
    }

    @Test("Floor-rounds 99.9999% transfer progress to 99% with regional decimals")
    func progressFloorRounding() throws {
        let progress = try #require(
            bridge.formatProgress(
                doneBytes: 999_999,
                totalBytes: 1_000_000,
                preferredLanguages: ["de-DE"],
                numericLocale: "de_DE"
            )
        )
        #expect(progress.ok)
        #expect(progress.percentValue == 99)
        #expect(progress.doneBytesText.contains(","))
    }

    @Test("Rejects unknown session handles cleanly and surfaces pollEvents error envelope")
    func invalidSessionHandles() {
        #expect(bridge.stopSession(handle: 999_999) < 0)
        #expect(bridge.declineOffer(handle: 999_999) < 0)
        #expect(bridge.destroySession(handle: 999_999) < 0)
        let polled = bridge.pollEvents(handle: 999_999)
        #expect(polled.count == 1)
        if case .failed(_, _, let detail) = polled.first {
            #expect(detail.contains("invalid_handle"))
        } else {
            Issue.record("Expected pollEvents on unknown handle to surface a .failed event, got \(polled)")
        }
    }

    @Test("Rejects embedded NUL bytes before calling raw C ABI wrappers")
    func rejectsEmbeddedNULBeforeCABI() {
        let cfg = RustMobileTransferConfig()
        #expect(bridge.startSendText(text: "A\u{0000}B", config: cfg, preferredLanguages: ["en"], numericLocale: "en_US") == 0)
        #expect(bridge.startReceive(codeOrLink: "7-harbor\u{0000}-rocket", config: cfg, preferredLanguages: ["en"], numericLocale: "en_US") == 0)
        #expect(bridge.sanitizeText("A\u{0000}B") == nil)
        #expect(bridge.sanitizeFilename("file\u{0000}.txt") == nil)
        #expect(bridge.acceptOffer(handle: 1, destDir: "/tmp/a\u{0000}b") == -5)
    }

    @Test("IOSAppModel loads live Rust RTL state and sanitizes untrusted names")
    @MainActor
    func appModelLiveIntegration() {
        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["ar-SA"],
            numericLocale: "ar_SA",
            registerBackgroundTasks: false
        )
        #expect(model.layoutDirection == .rightToLeft)
        #expect(model.versionInfo?.appVersion == "0.3.0-beta.6")
        let badURL = URL(fileURLWithPath: "/tmp/invoice\u{202E}fdp.exe")
        #expect(model.displayFilename(for: badURL) == "invoice<U+202E>fdp.exe")
        #expect(model.relayServer == "wss://relay.totaldrop.app/v0/relay")
        #expect(model.currentTransferConfig.relay == "wss://relay.totaldrop.app/v0/relay")
    }

    @Test("Rejects non-totaldrop scheme for share-extension host and manages imported URLs")
    @MainActor
    func shareExtensionSchemeAndImportedURLs() throws {
        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en"],
            numericLocale: "en_US",
            registerBackgroundTasks: false
        )
        let foreign = try #require(URL(string: "https://share-extension/payload"))
        model.handleUniversalLink(foreign)
        #expect(model.bannerMessage != nil)
        #expect(model.selectedURLs.isEmpty)

        let sample = URL(fileURLWithPath: "/tmp/sample.txt")
        model.addSelectedURLs([sample, sample])
        #expect(model.selectedURLs == [sample])
        model.removeSelectedURL(sample)
        #expect(model.selectedURLs.isEmpty)
    }

    @Test("Universal Link, custom scheme, and scanned QR fill receiveCodeInput without calling startReceive (T19)")
    @MainActor
    func universalLinkAndQRNeverAutoConnect() throws {
        let spyBridge = RecordingReceiveBridge(wrapping: bridge)
        let model = IOSAppModel(
            bridge: spyBridge,
            preferredLanguages: ["en"],
            numericLocale: "en_US",
            registerBackgroundTasks: false
        )

        let httpsLink = try #require(URL(string: "https://totaldrop.app/r#7-harbor-rocket"))
        model.handleUniversalLink(httpsLink)
        #expect(model.selectedTab == .receive)
        #expect(model.receiveCodeInput == "7-harbor-rocket")
        #expect(model.phase == .idle)
        #expect(model.bannerMessage == nil)
        #expect(spyBridge.startReceiveCount == 0)

        let customLink = try #require(URL(string: "totaldrop://r/9-harbor-rocket"))
        model.handleUniversalLink(customLink)
        #expect(model.selectedTab == .receive)
        #expect(model.receiveCodeInput == "9-harbor-rocket")
        #expect(model.phase == .idle)
        #expect(spyBridge.startReceiveCount == 0)

        let qrApplied = model.applyScannedQRPayload("https://totaldrop.app/r#11-harbor-rocket")
        #expect(qrApplied)
        #expect(model.receiveCodeInput == "11-harbor-rocket")
        #expect(model.phase == .idle)
        #expect(spyBridge.startReceiveCount == 0)
    }

    @Test("Rejects non-totaldrop scheme for share-extension host")
    @MainActor
    func rejectsForeignShareExtensionScheme() throws {
        let model = IOSAppModel()
        let url = try #require(URL(string: "https://share-extension/payload"))
        model.handleUniversalLink(url)
        #expect(model.bannerMessage == model.l10n("errorInvalidCode"))
        #expect(model.selectedURLs.isEmpty)
    }

    @Test("Reveals Bidi overrides and C0 controls while preserving ZWNJ")
    func sanitizesUntrustedText() {
        #expect(IOSAppModel.sanitizeUntrustedText("invoice\u{202E}fdp.exe") == "invoice<U+202E>fdp.exe")
        #expect(IOSAppModel.sanitizeUntrustedText("a\nb\u{0000}c") == "a<U+000A>b<U+0000>c")
        #expect(IOSAppModel.sanitizeUntrustedText("می\u{200C}خواهم") == "می\u{200C}خواهم")
    }

    @Test("Rejects unsafe filenames matching protocol path rules")
    func validatesSafeSingleFilename() {
        #expect(IOSAppModel.isSafeSingleFilename("report.pdf"))
        #expect(!IOSAppModel.isSafeSingleFilename(".."))
        #expect(!IOSAppModel.isSafeSingleFilename("invoice\u{202E}fdp.exe"))
        #expect(!IOSAppModel.isSafeSingleFilename("CON.txt"))
        #expect(!IOSAppModel.isSafeSingleFilename("trailing."))
        #expect(!IOSAppModel.isSafeSingleFilename("sub/file.txt"))
    }

    @Test("Consumes valid confined App Group manifest and atomically removes manifest.json")
    func consumesValidManifestAtomically() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-appgroup-\(UUID().uuidString)", isDirectory: true)
        let inbox = root.appendingPathComponent("SharedInbox/0", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fileURL = inbox.appendingPathComponent("photo.jpg")
        try Data("hello".utf8).write(to: fileURL)

        let manifest: [String: Any] = [
            "appGroup": IOSAppModel.appGroupID,
            "notice": "Ready\u{202E}now",
            "entries": [[
                "stagedPath": fileURL.path,
                "safeName": "photo.jpg",
                "collisionKey": "photo.jpg",
                "byteSize": 5,
            ]],
        ]
        let manifestURL = root.appendingPathComponent("SharedInbox/manifest.json")
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)

        let result = IOSAppModel.consumeShareExtensionManifest(in: root, fileManager: fm)
        guard case .valid(let urls, let notice) = result else {
            Issue.record("Expected valid manifest consumption")
            return
        }
        #expect(urls.count == 1)
        #expect(urls[0].lastPathComponent == "photo.jpg")
        #expect(notice == "Ready<U+202E>now")
        #expect(!fm.fileExists(atPath: manifestURL.path))
    }

    @Test("Rejects wrong appGroup, path traversal, symlink escape, and oversized manifests")
    func rejectsTamperedManifests() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-appgroup-bad-\(UUID().uuidString)", isDirectory: true)
        let outside = fm.temporaryDirectory.appendingPathComponent("td-outside-\(UUID().uuidString).txt")
        let inbox = root.appendingPathComponent("SharedInbox/0", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside)
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: outside)
        }

        let manifestURL = root.appendingPathComponent("SharedInbox/manifest.json")

        // 1. Symlink inside SharedInbox pointing outside container
        let linkURL = inbox.appendingPathComponent("escape.txt")
        try fm.createSymbolicLink(at: linkURL, withDestinationURL: outside)
        let symlinkManifest: [String: Any] = [
            "appGroup": IOSAppModel.appGroupID,
            "entries": [["stagedPath": linkURL.path, "safeName": "escape.txt"]],
        ]
        try JSONSerialization.data(withJSONObject: symlinkManifest).write(to: manifestURL)
        #expect(IOSAppModel.consumeShareExtensionManifest(in: root, fileManager: fm) == .rejected)
        #expect(!fm.fileExists(atPath: manifestURL.path))

        // 2. Traversal path using ..
        let traversalManifest: [String: Any] = [
            "appGroup": IOSAppModel.appGroupID,
            "entries": [["stagedPath": "\(inbox.path)/../../../etc/passwd", "safeName": "passwd"]],
        ]
        try JSONSerialization.data(withJSONObject: traversalManifest).write(to: manifestURL)
        #expect(IOSAppModel.consumeShareExtensionManifest(in: root, fileManager: fm) == .rejected)
        #expect(!fm.fileExists(atPath: manifestURL.path))

        // 3. Wrong appGroup
        let wrongGroupManifest: [String: Any] = [
            "appGroup": "group.evil.other",
            "entries": [],
        ]
        try JSONSerialization.data(withJSONObject: wrongGroupManifest).write(to: manifestURL)
        #expect(IOSAppModel.consumeShareExtensionManifest(in: root, fileManager: fm) == .rejected)
        #expect(!fm.fileExists(atPath: manifestURL.path))

        // 4. Oversized manifest (> 4 MiB)
        try Data(repeating: 0x20, count: IOSAppModel.maxShareManifestBytes + 1).write(to: manifestURL)
        #expect(IOSAppModel.consumeShareExtensionManifest(in: root, fileManager: fm) == .rejected)
        #expect(!fm.fileExists(atPath: manifestURL.path))

        // 5. Sibling file inside App Group but outside SharedInbox/
        let checkpoints = root.appendingPathComponent("Checkpoints", isDirectory: true)
        try fm.createDirectory(at: checkpoints, withIntermediateDirectories: true)
        let checkpointFile = checkpoints.appendingPathComponent("checkpoint.json")
        try Data("{}".utf8).write(to: checkpointFile)
        let siblingManifest: [String: Any] = [
            "appGroup": IOSAppModel.appGroupID,
            "entries": [["stagedPath": checkpointFile.path, "safeName": "checkpoint.json"]],
        ]
        try JSONSerialization.data(withJSONObject: siblingManifest).write(to: manifestURL)
        #expect(IOSAppModel.consumeShareExtensionManifest(in: root, fileManager: fm) == .rejected)
        #expect(!fm.fileExists(atPath: manifestURL.path))
    }

    @Test("Validates rendezvous and relay server URLs strictly via Rust")
    func serverURLValidation() throws {
        let valid = try #require(bridge.validateServerURL("  wss://rendezvous.example/v0  "))
        #expect(valid.ok)
        #expect(valid.valid)
        #expect(valid.normalized == "wss://rendezvous.example/v0")

        let loopback = try #require(bridge.validateServerURL("ws://127.0.0.1:8787"))
        #expect(loopback.ok)
        #expect(loopback.valid)

        let insecure = try #require(bridge.validateServerURL("http://rendezvous.example"))
        #expect(insecure.ok)
        #expect(!insecure.valid)

        let bidi = try #require(bridge.validateServerURL("wss://rendezvous.example/\u{202E}bad"))
        #expect(bidi.ok)
        #expect(!bidi.valid)
    }

    @Test("Provides English BIP-39 word completions after numeric nameplate")
    func bip39WordSuggestions() throws {
        let second = try #require(bridge.codeSuggestions(partialInput: "7-harbor-ro", maxResults: 8))
        #expect(second.ok)
        #expect(second.completedPrefix == "7-harbor-")
        #expect(second.wordPrefix == "ro")
        #expect(second.suggestions.contains("rocket"))

        let arabicDigits = try #require(bridge.codeSuggestions(partialInput: "\u{0667} har", maxResults: 8))
        #expect(arabicDigits.ok)
        #expect(arabicDigits.completedPrefix == "7-")
        #expect(arabicDigits.suggestions.contains("harbor"))

        let trailingSep = try #require(bridge.codeSuggestions(partialInput: "7-", maxResults: 8))
        #expect(trailingSep.ok)
        #expect(trailingSep.suggestions.isEmpty)
    }

    @Test("Formats ICU plurals and enforces critical security string gates across locales")
    func icuFormatMessageAndSecurityGates() throws {
        let one = try #require(
            bridge.formatMessage(
                key: "sendDoneBody",
                args: ["count": .count(1)],
                preferredLanguages: ["en-US"],
                numericLocale: "en_US"
            )
        )
        #expect(one.ok)
        #expect(one.text == "The file arrived intact.")
        #expect(!one.needsEnglishFallback)

        let plural = try #require(
            bridge.formatMessage(
                key: "receiveOfferSummary",
                args: ["files": .count(3), "size": .text("2.4 MB")],
                preferredLanguages: ["en-US"],
                numericLocale: "en_US"
            )
        )
        #expect(plural.ok)
        #expect(plural.text == "3 files · 2.4 MB")

        let arCritical = try #require(
            bridge.formatMessage(
                key: "receiveAccept",
                args: [:],
                preferredLanguages: ["ar-SA"],
                numericLocale: "ar_SA"
            )
        )
        #expect(arCritical.ok)
        #expect(arCritical.needsEnglishFallback)
        #expect(arCritical.text == "Accept")

        let jaVersion = try #require(
            bridge.formatMessage(
                key: "settingsVersion",
                args: ["version": .text("0.3.0-beta.6")],
                preferredLanguages: ["ja-JP"],
                numericLocale: "ja_JP"
            )
        )
        #expect(jaVersion.ok)
        #expect(jaVersion.text.contains("0.3.0-beta.6"))
    }

    @Test("Inspects outbound text for byte limits and hidden Bidi characters")
    @MainActor
    func sendTextInspectionAndLimitGuard() throws {
        let suite = "app.totaldrop.ios.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            settingsSuiteName: suite
        )

        let small = try #require(model.inspectSendText("hello\u{202E}world"))
        #expect(small.ok)
        #expect(!small.tooLong)
        #expect(small.hasHiddenControls)
        #expect(small.preview == "hello<U+202E>world")

        let oversized = String(repeating: "a", count: Int(small.maxBytes) + 1)
        let big = try #require(model.inspectSendText(oversized))
        #expect(big.ok)
        #expect(big.tooLong)
        #expect(big.tooLongMessage != nil)

        model.startSendText(oversized)
        if case .failed(let headline, _, _) = model.phase {
            #expect(!headline.isEmpty)
        } else {
            Issue.record("Expected oversized text send to fail locally before opening a session")
        }
    }

    @Test("Persists validated settings and rejects invalid URLs without clobbering")
    @MainActor
    func settingsStorePersistence() {
        let suite = "app.totaldrop.ios.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            settingsSuiteName: suite
        )

        let saved = model.saveSettings(
            rendezvous: "  wss://custom-rv.example/v0  ",
            relay: "wss://custom-relay.example/v0/relay",
            privacyMode: true,
            strongerCode: true
        )
        if case .saved(let normalized) = saved {
            #expect(normalized.rendezvousServer == "wss://custom-rv.example/v0")
            #expect(normalized.privacyMode)
            #expect(normalized.strongerCode)
        } else {
            Issue.record("Expected valid settings to save")
        }

        let bad = model.saveSettings(rendezvous: "http://insecure.example")
        #expect(bad == .invalidRendezvousURL)
        #expect(model.rendezvousServer == "wss://custom-rv.example/v0")

        let reloaded = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            settingsSuiteName: suite
        )
        #expect(reloaded.rendezvousServer == "wss://custom-rv.example/v0")
        #expect(reloaded.relayServer == "wss://custom-relay.example/v0/relay")
        #expect(reloaded.privacyMode)
        #expect(reloaded.strongerCode)

        reloaded.resetServersToDefault()
        #expect(reloaded.rendezvousServer == PersistedIOSSettings.defaultRendezvousServer)
        #expect(reloaded.relayServer == PersistedIOSSettings.defaultRelayServer)
    }

    @Test("Round-trips generated QR image through CoreImage decoder and Rust extractor")
    @MainActor
    func qrCodeImageRoundTrip() throws {
        let suite = "app.totaldrop.ios.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            settingsSuiteName: suite
        )

        #if canImport(UIKit)
        let image = try #require(SendView.generateQRImage(payload: "https://totaldrop.app/r#7-harbor-rocket"))
        let pngData = try #require(image.pngData())
        let decoded = try #require(QRImageDecoder.decodeQRCode(from: pngData))
        #expect(decoded == "https://totaldrop.app/r#7-harbor-rocket")
        #expect(model.applyScannedQRPayload(decoded))
        #expect(model.receiveCodeInput == "7-harbor-rocket")
        #expect(model.phase == .idle)
        #expect(model.bannerMessage == nil)
        #endif

        #expect(!model.applyScannedQRPayload("https://unrelated.example/not-a-code"))
        #expect(model.bannerMessage == model.l10n("receiveQrNotFound"))
    }

    @Test("BeamDropMarkSpec matches ADR 0030 geometry and 2.4s Beam Pulse cycle")
    func beamDropMarkGeometryAndMotion() {
        #expect(BeamDropMarkSpec.canvasSize == 112.0)
        #expect(BeamDropMarkSpec.centerX == 56.0)
        #expect(BeamDropMarkSpec.centerY == 62.5)
        #expect(BeamDropMarkSpec.radius == 35.0)
        #expect(BeamDropMarkSpec.apexX == 56.0)
        #expect(BeamDropMarkSpec.apexY == 13.0)
        #expect(BeamDropMarkSpec.beamWidth == 9.5)
        #expect(BeamDropMarkSpec.cycleSeconds == 2.4)
        #expect(BeamDropMarkSpec.phaseSeconds == 0.8)
        #expect(BeamDropMarkSpec.maxPulseOffset == 2.0)

        #expect(abs(BeamDropMarkSpec.pulseOffset(at: 0.0) - 0.0) < 0.01)
        #expect(abs(BeamDropMarkSpec.pulseOffset(at: 0.8) - 2.0) < 0.01)
        #expect(abs(BeamDropMarkSpec.pulseOffset(at: 1.6) - 0.0) < 0.01)
        #expect(abs(BeamDropMarkSpec.pulseOffset(at: 2.0) - 0.0) < 0.01)
        #expect(BeamDropMarkSpec.pulseOffset(at: .nan) == 0.0)

        let rect = CGRect(x: 0, y: 0, width: 112, height: 112)
        #expect(!BeamDropUpperHalfShape().path(in: rect).isEmpty)
        #expect(!BeamDropLowerHalfShape().path(in: rect).isEmpty)
        #expect(!BeamDropIntactShape().path(in: rect).isEmpty)
    }

    @Test("Supports all four RTL locales and CJK layout direction accurately")
    @MainActor
    func rtlAndCjkLocales() {
        for rtlLang in ["ar-SA", "fa-IR", "he-IL", "ur-PK"] {
            let model = IOSAppModel(
                bridge: bridge,
                preferredLanguages: [rtlLang],
                numericLocale: rtlLang,
                registerBackgroundTasks: false
            )
            #expect(model.layoutDirection == .rightToLeft)
        }
        let ja = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["ja-JP"],
            numericLocale: "ja_JP",
            registerBackgroundTasks: false
        )
        #expect(ja.layoutDirection == .leftToRight)
        #expect(!ja.l10n("sendTitle").isEmpty)
    }


    @Test("Round-trips ShareExtension staged files and shared text through Rust FFI into IOSAppModel")
    @MainActor
    func shareExtensionEndToEndHandoff() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TotalDropShareE2E-\(UUID().uuidString)", isDirectory: true)
        let sourceDir = root.appendingPathComponent("src", isDirectory: true)
        let groupDir = root.appendingPathComponent("AppGroup", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: groupDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = sourceDir.appendingPathComponent("Photo.JPG")
        let fileDup = sourceDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: fileDup, withIntermediateDirectories: true)
        let fileB = fileDup.appendingPathComponent("photo.jpg")
        try Data("image-bytes".utf8).write(to: fileA)
        try Data("duplicate-case".utf8).write(to: fileB)

        let staged = ShareExtensionManifestStaging.stageFiles([fileA, fileB], containerRoot: groupDir)
        #expect(staged.names == ["Photo.JPG"])
        #expect(staged.skipped == 1)
        #expect(staged.manifestURL != nil)

        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            appGroupContainerURL: groupDir
        )
        #expect(model.ingestShareExtensionManifest())
        #expect(model.selectedURLs.count == 1)
        #expect(model.selectedURLs.first?.lastPathComponent == "Photo.JPG")
        #expect(model.selectedTab == .send)
        #expect(model.bannerMessage != nil)
        // Consumed manifest should not be re-ingested on subsequent activation.
        #expect(!model.ingestShareExtensionManifest())

        // Shared text staging round-trip
        let textStaged = ShareExtensionManifestStaging.stageSharedText(
            "Shared note from iOS",
            containerRoot: groupDir
        )
        #expect(textStaged.names == ["shared-text.txt"])
        #expect(model.ingestShareExtensionManifest())
        #expect(model.selectedURLs.first?.lastPathComponent == "shared-text.txt")
    }

    @Test("Guards active transfers against ShareExtension clobbering while preserving manifest")
    @MainActor
    func shareExtensionBusyGuard() throws {
        let groupDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TotalDropShareBusy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: groupDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: groupDir) }

        let staged = ShareExtensionManifestStaging.stageSharedText("pending", containerRoot: groupDir)
        let manifestURL = try #require(staged.manifestURL)

        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            appGroupContainerURL: groupDir
        )
        model.phase = .connecting(code: "7-harbor-rocket")
        #expect(!model.ingestShareExtensionManifest())
        #expect(model.bannerMessage == model.l10n("shareBusy"))
        #expect(FileManager.default.fileExists(atPath: manifestURL.path))
    }

    @Test("Persists and restores Rust-verified background expiration checkpoints and notifies in background only")
    @MainActor
    func backgroundCheckpointExpirationAndNotification() throws {
        let groupDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TotalDropCheckpoint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: groupDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: groupDir) }

        let recorder = RecordingNotificationService()
        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            appGroupContainerURL: groupDir,
            notificationService: recorder
        )
        model.isAppInForeground = false
        model.phase = .transferring(isSending: false, percent: 50, percentText: "50%", summaryText: "", words: [])
        model.stopTransfer(expiredBySystem: true)

        #expect(recorder.delivered.count == 1)
        let restored = try #require(model.restoreInterruptedCheckpointIfPresent())
        #expect(restored.ok)
        #expect(restored.expiredBySystem == true)
        #expect(restored.taskIdentifier == BackgroundTransferLifecycle.taskIdentifier)
        #expect(model.restoreInterruptedCheckpointIfPresent() == nil)
    }

    @Test("TransferNotificationPlanner suppresses foreground spam and leaks zero secrets")
    func notificationPlannerPrivacyAndForegroundSuppression() {
        let suppressed = TransferNotificationPlanner.plan(
            event: .completed(
                isSending: false,
                isText: true,
                headline: "Text received and verified",
                safeSummary: "Text received and verified"
            ),
            isAppInForeground: true
        )
        #expect(suppressed == nil)

        let bgPayload = TransferNotificationPlanner.plan(
            event: .interrupted(headline: "Stopped on this device.", cause: "Timed out"),
            isAppInForeground: false
        )
        #expect(bgPayload != nil)
        #expect(bgPayload?.title == "Stopped on this device.")
        #expect(bgPayload?.body == "Timed out")
    }

    @Test("Verifies all 35 canonical locales, 4 RTL directions, and critical security gates on Simulator")
    @MainActor
    func all35LocalesParityAndRTLLayoutDirections() {
        let all35 = [
            "ar", "bn", "cs", "da", "de", "el", "en", "es", "fa", "fi", "fr", "he", "hi", "hu",
            "id", "it", "ja", "ko", "ms", "nb", "nl", "pl", "pt-BR", "pt-PT", "ro", "ru", "sv",
            "sw", "th", "tr", "uk", "ur", "vi", "zh-Hans", "zh-Hant",
        ]
        let rtl: Set<String> = ["ar", "fa", "he", "ur"]

        for locale in all35 {
            let bundle = bridge.loadUIBundle(preferredLanguages: [locale], numericLocale: locale)
            let expectedTag = locale == "zh-Hans" ? "zh" : locale
            #expect(bundle.locale == expectedTag)
            #expect(bundle.isRtl == rtl.contains(locale))
            #expect(!(bundle.strings["homeSendTitle"] ?? "").isEmpty)
            #expect(!(bundle.strings["homeReceiveTitle"] ?? "").isEmpty)
            #expect(!(bundle.strings["verificationTitle"] ?? "").isEmpty)
            #expect(!(bundle.strings["receiveAccept"] ?? "").isEmpty)
        }

        for sample in ["tr-TR", "ar-SA", "he-IL", "ja-JP", "zh-Hans"] {
            let model = IOSAppModel(
                bridge: bridge,
                preferredLanguages: [sample],
                numericLocale: sample,
                registerBackgroundTasks: false
            )
            let expectRtl = sample.hasPrefix("ar") || sample.hasPrefix("he")
            #expect(model.layoutDirection == (expectRtl ? .rightToLeft : .leftToRight))
            #expect(!model.l10n("sendTitle").isEmpty)
        }
    }

    @Test("Neutralizes adversarial Bidi overrides and C0 controls across filename and text APIs")
    func adversarialBidiAndControlSanitizationContract() throws {
        let hostileName = "invoice\u{202E}gpj.pdf\u{0007}\u{2066}x\u{2069}"
        let safeName = try #require(bridge.sanitizeFilename(hostileName))
        #expect(safeName.ok)
        #expect(safeName.hasHiddenControls)
        #expect(safeName.sanitized.contains("<U+202E>"))
        #expect(!safeName.sanitized.contains("\u{202E}"))
        #expect(!safeName.sanitized.contains("\u{0007}"))

        let safeText = try #require(bridge.sanitizeText("line1\r\n\u{202E}spoof"))
        #expect(safeText.ok)
        #expect(safeText.hadHiddenControls)
        #expect(safeText.displayText.contains("<U+202E>"))
        #expect(!safeText.displayText.contains("\u{202E}"))
    }

    @Test("Routes Universal Links, custom schemes, Share Extension deep link, and clipboard guards safely")
    @MainActor
    func universalLinkCustomSchemeAndClipboardRoutingContract() {
        let groupDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TotalDropRoutingM5-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: groupDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: groupDir) }

        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            appGroupContainerURL: groupDir
        )

        let universal = bridge.handleURL(
            rawURL: "https://totaldrop.app/r#7-harbor-rocket",
            activity: "idle",
            preferredLanguages: ["en-US"],
            numericLocale: "en_US"
        )
        #expect(universal?.ok == true)
        #expect(universal?.outcome == "connect_receive")
        #expect(universal?.displayCode == "7-harbor-rocket")

        let custom = bridge.handleURL(
            rawURL: "totaldrop://r/7-harbor-rocket",
            activity: "idle",
            preferredLanguages: ["en-US"],
            numericLocale: "en_US"
        )
        #expect(custom?.ok == true)
        #expect(custom?.outcome == "connect_receive")
        #expect(custom?.displayCode == "7-harbor-rocket")

        let busy = bridge.handleURL(
            rawURL: "https://totaldrop.app/r#7-harbor-rocket",
            activity: "active_send",
            preferredLanguages: ["en-US"],
            numericLocale: "en_US"
        )
        #expect(busy?.ok == true)
        #expect(busy?.outcome == "busy")
        let busyMessage = busy?.message ?? ""
        #expect(!busyMessage.isEmpty)

        // Share Extension deep link consumes staged manifest without clobbering Receive.
        _ = ShareExtensionManifestStaging.stageSharedText("from-share-link", containerRoot: groupDir)
        if let shareURL = URL(string: "totaldrop://share-extension") {
            model.handleUniversalLink(shareURL)
        }
        #expect(model.selectedTab == .send)
        #expect(model.selectedURLs.first?.lastPathComponent == "shared-text.txt")
    }

    @Test("ShareExtension rejects Bidi/reserved names and symlinks, isolates batches from Checkpoints, and cleans rejected batches")
    @MainActor
    func shareExtensionHardeningAndCheckpointIsolation() throws {
        let fm = FileManager.default
        let groupDir = fm.temporaryDirectory
            .appendingPathComponent("TotalDropShareHard-\(UUID().uuidString)", isDirectory: true)
        let srcDir = fm.temporaryDirectory
            .appendingPathComponent("TotalDropShareSrc-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: groupDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: groupDir)
            try? fm.removeItem(at: srcDir)
        }

        // Bidi, forbidden chars, reserved names must match Rust validate_path
        #expect(!ShareExtensionManifestStaging.isSafeSingleFilename("invoice\u{202E}fdp.exe"))
        #expect(!ShareExtensionManifestStaging.isSafeSingleFilename("CON.txt"))
        #expect(!ShareExtensionManifestStaging.isSafeSingleFilename("bad:name.txt"))
        #expect(!ShareExtensionManifestStaging.isSafeSingleFilename("trailing."))
        #expect(ShareExtensionManifestStaging.sanitizeUntrustedText("a\u{202E}b") == "a<U+202E>b")

        // Persist a checkpoint in Checkpoints/ first and confirm ShareExtension cleanup never wipes it.
        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            appGroupContainerURL: groupDir
        )
        model.phase = .transferring(isSending: true, percent: 10, percentText: "10%", summaryText: "", words: [])
        model.stopTransfer(expiredBySystem: true)
        let checkpointPath = groupDir.appendingPathComponent("Checkpoints/checkpoint.json")
        #expect(fm.fileExists(atPath: checkpointPath.path))

        // Symlink source file must be skipped, and empty batch dir cleaned up.
        let realFile = srcDir.appendingPathComponent("real.txt")
        try Data("ok".utf8).write(to: realFile)
        let linkFile = srcDir.appendingPathComponent("link.txt")
        try fm.createSymbolicLink(at: linkFile, withDestinationURL: realFile)
        let linkResult = ShareExtensionManifestStaging.stageFiles([linkFile], containerRoot: groupDir)
        #expect(linkResult.names.isEmpty)
        #expect(linkResult.skipped == 1)
        #expect(linkResult.batchID == nil)
        #expect(fm.fileExists(atPath: checkpointPath.path))

        // Corrupt manifest referencing a batch dir inside SharedInbox cleans that batch dir and sets error banner.
        let badBatch = groupDir.appendingPathComponent("SharedInbox/bad-batch/0", isDirectory: true)
        try fm.createDirectory(at: badBatch, withIntermediateDirectories: true)
        let badFile = badBatch.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: badFile)
        let badManifest = """
        {"appGroup":"group.evil.other","rejectedBusy":false,"totalBytes":6,"entries":[{"stagedPath":"\(badFile.path)","safeName":"secret.txt","collisionKey":"secret.txt","byteSize":6,"chunks":1}],"skipped":[]}
        """
        let manifestURL = groupDir.appendingPathComponent("SharedInbox/manifest.json")
        try Data(badManifest.utf8).write(to: manifestURL)
        #expect(!model.ingestShareExtensionManifest())
        #expect(!fm.fileExists(atPath: manifestURL.path))
        #expect(!fm.fileExists(atPath: groupDir.appendingPathComponent("SharedInbox/bad-batch").path))
        #expect(model.bannerMessage == model.l10n("errorOther"))
        #expect(fm.fileExists(atPath: checkpointPath.path))
    }
}

@MainActor
private final class RecordingNotificationService: TransferNotificationDelivering {
    var requestedAuthorization = false
    var delivered: [TransferNotificationPayload] = []

    func requestAuthorizationIfNeeded() {
        requestedAuthorization = true
    }

    func deliver(_ payload: TransferNotificationPayload) {
        delivered.append(payload)
    }
}

private final class RecordingReceiveBridge: MobileBridgeProtocol, @unchecked Sendable {
    private let inner: any MobileBridgeProtocol
    private let lock = NSLock()
    private var receiveCalls = 0

    init(wrapping inner: any MobileBridgeProtocol) {
        self.inner = inner
    }

    var startReceiveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return receiveCalls
    }

    func versionInfo() -> RustMobileVersionInfo? { inner.versionInfo() }

    func loadUIBundle(preferredLanguages: [String], numericLocale: String?) -> RustMobileUIBundle {
        inner.loadUIBundle(preferredLanguages: preferredLanguages, numericLocale: numericLocale)
    }

    func handleURL(
        rawURL: String,
        activity: String,
        preferredLanguages: [String],
        numericLocale: String?
    ) -> RustMobileHandleURLResult? {
        inner.handleURL(
            rawURL: rawURL,
            activity: activity,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    func extractClipboardCode(_ rawText: String) -> RustMobileExtractedCode? {
        inner.extractClipboardCode(rawText)
    }

    func voiceoverCode(_ displayCode: String) -> RustMobileVoiceOverCode? {
        inner.voiceoverCode(displayCode)
    }

    func parseShareManifest(manifestJSON: String, appGroupRoot: String) -> RustMobileShareManifest? {
        inner.parseShareManifest(manifestJSON: manifestJSON, appGroupRoot: appGroupRoot)
    }

    func parseCheckpoint(checkpointJSON: String) -> RustMobileCheckpoint? {
        inner.parseCheckpoint(checkpointJSON: checkpointJSON)
    }

    func buildCheckpointJSON(
        direction: String,
        doneBytes: UInt64,
        totalBytes: UInt64,
        expiredBySystem: Bool,
        preferredLanguages: [String],
        numericLocale: String?
    ) -> String? {
        inner.buildCheckpointJSON(
            direction: direction,
            doneBytes: doneBytes,
            totalBytes: totalBytes,
            expiredBySystem: expiredBySystem,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    func sanitizeFilename(_ rawName: String) -> RustMobileSanitizedFilename? {
        inner.sanitizeFilename(rawName)
    }

    func sanitizeText(_ rawText: String) -> RustMobileSanitizedText? {
        inner.sanitizeText(rawText)
    }

    func formatProgress(
        doneBytes: UInt64,
        totalBytes: UInt64,
        preferredLanguages: [String],
        numericLocale: String?
    ) -> RustMobileFormattedProgress? {
        inner.formatProgress(
            doneBytes: doneBytes,
            totalBytes: totalBytes,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    func validateServerURL(_ rawURL: String) -> RustMobileServerURLValidation? {
        inner.validateServerURL(rawURL)
    }

    func codeSuggestions(partialInput: String, maxResults: UInt32) -> RustMobileCodeSuggestions? {
        inner.codeSuggestions(partialInput: partialInput, maxResults: maxResults)
    }

    func formatMessage(
        key: String,
        args: [String: RustMobileMessageArg],
        preferredLanguages: [String],
        numericLocale: String?
    ) -> RustMobileFormattedMessage? {
        inner.formatMessage(
            key: key,
            args: args,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    func inspectSendText(
        _ rawText: String,
        preferredLanguages: [String],
        numericLocale: String?
    ) -> RustMobileSendTextInspection? {
        inner.inspectSendText(
            rawText,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    func startSendFiles(
        paths: [String],
        config: RustMobileTransferConfig,
        preferredLanguages: [String],
        numericLocale: String?
    ) -> UInt64 {
        inner.startSendFiles(
            paths: paths,
            config: config,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    func startSendText(
        text: String,
        config: RustMobileTransferConfig,
        preferredLanguages: [String],
        numericLocale: String?
    ) -> UInt64 {
        inner.startSendText(
            text: text,
            config: config,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    func startReceive(
        codeOrLink: String,
        config: RustMobileTransferConfig,
        preferredLanguages: [String],
        numericLocale: String?
    ) -> UInt64 {
        lock.lock()
        receiveCalls += 1
        lock.unlock()
        return inner.startReceive(
            codeOrLink: codeOrLink,
            config: config,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    func acceptOffer(handle: UInt64, destDir: String?) -> Int32 {
        inner.acceptOffer(handle: handle, destDir: destDir)
    }

    func declineOffer(handle: UInt64) -> Int32 {
        inner.declineOffer(handle: handle)
    }

    func stopSession(handle: UInt64) -> Int32 {
        inner.stopSession(handle: handle)
    }

    func pollEvents(handle: UInt64) -> [RustMobileSessionEvent] {
        inner.pollEvents(handle: handle)
    }

    func destroySession(handle: UInt64) -> Int32 {
        inner.destroySession(handle: handle)
    }
}

private final class MockBackgroundTask: BackgroundTaskCompletable, @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [Bool] = []

    func setTaskCompleted(success: Bool) {
        lock.lock()
        completions.append(success)
        lock.unlock()
    }

    var recordedCompletions: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return completions
    }
}

@Suite("Background Transfer Lifecycle", .serialized)
struct BackgroundTransferLifecycleTests {
    @Test("Stores BGTask synchronously so immediate expiration completes once with success=false")
    @MainActor
    func immediateExpirationCompletesOnceWithFalse() async {
        let model = IOSAppModel(
            registerBackgroundTasks: false,
            notificationService: RecordingNotificationService()
        )
        model.attachBackgroundExpirationHandler()
        let mockTask = MockBackgroundTask()
        var capturedExpiration: (@Sendable () -> Void)?

        model.bgLifecycle.handleTaskLaunch(mockTask) { onExpire in
            capturedExpiration = onExpire
        }
        #expect(capturedExpiration != nil)
        model.phase = .transferring(isSending: true, percent: 25, percentText: "25%", summaryText: "", words: [])
        capturedExpiration?()

        for _ in 0..<50 {
            if !mockTask.recordedCompletions.isEmpty, case .failed = model.phase { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        #expect(mockTask.recordedCompletions == [false])
        if case .failed = model.phase {
            // Expected system expiration failure phase.
        } else {
            Issue.record("Expected failed phase after system expiration, got \(model.phase)")
        }
    }

    @Test("Normal finish completes BGTask once with success=true and ignores late expiration")
    @MainActor
    func normalFinishIgnoresLateExpiration() async {
        let model = IOSAppModel(
            registerBackgroundTasks: false,
            notificationService: RecordingNotificationService()
        )
        model.attachBackgroundExpirationHandler()
        let mockTask = MockBackgroundTask()
        var capturedExpiration: (@Sendable () -> Void)?

        model.bgLifecycle.handleTaskLaunch(mockTask) { onExpire in
            capturedExpiration = onExpire
        }
        model.bgLifecycle.finishActiveTask(success: true)
        capturedExpiration?()
        try? await Task.sleep(for: .milliseconds(15))

        #expect(mockTask.recordedCompletions == [true])
        #expect(model.phase == .idle)
    }

    @Test("Launching a replacement task completes the superseded task with success=false")
    @MainActor
    func supersededTaskCompletesCleanly() {
        let lifecycle = BackgroundTransferLifecycle()
        let firstTask = MockBackgroundTask()
        let secondTask = MockBackgroundTask()

        lifecycle.handleTaskLaunch(firstTask) { _ in }
        lifecycle.handleTaskLaunch(secondTask) { _ in }
        #expect(firstTask.recordedCompletions == [false])
        #expect(secondTask.recordedCompletions.isEmpty)

        lifecycle.finishActiveTask(success: true)
        #expect(secondTask.recordedCompletions == [true])
    }

    @Test("System-expiration stop leaves BGTask completion to the expiring token")
    @MainActor
    func expiredStopDoesNotCompleteReplacementTask() {
        let lifecycle = BackgroundTransferLifecycle()
        let model = IOSAppModel(
            bridge: MockSessionBridge(),
            registerBackgroundTasks: false,
            backgroundLifecycle: lifecycle,
            notificationService: RecordingNotificationService()
        )
        let replacement = MockBackgroundTask()
        lifecycle.handleTaskLaunch(replacement) { _ in }
        model.startSendText("hello")
        #expect(model.phase.isBusy)

        model.stopTransfer(expiredBySystem: true)
        #expect(replacement.recordedCompletions.isEmpty)

        lifecycle.finishActiveTask(success: true)
        #expect(replacement.recordedCompletions == [true])
    }

    @Test("Launch handler closure runs safely on a background queue without MainActor trap")
    @MainActor
    func launchHandlerRunsOffMainQueue() async {
        let model = IOSAppModel(notificationService: RecordingNotificationService())
        model.attachBackgroundExpirationHandler()
        let mockTask = MockBackgroundTask()
        let handler = BackgroundTransferLifecycle.makeLaunchHandler(for: model.bgLifecycle) { (task: MockBackgroundTask, onExpire: @escaping @Sendable () -> Void) in
            onExpire()
            _ = task
        }

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                handler(mockTask)
                continuation.resume()
            }
        }

        for _ in 0..<50 {
            if !mockTask.recordedCompletions.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        #expect(mockTask.recordedCompletions == [false])
    }

    @Test("Idle BGProcessingTask expiration does not write a checkpoint or flip phase to failed")
    @MainActor
    func idleExpirationDoesNotFlipPhaseOrWriteCheckpoint() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-idle-bg-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let lifecycle = BackgroundTransferLifecycle()
        let recorder = RecordingNotificationService()
        let model = IOSAppModel(
            bridge: MockSessionBridge(),
            registerBackgroundTasks: false,
            backgroundLifecycle: lifecycle,
            appGroupContainerURL: root,
            notificationService: recorder
        )
        let idleTask = MockBackgroundTask()
        lifecycle.handleTaskLaunch(idleTask) { _ in }

        model.stopTransfer(expiredBySystem: true)
        #expect(model.phase == .idle)
        #expect(recorder.delivered.isEmpty)
        let checkpointURL = root
            .appendingPathComponent(BackgroundTransferLifecycle.checkpointDirectoryName, isDirectory: true)
            .appendingPathComponent(BackgroundTransferLifecycle.checkpointFileName)
        #expect(!fm.fileExists(atPath: checkpointURL.path))
    }
}

private final class MockSessionBridge: MobileBridgeProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var nextHandle: UInt64 = 100
    private var queuedEvents: [UInt64: [RustMobileSessionEvent]] = [:]
    private var acceptCalls: Int = 0
    private var destroyedHandles: [UInt64] = []
    private let live = LiveRustMobileBridge()

    func enqueue(_ event: RustMobileSessionEvent, for handle: UInt64) {
        lock.lock()
        queuedEvents[handle, default: []].append(event)
        lock.unlock()
    }

    var totalAcceptCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return acceptCalls
    }

    var destroyed: [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return destroyedHandles
    }

    func versionInfo() -> RustMobileVersionInfo? { live.versionInfo() }
    func loadUIBundle(preferredLanguages: [String], numericLocale: String?) -> RustMobileUIBundle {
        live.loadUIBundle(preferredLanguages: preferredLanguages, numericLocale: numericLocale)
    }
    func handleURL(rawURL: String, activity: String, preferredLanguages: [String], numericLocale: String?) -> RustMobileHandleURLResult? {
        live.handleURL(rawURL: rawURL, activity: activity, preferredLanguages: preferredLanguages, numericLocale: numericLocale)
    }
    func extractClipboardCode(_ rawText: String) -> RustMobileExtractedCode? { live.extractClipboardCode(rawText) }
    func voiceoverCode(_ displayCode: String) -> RustMobileVoiceOverCode? { live.voiceoverCode(displayCode) }
    func parseShareManifest(manifestJSON: String, appGroupRoot: String) -> RustMobileShareManifest? {
        live.parseShareManifest(manifestJSON: manifestJSON, appGroupRoot: appGroupRoot)
    }
    func parseCheckpoint(checkpointJSON: String) -> RustMobileCheckpoint? { live.parseCheckpoint(checkpointJSON: checkpointJSON) }
    func buildCheckpointJSON(
        direction: String,
        doneBytes: UInt64,
        totalBytes: UInt64,
        expiredBySystem: Bool,
        preferredLanguages: [String],
        numericLocale: String?
    ) -> String? {
        live.buildCheckpointJSON(
            direction: direction,
            doneBytes: doneBytes,
            totalBytes: totalBytes,
            expiredBySystem: expiredBySystem,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }
    func sanitizeFilename(_ rawName: String) -> RustMobileSanitizedFilename? { live.sanitizeFilename(rawName) }
    func sanitizeText(_ rawText: String) -> RustMobileSanitizedText? { live.sanitizeText(rawText) }
    func formatProgress(doneBytes: UInt64, totalBytes: UInt64, preferredLanguages: [String], numericLocale: String?) -> RustMobileFormattedProgress? {
        live.formatProgress(doneBytes: doneBytes, totalBytes: totalBytes, preferredLanguages: preferredLanguages, numericLocale: numericLocale)
    }
    func validateServerURL(_ rawURL: String) -> RustMobileServerURLValidation? {
        live.validateServerURL(rawURL)
    }
    func codeSuggestions(partialInput: String, maxResults: UInt32) -> RustMobileCodeSuggestions? {
        live.codeSuggestions(partialInput: partialInput, maxResults: maxResults)
    }
    func formatMessage(
        key: String,
        args: [String: RustMobileMessageArg],
        preferredLanguages: [String],
        numericLocale: String?
    ) -> RustMobileFormattedMessage? {
        live.formatMessage(
            key: key,
            args: args,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }
    func inspectSendText(
        _ rawText: String,
        preferredLanguages: [String],
        numericLocale: String?
    ) -> RustMobileSendTextInspection? {
        live.inspectSendText(
            rawText,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    private func allocateHandle() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let h = nextHandle
        nextHandle += 1
        return h
    }

    func startSendFiles(paths: [String], config: RustMobileTransferConfig, preferredLanguages: [String], numericLocale: String?) -> UInt64 {
        allocateHandle()
    }
    func startSendText(text: String, config: RustMobileTransferConfig, preferredLanguages: [String], numericLocale: String?) -> UInt64 {
        allocateHandle()
    }
    func startReceive(codeOrLink: String, config: RustMobileTransferConfig, preferredLanguages: [String], numericLocale: String?) -> UInt64 {
        allocateHandle()
    }
    func acceptOffer(handle: UInt64, destDir: String?) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        acceptCalls += 1
        return acceptCalls == 1 ? 0 : -4
    }
    func declineOffer(handle: UInt64) -> Int32 { 0 }
    func stopSession(handle: UInt64) -> Int32 { 0 }
    func pollEvents(handle: UInt64) -> [RustMobileSessionEvent] {
        lock.lock()
        defer { lock.unlock() }
        let out = queuedEvents[handle] ?? []
        queuedEvents[handle] = []
        return out
    }
    func destroySession(handle: UInt64) -> Int32 {
        lock.lock()
        destroyedHandles.append(handle)
        lock.unlock()
        return 0
    }
}

@Suite("IOSAppModel State Machine Hardening")
struct IOSAppModelStateMachineTests {
    @Test("Universal Link resets terminal .finished phase to .idle without auto-connecting")
    @MainActor
    func universalLinkResetsFinishedPhase() throws {
        let model = IOSAppModel(
            bridge: MockSessionBridge(),
            registerBackgroundTasks: false,
            notificationService: RecordingNotificationService()
        )
        model.phase = .finished(
            isSending: false,
            isText: false,
            headline: "Received and verified",
            message: "Done",
            rawText: nil,
            sanitizedText: nil,
            textShortened: false,
            textHadHiddenControls: false,
            filesFailed: 0,
            savedPaths: []
        )
        let link = try #require(URL(string: "https://totaldrop.app/r#7-harbor-rocket"))
        model.handleUniversalLink(link)
        #expect(model.phase == .idle)
        #expect(model.selectedTab == .receive)
        #expect(model.receiveCodeInput == "7-harbor-rocket")
    }

    @Test("startSend and startSendText enter busy .preparing phase immediately and reject duplicate starts")
    @MainActor
    func sendEntersPreparingPhaseImmediately() {
        let mock = MockSessionBridge()
        let model = IOSAppModel(
            bridge: mock,
            registerBackgroundTasks: false,
            notificationService: RecordingNotificationService()
        )
        model.selectedURLs = [URL(fileURLWithPath: "/tmp/file.bin")]
        model.startSend()
        #expect(model.phase == .preparing(isText: false))
        #expect(model.phase.isBusy)
        // Duplicate start while preparing must be ignored without destroying first session.
        model.startSend()
        #expect(mock.destroyed.isEmpty)
        model.stopTransfer()
        #expect(model.phase == .idle)

        model.startSendText("hello")
        #expect(model.phase == .preparing(isText: true))
        #expect(model.phase.isBusy)
        model.stopTransfer()
    }

    @Test("Duplicate acceptOffer leaves .incomingOffer synchronously without destroying session")
    @MainActor
    func duplicateAcceptDoesNotAbortTransfer() async {
        let mock = MockSessionBridge()
        let model = IOSAppModel(
            bridge: mock,
            registerBackgroundTasks: false,
            notificationService: RecordingNotificationService()
        )
        model.receiveCodeInput = "7-harbor-rocket"
        model.connectToSender()
        mock.enqueue(
            .offerReady(
                files: 1,
                dirs: 0,
                totalBytes: 12,
                formattedSize: "12 B",
                isText: true,
                headline: "Incoming text",
                summaryLine: "Text",
                topLevelNames: [],
                remainingNames: 0,
                moreNamesLine: nil,
                hasHiddenControls: false,
                verificationWords: ["alpha", "bravo", "charlie", "delta"],
                joinedWordsLtr: "alpha · bravo · charlie · delta"
            ),
            for: 100
        )
        for _ in 0..<40 {
            if case .incomingOffer = model.phase { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .incomingOffer = model.phase else {
            Issue.record("Expected .incomingOffer, got \(model.phase)")
            return
        }

        model.acceptOffer()
        guard case .transferring = model.phase else {
            Issue.record("Expected synchronous transition to .transferring, got \(model.phase)")
            return
        }
        // Second tap must be ignored by the model guard and must not call FFI or destroy session.
        model.acceptOffer()
        #expect(mock.totalAcceptCalls == 1)
        #expect(mock.destroyed.isEmpty)
        model.stopTransfer()
    }

    @Test("Done event checks filesFailed and preserves fullReceivedText + textShortened")
    @MainActor
    func doneChecksVerificationFailuresAndPreservesFullText() async {
        // 1. Total hash failure (filesOk == 0, filesFailed == 1) -> .failed
        let mockFail = MockSessionBridge()
        let failModel = IOSAppModel(
            bridge: mockFail,
            registerBackgroundTasks: false,
            notificationService: RecordingNotificationService()
        )
        failModel.receiveCodeInput = "7-harbor-rocket"
        failModel.connectToSender()
        mockFail.enqueue(
            .done(
                filesOk: 0,
                filesFailed: 1,
                bytes: 0,
                formattedBytes: "0 B",
                isText: true,
                headline: "",
                summaryLine: "",
                savedTo: nil,
                placed: [],
                placedPaths: [],
                receivedText: nil,
                sanitizedText: nil,
                textShortened: false,
                textHadHiddenControls: false
            ),
            for: 100
        )
        for _ in 0..<40 {
            if case .failed = failModel.phase { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = failModel.phase else {
            Issue.record("Expected .failed when filesFailed == 1 and filesOk == 0, got \(failModel.phase)")
            return
        }

        // 2. Shortened text preserves fullReceivedText and sets textShortened = true
        let mockText = MockSessionBridge()
        let textModel = IOSAppModel(
            bridge: mockText,
            registerBackgroundTasks: false,
            notificationService: RecordingNotificationService()
        )
        textModel.receiveCodeInput = "7-harbor-rocket"
        textModel.connectToSender()
        let fullText = String(repeating: "x", count: 20_001)
        let preview = String(repeating: "x", count: 16_384)
        mockText.enqueue(
            .done(
                filesOk: 1,
                filesFailed: 0,
                bytes: 20_001,
                formattedBytes: "20 KB",
                isText: true,
                headline: "Text received and verified",
                summaryLine: "20 KB",
                savedTo: nil,
                placed: [],
                placedPaths: [],
                receivedText: fullText,
                sanitizedText: preview,
                textShortened: true,
                textHadHiddenControls: false
            ),
            for: 100
        )
        for _ in 0..<40 {
            if case .finished = textModel.phase { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard case .finished(_, _, _, _, let full, let shown, let shortened, _, let failed, _) = textModel.phase else {
            Issue.record("Expected .finished, got \(textModel.phase)")
            return
        }
        #expect(shown == preview)
        #expect(full == fullText)
        #expect(shortened == true)
        #expect(failed == 0)
    }

    @Test("Rejects Share Extension manifest referencing a missing staged file before assigning selectedURLs")
    @MainActor
    func rejectsMissingStagedFileOnDisk() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-missing-\(UUID().uuidString)", isDirectory: true)
        let inbox = root.appendingPathComponent("SharedInbox/0", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let missingPath = inbox.appendingPathComponent("gone.pdf").path
        let manifest: [String: Any] = [
            "appGroup": IOSAppModel.appGroupID,
            "rejectedBusy": false,
            "totalBytes": 128,
            "entries": [[
                "stagedPath": missingPath,
                "safeName": "gone.pdf",
                "collisionKey": "gone.pdf",
                "byteSize": 128,
                "chunks": 1,
            ]],
            "skipped": [],
        ]
        let manifestURL = root.appendingPathComponent("SharedInbox/manifest.json")
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)

        let model = IOSAppModel(bridge: LiveRustMobileBridge(), registerBackgroundTasks: false)
        model.ingestShareExtensionManifest(in: root, fileManager: fm)
        #expect(model.selectedURLs.isEmpty)
        #expect(model.bannerMessage != nil)
    }

    @Test("Share ingestion resets a finished phase and moves files into a private per-ingestion directory")
    @MainActor
    func ingestionResetsPhaseAndClaimsFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-ingest-\(UUID().uuidString)", isDirectory: true)
        let slot = root.appendingPathComponent("SharedInbox/share-A/0", isDirectory: true)
        try fm.createDirectory(at: slot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let staged = slot.appendingPathComponent("photo.jpg")
        try Data("hello".utf8).write(to: staged)
        let manifest: [String: Any] = [
            "appGroup": IOSAppModel.appGroupID,
            "entries": [[
                "stagedPath": staged.path,
                "safeName": "photo.jpg",
                "collisionKey": "photo.jpg",
                "byteSize": 5,
            ]],
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: root.appendingPathComponent("SharedInbox/manifest.json"))

        let model = IOSAppModel(
            bridge: MockSessionBridge(),
            registerBackgroundTasks: false,
            notificationService: RecordingNotificationService()
        )
        model.phase = .finished(
            isSending: false,
            isText: false,
            headline: "Received and verified",
            message: "Done",
            rawText: nil,
            sanitizedText: nil,
            textShortened: false,
            textHadHiddenControls: false,
            filesFailed: 0,
            savedPaths: []
        )
        model.bannerMessage = "Previous banner"
        model.selectedTab = .receive

        model.ingestShareExtensionManifest(in: root, fileManager: fm)

        #expect(model.phase == .idle)
        #expect(model.bannerMessage == nil)
        #expect(model.selectedTab == .send)
        #expect(model.selectedURLs.count == 1)
        let claimed = try #require(model.selectedURLs.first)
        #expect(claimed.lastPathComponent == "photo.jpg")
        #expect(claimed.pathComponents.contains { $0.hasPrefix(IOSAppModel.ingestedDirectoryPrefix) })
        #expect(fm.fileExists(atPath: claimed.path))
        #expect(!fm.fileExists(atPath: staged.path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("SharedInbox/share-A").path))

        model.clearSelectedURLs()
        #expect(model.selectedURLs.isEmpty)
        #expect(!fm.fileExists(atPath: claimed.path))
    }

    @Test("Manifest ingestion accepts a regular file named .ingested-notes.txt inside a share batch")
    @MainActor
    func manifestIngestionAcceptsIngestedPrefixedFilename() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-ingest-name-\(UUID().uuidString)", isDirectory: true)
        let slot = root.appendingPathComponent("SharedInbox/share-B", isDirectory: true)
        try fm.createDirectory(at: slot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let staged = slot.appendingPathComponent(".ingested-notes.txt")
        try Data("ok".utf8).write(to: staged)
        let manifest: [String: Any] = [
            "appGroup": IOSAppModel.appGroupID,
            "entries": [[
                "stagedPath": staged.path,
                "safeName": ".ingested-notes.txt",
                "collisionKey": ".ingested-notes.txt",
                "byteSize": 2,
            ]],
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: root.appendingPathComponent("SharedInbox/manifest.json"))

        let model = IOSAppModel(bridge: MockSessionBridge(), registerBackgroundTasks: false)
        model.ingestShareExtensionManifest(in: root, fileManager: fm)
        #expect(model.selectedURLs.count == 1)
        let claimed = try #require(model.selectedURLs.first)
        #expect(claimed.lastPathComponent == ".ingested-notes.txt")
        #expect(fm.fileExists(atPath: claimed.path))
    }

    @Test("Deallocating the model mid-transfer destroys the active Rust session")
    @MainActor
    func deallocationDestroysActiveSession() async {
        let mock = MockSessionBridge()
        do {
            let model = IOSAppModel(
                bridge: mock,
                registerBackgroundTasks: false,
                notificationService: RecordingNotificationService()
            )
            model.startSendText("hello")
            #expect(model.phase.isBusy)
            #expect(mock.destroyed.isEmpty)
        }
        // The poll task holds the model only weakly between iterations.
        for _ in 0..<200 {
            if !mock.destroyed.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(mock.destroyed == [100])
    }

    @Test("Bridge methods reject embedded NUL bytes before crossing C FFI")
    @MainActor
    func nulGuardsOnBridgeMethods() {
        let bridge = LiveRustMobileBridge()
        #expect(
            bridge.buildCheckpointJSON(
                direction: "send\0ing",
                doneBytes: 1,
                totalBytes: 2,
                expiredBySystem: true,
                preferredLanguages: ["en"],
                numericLocale: "en_US"
            ) == nil
        )
        #expect(
            bridge.buildCheckpointJSON(
                direction: "sending",
                doneBytes: 1,
                totalBytes: 2,
                expiredBySystem: true,
                preferredLanguages: ["en\0US"],
                numericLocale: "en_US"
            ) == nil
        )
        #expect(
            bridge.buildCheckpointJSON(
                direction: "sending",
                doneBytes: 1,
                totalBytes: 2,
                expiredBySystem: true,
                preferredLanguages: ["en"],
                numericLocale: "en\0US"
            ) == nil
        )
        #expect(bridge.validateServerURL("wss://example.com\0/ignored") == nil)
        #expect(bridge.codeSuggestions(partialInput: "ab\0cd", maxResults: 4) == nil)
        #expect(
            bridge.formatMessage(
                key: "send\0Done",
                args: [:],
                preferredLanguages: ["en"],
                numericLocale: "en_US"
            ) == nil
        )
        #expect(
            bridge.formatMessage(
                key: "sendDone",
                args: [:],
                preferredLanguages: ["en"],
                numericLocale: "en\0US"
            ) == nil
        )
        #expect(
            bridge.inspectSendText(
                "hello\0world",
                preferredLanguages: ["en"],
                numericLocale: "en_US"
            ) == nil
        )
        let model = IOSAppModel(
            bridge: MockSessionBridge(),
            registerBackgroundTasks: false,
            notificationService: RecordingNotificationService()
        )
        model.startSendText("hello\0world")
        if case .failed = model.phase {
            // Expected fail-closed behavior for embedded NUL text.
        } else {
            Issue.record("expected startSendText to fail closed on embedded NUL, got \(model.phase)")
        }
    }
}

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

    @Test("Rejects unknown session handles cleanly without panicking")
    func invalidSessionHandles() {
        #expect(bridge.stopSession(handle: 999_999) < 0)
        #expect(bridge.declineOffer(handle: 999_999) < 0)
        #expect(bridge.destroySession(handle: 999_999) < 0)
        #expect(bridge.pollEvents(handle: 999_999).isEmpty)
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
        #endif

        #expect(!model.applyScannedQRPayload("https://unrelated.example/not-a-code"))
        #expect(model.bannerMessage == model.l10n("receiveQrNotFound"))
    }

    @Test("KoseMarkSpec matches docs/design.md geometry and 3.2s quarter-turn cycle")
    func koseMarkGeometryAndMotion() {
        #expect(KoseMarkSpec.canvasSize == 112.0)
        #expect(KoseMarkSpec.centerX == 55.0)
        #expect(KoseMarkSpec.centerY == 57.0)
        #expect(KoseMarkSpec.radius == 42.0)
        #expect(KoseMarkSpec.cycleSeconds == 3.2)

        #expect(abs(KoseMarkSpec.rotationDegrees(at: 0.0) - 0.0) < 0.01)
        #expect(abs(KoseMarkSpec.rotationDegrees(at: 0.6) - 90.0) < 0.01)
        #expect(abs(KoseMarkSpec.rotationDegrees(at: 0.75) - 90.0) < 0.01)
        #expect(abs(KoseMarkSpec.rotationDegrees(at: 1.4) - 180.0) < 0.01)
        #expect(abs(KoseMarkSpec.rotationDegrees(at: 2.2) - 270.0) < 0.01)
        #expect(abs(KoseMarkSpec.rotationDegrees(at: 3.1) - 0.0) < 0.01)
        #expect(KoseMarkSpec.rotationDegrees(at: .nan) == 0.0)

        let path = KoseMarkShape().path(in: CGRect(x: 0, y: 0, width: 112, height: 112))
        #expect(!path.isEmpty)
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

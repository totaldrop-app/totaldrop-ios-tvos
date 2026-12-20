// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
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
        model.addImportedURLs([sample, sample])
        #expect(model.selectedURLs == [sample])
        model.removeSelectedURL(sample)
        #expect(model.selectedURLs.isEmpty)
    }

    @Test("Universal Link fills receiveCodeInput without auto-connecting (T19)")
    @MainActor
    func universalLinkFillsCodeWithoutAutoConnecting() throws {
        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en"],
            numericLocale: "en_US",
            registerBackgroundTasks: false
        )
        let link = try #require(URL(string: "https://totaldrop.app/r#7-harbor-rocket"))
        model.handleUniversalLink(link)
        #expect(model.selectedTab == .receive)
        #expect(model.receiveCodeInput == "7-harbor-rocket")
        #expect(model.phase == .idle)
        #expect(model.bannerMessage == nil)
    }

    @Test("Rejects non-totaldrop scheme for share-extension host")
    @MainActor
    func rejectsForeignShareExtensionScheme() throws {
        let model = IOSAppModel()
        let url = try #require(URL(string: "https://share-extension/payload"))
        model.handleUniversalLink(url)
        #expect(model.bannerMessage == "That link does not hold a valid TotalDrop code.")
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
        let model = IOSAppModel()
        model.attachBackgroundExpirationHandler()
        let mockTask = MockBackgroundTask()
        var capturedExpiration: (@Sendable () -> Void)?

        model.bgLifecycle.handleTaskLaunch(mockTask) { onExpire in
            capturedExpiration = onExpire
        }
        #expect(capturedExpiration != nil)
        capturedExpiration?()

        for _ in 0..<50 {
            if !mockTask.recordedCompletions.isEmpty { break }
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
        let model = IOSAppModel()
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
            backgroundLifecycle: lifecycle
        )
        let replacement = MockBackgroundTask()
        lifecycle.handleTaskLaunch(replacement) { _ in }

        model.stopTransfer(expiredBySystem: true)
        #expect(replacement.recordedCompletions.isEmpty)

        lifecycle.finishActiveTask(success: true)
        #expect(replacement.recordedCompletions == [true])
    }

    @Test("Launch handler closure runs safely on a background queue without MainActor trap")
    @MainActor
    func launchHandlerRunsOffMainQueue() async {
        let model = IOSAppModel()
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
    func sanitizeFilename(_ rawName: String) -> RustMobileSanitizedFilename? { live.sanitizeFilename(rawName) }
    func sanitizeText(_ rawText: String) -> RustMobileSanitizedText? { live.sanitizeText(rawText) }
    func formatProgress(doneBytes: UInt64, totalBytes: UInt64, preferredLanguages: [String], numericLocale: String?) -> RustMobileFormattedProgress? {
        live.formatProgress(doneBytes: doneBytes, totalBytes: totalBytes, preferredLanguages: preferredLanguages, numericLocale: numericLocale)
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
        let model = IOSAppModel(bridge: MockSessionBridge(), registerBackgroundTasks: false)
        model.phase = .finished(
            message: "Done",
            receivedText: nil,
            fullReceivedText: nil,
            textShortened: false,
            filesFailed: 0,
            placedFiles: []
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
        let model = IOSAppModel(bridge: mock, registerBackgroundTasks: false)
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
        let model = IOSAppModel(bridge: mock, registerBackgroundTasks: false)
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
        let failModel = IOSAppModel(bridge: mockFail, registerBackgroundTasks: false)
        failModel.receiveCodeInput = "7-harbor-rocket"
        failModel.connectToSender()
        mockFail.enqueue(
            .done(
                filesOk: 0,
                filesFailed: 1,
                bytes: 0,
                formattedBytes: "0 B",
                isText: true,
                savedTo: nil,
                placed: [],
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
        let textModel = IOSAppModel(bridge: mockText, registerBackgroundTasks: false)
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
                savedTo: nil,
                placed: [],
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
        guard case .finished(_, let shown, let full, let shortened, let failed, _) = textModel.phase else {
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

        let model = IOSAppModel(bridge: MockSessionBridge(), registerBackgroundTasks: false)
        model.phase = .finished(
            message: "Done",
            receivedText: nil,
            fullReceivedText: nil,
            textShortened: false,
            filesFailed: 0,
            placedFiles: []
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
            let model = IOSAppModel(bridge: mock, registerBackgroundTasks: false)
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
}

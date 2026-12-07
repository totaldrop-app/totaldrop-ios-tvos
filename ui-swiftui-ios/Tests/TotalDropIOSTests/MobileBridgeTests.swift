// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import TotalDropIOS

@Suite("TotalDropIOS Universal Links & VoiceOver")
struct MobileBridgeTests {
    @Test("Parses Universal Link fragment code")
    func universalLinkFragment() throws {
        let url = try #require(URL(string: "https://totaldrop.app/r#7-harbor-rocket"))
        #expect(IOSAppModel.parseLinkCode(url) == "7-harbor-rocket")
    }

    @Test("Produces VoiceOver comma-paused code string")
    func spokenCode() {
        #expect(IOSAppModel.spokenVoiceOverCode("7-harbor-rocket") == "7, harbor, rocket")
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
        defer { BackgroundTransferLifecycle.activeTaskSlot.resetForTesting() }

        let model = IOSAppModel()
        let mockTask = MockBackgroundTask()
        var capturedExpiration: (@Sendable () -> Void)?

        BackgroundTransferLifecycle.handleTaskLaunch(mockTask) { onExpire in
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
        defer { BackgroundTransferLifecycle.activeTaskSlot.resetForTesting() }

        let model = IOSAppModel()
        let lifecycle = BackgroundTransferLifecycle()
        let mockTask = MockBackgroundTask()
        var capturedExpiration: (@Sendable () -> Void)?

        BackgroundTransferLifecycle.handleTaskLaunch(mockTask) { onExpire in
            capturedExpiration = onExpire
        }
        lifecycle.finishActiveTask(success: true)
        capturedExpiration?()
        try? await Task.sleep(for: .milliseconds(15))

        #expect(mockTask.recordedCompletions == [true])
        #expect(model.phase == .idle)
    }

    @Test("Launching a replacement task completes the superseded task with success=false")
    @MainActor
    func supersededTaskCompletesCleanly() {
        defer { BackgroundTransferLifecycle.activeTaskSlot.resetForTesting() }

        let lifecycle = BackgroundTransferLifecycle()
        let firstTask = MockBackgroundTask()
        let secondTask = MockBackgroundTask()

        BackgroundTransferLifecycle.handleTaskLaunch(firstTask) { _ in }
        BackgroundTransferLifecycle.handleTaskLaunch(secondTask) { _ in }
        #expect(firstTask.recordedCompletions == [false])
        #expect(secondTask.recordedCompletions.isEmpty)

        lifecycle.finishActiveTask(success: true)
        #expect(secondTask.recordedCompletions == [true])
    }
}

// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
import ShareExtension
@testable import TotalDropIOS

@Suite("Share Extension staging")
struct ShareExtensionStagingTests {
    private static let sampleNames: [String] = [
        "report.pdf", "photo.JPG", "notes", ".hidden", "über.txt", "a b.txt",
        "", ".", "..", "trailing.", "trailing ", "colon:name.txt", "q?.txt",
        "star*.png", "pipe|.txt", "quote\".txt", "lt<.txt", "gt>.txt", "back\\slash",
        "slash/name", "nul\u{0000}.txt", "tab\t.txt", "bidi\u{202E}gpj.exe", "lrm\u{200E}.txt",
        "zwj\u{200D}ok.txt", "zws\u{200B}.txt", "CON", "con.txt", "Com1.log", "LPT9 .txt",
        "CONIN$", "conout$.txt", "CLOCK$", "COM\u{00B9}.txt", "com\u{00B2}", "COM\u{00B3}",
        "lpt\u{00B9}.log", "LPT\u{00B2}", "LPT\u{00B3}",
        "CONSOLE.txt", String(repeating: "a", count: 255), String(repeating: "a", count: 256),
    ]

    @Test("Extension filename filter matches the app-side validate_path mirror")
    func filenameFilterParity() {
        for name in Self.sampleNames {
            #expect(
                ShareExtensionManifestStaging.isProtocolSafeFilename(name)
                    == IOSAppModel.isSafeSingleFilename(name),
                "parity mismatch for \(name.debugDescription)"
            )
        }
    }

    @Test("Unsupported names are skipped and every share stages into a unique directory")
    @MainActor
    func stagesIntoUniqueShareDirectories() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-stage-\(UUID().uuidString)", isDirectory: true)
        let sources = root.appendingPathComponent("sources", isDirectory: true)
        let container = root.appendingPathComponent("container", isDirectory: true)
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let good = sources.appendingPathComponent("photo.jpg")
        let bad = sources.appendingPathComponent("what?.txt")
        try Data("one".utf8).write(to: good)
        try Data("two".utf8).write(to: bad)

        let first = ShareExtensionManifestStaging.stageSecurityScopedURLs([good, bad], containerRoot: container)
        #expect(first.names == ["photo.jpg"])
        #expect(first.skipped == 1)

        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        let manifestURL = inbox.appendingPathComponent("manifest.json")
        let firstData = try Data(contentsOf: manifestURL)
        let firstObject = try JSONSerialization.jsonObject(with: firstData)
        let firstManifest = try #require(firstObject as? [String: Any])
        let firstEntries = try #require(firstManifest["entries"] as? [[String: Any]])
        #expect(firstEntries.count == 1)
        let firstPath = try #require(firstEntries.first?["stagedPath"] as? String)
        #expect(firstPath.contains("/SharedInbox/\(ShareExtensionManifestStaging.shareDirectoryPrefix)"))

        let second = ShareExtensionManifestStaging.stageSecurityScopedURLs([good], containerRoot: container)
        #expect(second.names == ["photo.jpg"])
        let secondData = try Data(contentsOf: manifestURL)
        let secondObject = try JSONSerialization.jsonObject(with: secondData)
        let secondManifest = try #require(secondObject as? [String: Any])
        let secondPath = try #require((secondManifest["entries"] as? [[String: Any]])?.first?["stagedPath"] as? String)
        // A second share must not overwrite the bytes staged by the first one.
        #expect(secondPath != firstPath)
        #expect(fm.fileExists(atPath: firstPath))
        #expect(fm.fileExists(atPath: secondPath))

        let shareDirs = try fm.contentsOfDirectory(atPath: inbox.path)
            .filter { $0.hasPrefix(ShareExtensionManifestStaging.shareDirectoryPrefix) }
        #expect(shareDirs.count == 2)
    }

    @Test("A share with no accepted items leaves no staging directory behind")
    @MainActor
    func emptyShareRemovesItsDirectory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-stage-empty-\(UUID().uuidString)", isDirectory: true)
        let sources = root.appendingPathComponent("sources", isDirectory: true)
        let container = root.appendingPathComponent("container", isDirectory: true)
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let bad = sources.appendingPathComponent("CON.txt")
        let good = sources.appendingPathComponent("keep.txt")
        try Data("x".utf8).write(to: bad)
        try Data("keep".utf8).write(to: good)

        let prior = ShareExtensionManifestStaging.stageSecurityScopedURLs([good], containerRoot: container)
        #expect(prior.names == ["keep.txt"])
        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        let manifestURL = inbox.appendingPathComponent("manifest.json")
        let priorManifest = try Data(contentsOf: manifestURL)
        let priorDirs = try fm.contentsOfDirectory(atPath: inbox.path)
            .filter { $0.hasPrefix(ShareExtensionManifestStaging.shareDirectoryPrefix) }
        #expect(priorDirs.count == 1)
        let priorDir = inbox.appendingPathComponent(priorDirs[0], isDirectory: true)
        let priorFile = priorDir.appendingPathComponent("0/keep.txt")
        let expiredDate = Date(timeIntervalSinceNow: -3600)
        try fm.setAttributes([.modificationDate: expiredDate], ofItemAtPath: priorDir.path)

        let result = ShareExtensionManifestStaging.stageSecurityScopedURLs([bad], containerRoot: container)
        #expect(result.names.isEmpty)
        #expect(result.skipped == 1)

        let shareDirs = try fm.contentsOfDirectory(atPath: inbox.path)
            .filter { $0.hasPrefix(ShareExtensionManifestStaging.shareDirectoryPrefix) }
        #expect(shareDirs == priorDirs)
        #expect(fm.fileExists(atPath: priorFile.path))
        #expect(try Data(contentsOf: manifestURL) == priorManifest)
    }

    @Test("Skipped plural banner replaces {count} in singular and multi-placeholder branches")
    func skippedBannerReplacesCountPlaceholders() {
        let frenchICU = "{count, plural, one{{count} élément partagé n'a pas pu être lu et a été ignoré.} other{{count} éléments partagés n'ont pas pu être lus ({count} ignorés).}}"
        let copy = ShareExtensionCopy(rawSkippedICU: frenchICU)
        #expect(copy.skippedBanner(for: 1) == "1 élément partagé n'a pas pu être lu et a été ignoré.")
        #expect(!copy.skippedBanner(for: 1).contains("{count}"))
        #expect(copy.skippedBanner(for: 3) == "3 éléments partagés n'ont pas pu être lus (3 ignorés).")

        let explicit = ShareExtensionCopy(skippedSingle: "{count} item left out.")
        #expect(explicit.skippedBanner(for: 1) == "1 item left out.")
    }

    @Test("cleanupBatch preserves an unread manifest when batchID is nil or targets another batch")
    @MainActor
    func cleanupBatchPreservesUnreadManifest() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-cleanup-\(UUID().uuidString)", isDirectory: true)
        let sources = root.appendingPathComponent("sources", isDirectory: true)
        let container = root.appendingPathComponent("container", isDirectory: true)
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let firstFile = sources.appendingPathComponent("first.txt")
        let secondFile = sources.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: firstFile)
        try Data("second".utf8).write(to: secondFile)

        let first = ShareExtensionManifestStaging.stageFiles([firstFile], containerRoot: container)
        let firstBatch = try #require(first.batchID)
        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        let manifestURL = inbox.appendingPathComponent("manifest.json")
        let firstManifest = try Data(contentsOf: manifestURL)

        // Cancelling before staging (batchID == nil) must keep the earlier unread share.
        ShareExtensionManifestStaging.cleanupBatch(batchID: nil, containerRoot: container)
        #expect(try Data(contentsOf: manifestURL) == firstManifest)
        #expect(fm.fileExists(atPath: inbox.appendingPathComponent(firstBatch).path))

        // Cancelling a different batch removes only that batch directory and preserves the manifest.
        let second = ShareExtensionManifestStaging.stageFiles([secondFile], containerRoot: container)
        let secondBatch = try #require(second.batchID)
        let secondManifest = try Data(contentsOf: manifestURL)
        ShareExtensionManifestStaging.cleanupBatch(batchID: firstBatch, containerRoot: container)
        #expect(!fm.fileExists(atPath: inbox.appendingPathComponent(firstBatch).path))
        #expect(try Data(contentsOf: manifestURL) == secondManifest)
        #expect(fm.fileExists(atPath: inbox.appendingPathComponent(secondBatch).path))

        // Cancelling the batch referenced by manifest.json removes both the directory and manifest.
        ShareExtensionManifestStaging.cleanupBatch(batchID: secondBatch, containerRoot: container)
        #expect(!fm.fileExists(atPath: inbox.appendingPathComponent(secondBatch).path))
        #expect(!fm.fileExists(atPath: manifestURL.path))
    }
}

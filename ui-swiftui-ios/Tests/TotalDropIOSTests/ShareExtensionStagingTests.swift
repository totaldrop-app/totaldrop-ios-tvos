// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
import UniformTypeIdentifiers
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

        let romanianICU = "{count, plural, =1{Un element omis.} few{{count} elemente omise.} other{{count} de elemente omise.}}"
        let roCopy = ShareExtensionCopy(rawSkippedICU: romanianICU, locale: Locale(identifier: "ro_RO"))
        #expect(roCopy.skippedBanner(for: 2) == "2 elemente omise.")
        #expect(roCopy.skippedBanner(for: 20) == "20 de elemente omise.")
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

    @Test("copyFileURLAttachment preserves filename and full bytes for .pdf and .txt file URLs and rejects invalid items")
    @MainActor
    func copyFileURLAttachmentPreservesPDFAndText() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-itemprov-\(UUID().uuidString)", isDirectory: true)
        let sources = root.appendingPathComponent("sources", isDirectory: true)
        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let pdfPayload = Data(repeating: 0x25, count: 5_000)
        let txtPayload = Data(repeating: 0x41, count: 5_000)
        let pdfURL = sources.appendingPathComponent("quarterly-report.pdf")
        let txtURL = sources.appendingPathComponent("long-notes.txt")
        let unsafeURL = sources.appendingPathComponent("CON.pdf")
        let linkURL = sources.appendingPathComponent("link.pdf")
        let subDir = sources.appendingPathComponent("folder", isDirectory: true)
        try pdfPayload.write(to: pdfURL)
        try txtPayload.write(to: txtURL)
        try Data("unsafe".utf8).write(to: unsafeURL)
        try fm.createSymbolicLink(at: linkURL, withDestinationURL: pdfURL)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)

        let pdfProvider = try #require(NSItemProvider(contentsOf: pdfURL))
        let copiedPDFOutcome = await ShareExtensionManifestStaging.copyFileURLAttachment(from: pdfProvider, into: scratch)
        guard case .file(let copiedPDF) = copiedPDFOutcome else {
            Issue.record("Expected pdf to stage as .file, got \(String(describing: copiedPDFOutcome))")
            return
        }
        #expect(copiedPDF.lastPathComponent == "quarterly-report.pdf")
        #expect(try Data(contentsOf: copiedPDF) == pdfPayload)

        let txtProvider = try #require(NSItemProvider(contentsOf: txtURL))
        let copiedTXTOutcome = await ShareExtensionManifestStaging.copyFileURLAttachment(from: txtProvider, into: scratch)
        guard case .file(let copiedTXT) = copiedTXTOutcome else {
            Issue.record("Expected txt to stage as .file, got \(String(describing: copiedTXTOutcome))")
            return
        }
        #expect(copiedTXT.lastPathComponent == "long-notes.txt")
        #expect(try Data(contentsOf: copiedTXT) == txtPayload)

        // Duplicate filename check must reject before copying a second copy (and stop media fallback).
        #expect(
            await ShareExtensionManifestStaging.copyFileURLAttachment(
                from: pdfProvider,
                into: scratch,
                existingNames: ["quarterly-report.pdf"]
            ) == .rejected
        )

        let unsafeProvider = try #require(NSItemProvider(contentsOf: unsafeURL))
        let copiedUnsafeOutcome = await ShareExtensionManifestStaging.copyFileURLAttachment(from: unsafeProvider, into: scratch)
        guard case .file(let copiedUnsafe) = copiedUnsafeOutcome else {
            Issue.record("Expected unsafe filename to be renamed to shared.bin, got \(String(describing: copiedUnsafeOutcome))")
            return
        }
        #expect(copiedUnsafe.lastPathComponent == "shared.bin")

        if let linkProvider = NSItemProvider(contentsOf: linkURL) {
            #expect(await ShareExtensionManifestStaging.copyFileURLAttachment(from: linkProvider, into: scratch) == .rejected)
        }
        if let dirProvider = NSItemProvider(contentsOf: subDir) {
            #expect(await ShareExtensionManifestStaging.copyFileURLAttachment(from: dirProvider, into: scratch) == .rejected)
        }
        let webURL = try #require(URL(string: "https://example.com/file.pdf"))
        let webProvider = NSItemProvider(object: webURL as NSURL)
        #expect(await ShareExtensionManifestStaging.copyFileURLAttachment(from: webProvider, into: scratch) == nil)
    }

    @Test("copyPlainTextFileAttachment stages large plain-text items directly on disk without dropping them")
    @MainActor
    func copyPlainTextFileAttachmentStagesLargeText() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-bigtext-\(UUID().uuidString)", isDirectory: true)
        let sources = root.appendingPathComponent("sources", isDirectory: true)
        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let largePayload = Data(repeating: 0x61, count: 1_200_000)
        let largeURL = sources.appendingPathComponent("large.txt")
        let emptyURL = sources.appendingPathComponent("empty.txt")
        try largePayload.write(to: largeURL)
        try Data().write(to: emptyURL)

        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.plainText.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(largeURL, false, nil)
            return nil
        }

        let outcome = await ShareExtensionManifestStaging.copyPlainTextFileAttachment(
            from: provider,
            into: scratch,
            existingNames: ["shared-text.txt"]
        )
        guard case .file(let stagedURL) = outcome else {
            Issue.record("Expected large plain text to stage as .file, got \(String(describing: outcome))")
            return
        }
        #expect(stagedURL.lastPathComponent == "shared-text-2.txt")
        #expect(try Data(contentsOf: stagedURL) == largePayload)

        let emptyProvider = NSItemProvider()
        emptyProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.plainText.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(emptyURL, false, nil)
            return nil
        }
        #expect(
            await ShareExtensionManifestStaging.copyPlainTextFileAttachment(
                from: emptyProvider,
                into: scratch
            ) == .rejected
        )
    }

    @Test("stageFiles omits collisionKey for Greek final sigma compatibility and supports deferred commit")
    @MainActor
    func omitsCollisionKeyAndDefersManifestCommit() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-defer-\(UUID().uuidString)", isDirectory: true)
        let sources = root.appendingPathComponent("sources", isDirectory: true)
        let container = root.appendingPathComponent("container", isDirectory: true)
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let priorFile = sources.appendingPathComponent("prior.txt")
        let greekFile = sources.appendingPathComponent("ΟΔΟΣ 2.pdf")
        let okFile = sources.appendingPathComponent("ok.txt")
        try Data("prior".utf8).write(to: priorFile)
        try Data("greek".utf8).write(to: greekFile)
        try Data("ok".utf8).write(to: okFile)

        let prior = ShareExtensionManifestStaging.stageFiles([priorFile], containerRoot: container)
        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        let manifestURL = inbox.appendingPathComponent("manifest.json")
        let priorManifest = try Data(contentsOf: manifestURL)
        #expect(prior.manifestURL != nil)

        let deferred = ShareExtensionManifestStaging.stageFiles(
            [greekFile, okFile],
            containerRoot: container,
            moveSources: true,
            writeManifest: false
        )
        let batchID = try #require(deferred.batchID)
        let manifestData = try #require(deferred.manifestData)
        #expect(deferred.manifestURL == nil)
        #expect(deferred.names == ["ΟΔΟΣ 2.pdf", "ok.txt"])
        // Existing unread manifest must stay untouched until commitManifest runs.
        #expect(try Data(contentsOf: manifestURL) == priorManifest)

        let parsedObj = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        let entries = try #require(parsedObj?["entries"] as? [[String: Any]])
        #expect(entries.count == 2)
        for entry in entries {
            #expect(entry["collisionKey"] == nil)
        }

        // Committing writes the new manifest atomically and rejects non-share batch IDs.
        #expect(
            ShareExtensionManifestStaging.commitManifest(
                data: manifestData,
                batchID: ".ingested-other",
                containerRoot: container
            ) == nil
        )
        let committedURL = try #require(
            ShareExtensionManifestStaging.commitManifest(data: manifestData, batchID: batchID, containerRoot: container)
        )
        #expect(committedURL == manifestURL)
        #expect(try Data(contentsOf: manifestURL) == manifestData)
    }

    @Test("refreshPreviewLease keeps unconfirmed preview batches alive across stale sweeps")
    @MainActor
    func previewLeaseProtectsUnconfirmedBatchFromStaleSweep() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-lease-\(UUID().uuidString)", isDirectory: true)
        let sources = root.appendingPathComponent("sources", isDirectory: true)
        let container = root.appendingPathComponent("container", isDirectory: true)
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fileA = sources.appendingPathComponent("live-preview.txt")
        let fileB = sources.appendingPathComponent("abandoned-preview.txt")
        try Data("live".utf8).write(to: fileA)
        try Data("stale".utf8).write(to: fileB)

        let live = ShareExtensionManifestStaging.stageFiles([fileA], containerRoot: container, writeManifest: false)
        let abandoned = ShareExtensionManifestStaging.stageFiles([fileB], containerRoot: container, writeManifest: false)
        let liveID = try #require(live.batchID)
        let abandonedID = try #require(abandoned.batchID)

        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        let liveDir = inbox.appendingPathComponent(liveID, isDirectory: true)
        let abandonedDir = inbox.appendingPathComponent(abandonedID, isDirectory: true)

        let now = Date()
        let elevenMinutesAgo = now.addingTimeInterval(-11 * 60)
        try fm.setAttributes([.modificationDate: elevenMinutesAgo], ofItemAtPath: liveDir.path)
        try fm.setAttributes([.modificationDate: elevenMinutesAgo], ofItemAtPath: abandonedDir.path)

        // Refresh lease on the live preview batch only.
        ShareExtensionManifestStaging.refreshPreviewLease(
            batchID: liveID,
            containerRoot: container,
            now: now.addingTimeInterval(-60),
            fileManager: fm
        )

        ShareExtensionManifestStaging.removeStaleShareDirectories(in: inbox, now: now, fileManager: fm)
        #expect(fm.fileExists(atPath: liveDir.path))
        #expect(!fm.fileExists(atPath: abandonedDir.path))

        // Host-app sweep also preserves a leased preview batch and removes an expired unreferenced batch.
        let expiredByHostDir = inbox.appendingPathComponent("share-HOST-EXPIRED", isDirectory: true)
        try fm.createDirectory(at: expiredByHostDir, withIntermediateDirectories: true)
        try fm.setAttributes([.modificationDate: elevenMinutesAgo], ofItemAtPath: expiredByHostDir.path)
        IOSAppModel.removeStaleShareDirectories(in: inbox, now: now, fileManager: fm)
        #expect(fm.fileExists(atPath: liveDir.path))
        #expect(!fm.fileExists(atPath: expiredByHostDir.path))
    }

    @Test("copyPlainTextFileAttachment returns nil for bplist00 archives from NSItemProvider(item:typeIdentifier:)")
    @MainActor
    func copyPlainTextFileAttachmentSkipsBinaryPlistArchive() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("td-bplist-\(UUID().uuidString)", isDirectory: true)
        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        #if canImport(Darwin)
        let provider = NSItemProvider(
            item: "hello" as NSString,
            typeIdentifier: UTType.plainText.identifier
        )
        #else
        let archiveURL = root.appendingPathComponent("archive.txt")
        let archive = try PropertyListSerialization.data(
            fromPropertyList: ["text": "hello"],
            format: .binary,
            options: 0
        )
        try archive.write(to: archiveURL)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.plainText.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(archiveURL, false, nil)
            return nil
        }
        #endif

        let outcome = await ShareExtensionManifestStaging.copyPlainTextFileAttachment(
            from: provider,
            into: scratch
        )
        #expect(outcome == nil)
    }

    @Test("Rejected file URL (folder or symlink) stops the provider chain before media, text, or generic data fallbacks")
    @MainActor
    func rejectedFileURLDoesNotFallThroughToTextOrData() async {
        // Folder: conforms to fileURL, both file/media loaders return nil -> must reject
        // without invoking copyPlainText, extractText, or copyGenericData.
        var plainTextCalledForFolder = false
        var textCalledForFolder = false
        var dataCalledForFolder = false
        let folderResult = await ShareExtensionManifestStaging.resolveAttachment(
            conformsToFileURL: true,
            copyFileURL: { nil },
            copyMedia: { nil },
            copyPlainText: {
                plainTextCalledForFolder = true
                return .text("file:///Users/example/Documents/Holiday/")
            },
            extractText: {
                textCalledForFolder = true
                return "file:///Users/example/Documents/Holiday/"
            },
            copyGenericData: {
                dataCalledForFolder = true
                return URL(fileURLWithPath: "/tmp/file-url-stub")
            }
        )
        #expect(folderResult == .rejected)
        #expect(!plainTextCalledForFolder)
        #expect(!textCalledForFolder)
        #expect(!dataCalledForFolder)

        // Symlink PDF: copyFileURL rejects it -> must NOT fall through to copyMedia.
        var mediaCalledForSymlink = false
        let symlinkResult = await ShareExtensionManifestStaging.resolveAttachment(
            conformsToFileURL: true,
            copyFileURL: { .rejected },
            copyMedia: {
                mediaCalledForSymlink = true
                return URL(fileURLWithPath: "/tmp/materialized-symlink.pdf")
            },
            extractText: { "should-not-run" },
            copyGenericData: { nil }
        )
        #expect(symlinkResult == .rejected)
        #expect(!mediaCalledForSymlink)

        // Regular file: returns staged file immediately without hitting fallbacks.
        let pdfURL = URL(fileURLWithPath: "/tmp/report.pdf")
        var mediaCalledForPDF = false
        let pdfResult = await ShareExtensionManifestStaging.resolveAttachment(
            conformsToFileURL: true,
            copyFileURL: { .file(pdfURL) },
            copyMedia: {
                mediaCalledForPDF = true
                return nil
            },
            extractText: { "should-not-run" },
            copyGenericData: { nil }
        )
        #expect(pdfResult == .file(pdfURL))
        #expect(!mediaCalledForPDF)

        // Web link: does not conform to fileURL -> falls through to text loader.
        let linkResult = await ShareExtensionManifestStaging.resolveAttachment(
            conformsToFileURL: false,
            copyFileURL: { nil },
            copyMedia: { nil },
            copyPlainText: { nil },
            extractText: { "https://totaldrop.app" },
            copyGenericData: { nil }
        )
        #expect(linkResult == .text("https://totaldrop.app"))

        // Generic non-fileURL data: reaches copyGenericData when text returns nil.
        let blobURL = URL(fileURLWithPath: "/tmp/shared.bin")
        let dataResult = await ShareExtensionManifestStaging.resolveAttachment(
            conformsToFileURL: false,
            copyFileURL: { nil },
            copyMedia: { nil },
            copyPlainText: { nil },
            extractText: { nil },
            copyGenericData: { blobURL }
        )
        #expect(dataResult == .file(blobURL))
    }
}

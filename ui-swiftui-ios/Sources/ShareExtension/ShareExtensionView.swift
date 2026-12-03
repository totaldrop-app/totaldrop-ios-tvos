// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Localized copy injected into `ShareExtensionView` from the extension bundle
/// (`Localizable.xcstrings`) or host configuration.
public struct ShareExtensionCopy: Equatable, Sendable {
    public let title: String
    public let createCodeButton: String
    public let cancelButton: String
    public let skippedSingle: String
    public let skippedMultipleFormat: String
    public let loadingMessage: String

    public init(
        title: String = NSLocalizedString("desktopSendWith", comment: "Share extension title"),
        createCodeButton: String = NSLocalizedString("sendCreateCode", comment: "Create code button"),
        cancelButton: String = NSLocalizedString("cancel", comment: "Cancel button"),
        skippedSingle: String = "One shared item could not be read and was left out.",
        skippedMultipleFormat: String = "%d shared items could not be read and were left out.",
        loadingMessage: String = NSLocalizedString("sendPreparing", comment: "Preparing files")
    ) {
        self.title = title == "desktopSendWith" ? "Send with TotalDrop" : title
        self.createCodeButton = createCodeButton == "sendCreateCode" ? "Create code" : createCodeButton
        self.cancelButton = cancelButton == "cancel" ? "Cancel" : cancelButton
        self.skippedSingle = skippedSingle
        self.skippedMultipleFormat = skippedMultipleFormat
        self.loadingMessage = loadingMessage == "sendPreparing" ? "Preparing your files…" : loadingMessage
    }

    public func skippedBanner(for count: Int) -> String {
        if count <= 1 {
            return skippedSingle
        }
        return String(format: skippedMultipleFormat, count)
    }
}

/// iOS Share Extension view staging security-scoped `NSItemProvider` attachments
/// into the `group.app.totaldrop.ios` shared container manifest.
public struct ShareExtensionView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    public let stagedItemNames: [String]
    public let skippedCount: Int
    public let isLoading: Bool
    public let copy: ShareExtensionCopy
    public let onConfirm: @MainActor () -> Void
    public let onCancel: @MainActor () -> Void

    public init(
        stagedItemNames: [String],
        skippedCount: Int,
        isLoading: Bool = false,
        copy: ShareExtensionCopy = ShareExtensionCopy(),
        onConfirm: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        self.stagedItemNames = stagedItemNames
        self.skippedCount = skippedCount
        self.isLoading = isLoading
        self.copy = copy
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    private var minTapHeight: CGFloat {
        dynamicTypeSize >= .accessibility3 ? 68 : (dynamicTypeSize.isAccessibilitySize ? 56 : 44)
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(copy.title)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)

                    if isLoading {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(copy.loadingMessage)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }

                    if skippedCount > 0 {
                        Text(copy.skippedBanner(for: skippedCount))
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ForEach(stagedItemNames, id: \.self) { name in
                        HStack {
                            Image(systemName: "doc.fill")
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                            Text(name)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }

                    Button(action: onConfirm) {
                        Text(copy.createCodeButton)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: minTapHeight)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isLoading || stagedItemNames.isEmpty)

                    Button(role: .cancel, action: onCancel) {
                        Text(copy.cancelButton)
                            .frame(maxWidth: .infinity, minHeight: minTapHeight)
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
            }
        }
    }
}

/// Result returned after staging shared attachments into `group.app.totaldrop.ios/SharedInbox`.
public struct ShareStagingResult: Equatable, Sendable {
    public let names: [String]
    public let skipped: Int
    public let totalBytes: UInt64
    public let manifestURL: URL?

    public init(names: [String], skipped: Int, totalBytes: UInt64, manifestURL: URL?) {
        self.names = names
        self.skipped = skipped
        self.totalBytes = totalBytes
        self.manifestURL = manifestURL
    }
}

/// Helper that stages security-scoped `URL`s and shared text into
/// `group.app.totaldrop.ios/SharedInbox` and writes a strict `manifest.json`
/// validated by Rust `parse_ios_share_manifest_json` (`totaldrop-apple-mobile-bridge`).
public enum ShareExtensionManifestStaging {
    public static let appGroupID = "group.app.totaldrop.ios"
    public static let inboxDirectoryName = "SharedInbox"
    public static let manifestFileName = "manifest.json"
    public static let handoffURLString = "totaldrop://share-extension"
    private static let protocolChunkSize: UInt64 = 1_048_576
    private static let maxStagedEntries = 100_000

    /// Removes any stale staged files and manifest from `SharedInbox`.
    public static func cleanupInbox(containerRoot: URL) {
        let inbox = containerRoot.appendingPathComponent(inboxDirectoryName, isDirectory: true)
        try? FileManager.default.removeItem(at: inbox)
    }

    /// Computes TotalDrop protocol chunk count matching `totaldrop_proto::chunk_count`.
    public static func protocolChunkCount(byteSize: UInt64) -> UInt64 {
        if byteSize == 0 {
            return 1
        }
        return ((byteSize - 1) / protocolChunkSize) + 1
    }

    /// Validates whether a single filename segment is safe to stage into `SharedInbox`.
    private static func isSafeSingleFilename(_ name: String) -> Bool {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.contains("\\"),
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            return false
        }
        return name.utf8.count <= 255
    }

    /// Stages security-scoped file URLs into a fresh `SharedInbox` and atomically writes
    /// `manifest.json` matching every invariant checked by Rust `handoff.rs`.
    public static func stageSecurityScopedURLs(
        _ urls: [URL],
        containerRoot: URL
    ) -> (names: [String], skipped: Int) {
        let result = stageFiles(urls, containerRoot: containerRoot)
        return (result.names, result.skipped)
    }

    /// Full staging implementation returning names, skipped count, total bytes, and manifest URL.
    public static func stageFiles(
        _ urls: [URL],
        containerRoot: URL
    ) -> ShareStagingResult {
        cleanupInbox(containerRoot: containerRoot)
        let inbox = containerRoot.appendingPathComponent(inboxDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)

        var entries: [[String: Any]] = []
        var skippedRecords: [[String: String]] = []
        var acceptedNames: [String] = []
        var seenCollisionKeys = Set<String>()
        var totalBytes: UInt64 = 0

        for (index, url) in urls.enumerated() {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let rawName = url.lastPathComponent
            let safeName = rawName.precomposedStringWithCanonicalMapping
            if entries.count >= maxStagedEntries {
                skippedRecords.append([
                    "originalName": rawName,
                    "reason": "entryLimitReached",
                ])
                continue
            }
            guard isSafeSingleFilename(safeName) else {
                skippedRecords.append([
                    "originalName": rawName,
                    "reason": "unsafeName",
                ])
                continue
            }
            let collisionKey = safeName.lowercased()
            guard !seenCollisionKeys.contains(collisionKey) else {
                skippedRecords.append([
                    "originalName": rawName,
                    "reason": "duplicateNameCollision",
                ])
                continue
            }

            let slotDir = inbox.appendingPathComponent("\(index)", isDirectory: true)
            let dest = slotDir.appendingPathComponent(safeName)
            do {
                try FileManager.default.createDirectory(at: slotDir, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: url, to: dest)
                let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let chunks = protocolChunkCount(byteSize: size)
                seenCollisionKeys.insert(collisionKey)
                acceptedNames.append(safeName)
                totalBytes = totalBytes > UInt64.max - size ? UInt64.max : totalBytes + size
                entries.append([
                    "stagedPath": dest.path,
                    "safeName": safeName,
                    "collisionKey": collisionKey,
                    "byteSize": size,
                    "chunks": chunks,
                ])
            } catch {
                skippedRecords.append([
                    "originalName": rawName,
                    "reason": "securityScopeDenied",
                ])
            }
        }

        let manifest: [String: Any] = [
            "appGroup": appGroupID,
            "rejectedBusy": false,
            "totalBytes": totalBytes,
            "skippedCount": skippedRecords.count,
            "entries": entries,
            "skipped": skippedRecords,
        ]
        var manifestURL: URL?
        if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]) {
            let target = inbox.appendingPathComponent(manifestFileName)
            if (try? data.write(to: target, options: [.atomic])) != nil {
                manifestURL = target
            }
        }
        return ShareStagingResult(
            names: acceptedNames,
            skipped: skippedRecords.count,
            totalBytes: totalBytes,
            manifestURL: manifestURL
        )
    }

    /// Stages shared plain text or URL text as a UTF-8 file inside `SharedInbox`.
    public static func stageSharedText(
        _ text: String,
        filename: String = "shared-text.txt",
        containerRoot: URL
    ) -> ShareStagingResult {
        guard !text.isEmpty else {
            return ShareStagingResult(names: [], skipped: 1, totalBytes: 0, manifestURL: nil)
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TotalDropShareText-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let safeFile = isSafeSingleFilename(filename) ? filename : "shared-text.txt"
        let tempFile = tempDir.appendingPathComponent(safeFile)
        do {
            try Data(text.utf8).write(to: tempFile, options: [.atomic])
            return stageFiles([tempFile], containerRoot: containerRoot)
        } catch {
            return ShareStagingResult(names: [], skipped: 1, totalBytes: 0, manifestURL: nil)
        }
    }
}

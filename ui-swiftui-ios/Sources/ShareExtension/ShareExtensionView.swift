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
    public let stagingFailedMessage: String
    public let openAppManuallyMessage: String

    private let skippedMultipleTemplate: String?
    private let skippedPluralBranches: [String: String]
    private let hasExplicitMultipleOverride: Bool
    private let localeIdentifier: String

    public init(
        title: String = NSLocalizedString("desktopSendWith", comment: "Share extension title"),
        createCodeButton: String = NSLocalizedString("sendCreateCode", comment: "Create code button"),
        cancelButton: String = NSLocalizedString("cancel", comment: "Cancel button"),
        skippedSingle: String? = nil,
        skippedMultipleFormat: String? = nil,
        loadingMessage: String = NSLocalizedString("sendPreparing", comment: "Preparing files"),
        stagingFailedMessage: String = NSLocalizedString("sendAddFailed", comment: "Staging failed"),
        openAppManuallyMessage: String = NSLocalizedString("shareOpenAppManually", comment: "Open TotalDrop manually"),
        rawSkippedICU: String? = nil,
        locale: Locale = .current
    ) {
        let localizedSkipped = Self.parseSkippedPlural(
            rawSkippedICU ?? NSLocalizedString("shareSkipped", comment: "Skipped shared items")
        )
        self.title = title == "desktopSendWith" ? "Send with TotalDrop" : title
        self.createCodeButton = createCodeButton == "sendCreateCode" ? "Create code" : createCodeButton
        self.cancelButton = cancelButton == "cancel" ? "Cancel" : cancelButton
        self.skippedSingle = skippedSingle
            ?? localizedSkipped?.single
            ?? "One shared item could not be read and was left out."
        self.skippedMultipleFormat = skippedMultipleFormat
            ?? localizedSkipped?.multipleFormat
            ?? "%d shared items could not be read and were left out."
        self.skippedMultipleTemplate = skippedMultipleFormat == nil ? localizedSkipped?.multipleTemplate : nil
        self.skippedPluralBranches = skippedMultipleFormat == nil ? (localizedSkipped?.branches ?? [:]) : [:]
        self.hasExplicitMultipleOverride = skippedMultipleFormat != nil
        self.localeIdentifier = locale.identifier
        self.loadingMessage = loadingMessage == "sendPreparing" ? "Preparing your files…" : loadingMessage
        self.stagingFailedMessage = stagingFailedMessage == "sendAddFailed"
            ? "The files could not be added. Try again."
            : stagingFailedMessage
        self.openAppManuallyMessage = openAppManuallyMessage == "shareOpenAppManually"
            ? "Open TotalDrop to continue sending your shared items."
            : openAppManuallyMessage
    }

    public func skippedBanner(for count: Int) -> String {
        if count <= 1 {
            return skippedSingle.replacingOccurrences(of: "{count}", with: String(max(count, 1)))
        }
        if !hasExplicitMultipleOverride,
           let branch = Self.selectPluralTemplate(
               count: count,
               localeIdentifier: localeIdentifier,
               branches: skippedPluralBranches
           )
        {
            return branch.replacingOccurrences(of: "{count}", with: String(count))
        }
        if let template = skippedMultipleTemplate {
            return template.replacingOccurrences(of: "{count}", with: String(count))
        }
        return String(format: skippedMultipleFormat, count)
    }

    private static func selectPluralTemplate(
        count: Int,
        localeIdentifier: String,
        branches: [String: String]
    ) -> String? {
        if let exact = branches["=\(count)"] {
            return exact
        }
        let category = pluralCategory(for: count, localeIdentifier: localeIdentifier)
        return branches[category] ?? branches["other"]
    }

    private static func pluralCategory(for n: Int, localeIdentifier: String) -> String {
        let lang = localeIdentifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased() ?? "en"
        let mod10 = n % 10
        let mod100 = n % 100
        switch lang {
        case "ar":
            if n == 0 { return "zero" }
            if n == 1 { return "one" }
            if n == 2 { return "two" }
            if (3...10).contains(mod100) { return "few" }
            if (11...99).contains(mod100) { return "many" }
            return "other"
        case "cs", "sk":
            if n == 1 { return "one" }
            if (2...4).contains(n) { return "few" }
            return "other"
        case "pl":
            if n == 1 { return "one" }
            if (2...4).contains(mod10) && !(12...14).contains(mod100) { return "few" }
            return "many"
        case "ru", "uk", "hr", "sr", "bs":
            if mod10 == 1 && mod100 != 11 { return "one" }
            if (2...4).contains(mod10) && !(12...14).contains(mod100) { return "few" }
            return "many"
        case "he", "iw":
            if n == 1 { return "one" }
            if n == 2 { return "two" }
            if n > 10 && mod10 == 0 { return "many" }
            return "other"
        case "ja", "ko", "zh", "vi", "th", "id", "ms":
            return "other"
        default:
            return n == 1 ? "one" : "other"
        }
    }

    private static func parseSkippedPlural(
        _ raw: String
    ) -> (single: String, multipleFormat: String, multipleTemplate: String, branches: [String: String])? {
        guard raw != "shareSkipped", raw.contains("plural,") else {
            return nil
        }
        var branches: [String: String] = [:]
        for selector in ["=0", "=1", "=2", "zero", "one", "two", "few", "many", "other"] {
            if let text = extractPluralBranch(selector, in: raw) {
                branches[selector] = text
            }
        }
        let singleRaw = branches["=1"] ?? branches["one"]
        let otherRaw = branches["other"]
        guard let singleRaw, let otherRaw else {
            return nil
        }
        let single = singleRaw.replacingOccurrences(of: "{count}", with: "1")
        let multipleFormat = otherRaw
            .replacingOccurrences(of: "%", with: "%%")
            .replacingOccurrences(of: "{count}", with: "%d")
        return (single: single, multipleFormat: multipleFormat, multipleTemplate: otherRaw, branches: branches)
    }

    private static func extractPluralBranch(_ selector: String, in icu: String) -> String? {
        let token = selector + "{"
        guard let startRange = icu.range(of: token) else {
            return nil
        }
        if !selector.hasPrefix("="), startRange.lowerBound > icu.startIndex {
            let prev = icu[icu.index(before: startRange.lowerBound)]
            if prev.isLetter || prev.isNumber {
                return nil
            }
        }
        var cursor = startRange.upperBound
        var depth = 1
        while cursor < icu.endIndex {
            let ch = icu[cursor]
            if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    return String(icu[startRange.upperBound..<cursor])
                }
            }
            cursor = icu.index(after: cursor)
        }
        return nil
    }
}

/// iOS Share Extension view staging security-scoped `NSItemProvider` attachments
/// into the `group.app.totaldrop.ios` shared container manifest.
public struct ShareExtensionView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    public let stagedItemNames: [String]
    public let skippedCount: Int
    public let isLoading: Bool
    public let statusMessage: String?
    public let copy: ShareExtensionCopy
    public let onConfirm: @MainActor () -> Void
    public let onCancel: @MainActor () -> Void

    public init(
        stagedItemNames: [String],
        skippedCount: Int,
        isLoading: Bool = false,
        statusMessage: String? = nil,
        copy: ShareExtensionCopy = ShareExtensionCopy(),
        onConfirm: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        self.stagedItemNames = stagedItemNames
        self.skippedCount = skippedCount
        self.isLoading = isLoading
        self.statusMessage = statusMessage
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

                    if let statusMessage, !statusMessage.isEmpty {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ForEach(stagedItemNames, id: \.self) { name in
                        HStack {
                            Image(systemName: "doc.fill")
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                            Text(ShareExtensionManifestStaging.sanitizeUntrustedText(name))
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

/// Result returned after staging shared attachments into `group.app.totaldrop.ios/SharedInbox/<batchID>`.
public struct ShareStagingResult: Equatable, Sendable {
    public let names: [String]
    public let skipped: Int
    public let totalBytes: UInt64
    public let manifestURL: URL?
    public let batchID: String?

    public init(
        names: [String],
        skipped: Int,
        totalBytes: UInt64,
        manifestURL: URL?,
        batchID: String? = nil
    ) {
        self.names = names
        self.skipped = skipped
        self.totalBytes = totalBytes
        self.manifestURL = manifestURL
        self.batchID = batchID
    }
}

/// Helper that stages security-scoped `URL`s and shared text into isolated per-batch
/// directories under `group.app.totaldrop.ios/SharedInbox/<batchUUID>/` and writes a strict
/// `manifest.json` validated by Rust `parse_ios_share_manifest_json` (`totaldrop-apple-mobile-bridge`).
public enum ShareExtensionManifestStaging {
    public static let appGroupID = "group.app.totaldrop.ios"
    public static let inboxDirectoryName = "SharedInbox"
    public static let manifestFileName = "manifest.json"
    public static let handoffURLString = "totaldrop://share-extension"
    private static let protocolChunkSize: UInt64 = 1_048_576
    private static let maxStagedEntries = 100_000

    /// Prefix of the unique per-share staging directory under `SharedInbox`.
    public static let shareDirectoryPrefix = "share-"

    /// Staging directories older than this are treated as orphans from an earlier
    /// share whose manifest was replaced before the app consumed it.
    static let staleShareDirectoryAge: TimeInterval = 10 * 60

    private static let windowsReservedNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "CONIN$", "CONOUT$", "CLOCK$",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "COM\u{00B9}", "COM\u{00B2}", "COM\u{00B3}",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
        "LPT\u{00B9}", "LPT\u{00B2}", "LPT\u{00B3}",
    ]

    private static let forbiddenFilenameScalars: Set<Unicode.Scalar> = [
        "/", "\\", "\u{0000}", ":", "<", ">", "\"", "|", "?", "*",
    ]

    private static func isBidiControlScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v == 0x061C
            || v == 0x200E
            || v == 0x200F
            || (0x202A...0x202E).contains(v)
            || (0x2066...0x2069).contains(v)
    }

    private static func isHiddenOrControlScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v == 0x200C || v == 0x200D {
            return false
        }
        if (0xFDD0...0xFDEF).contains(v) || (v & 0xFFFE) == 0xFFFE {
            return true
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator:
            return true
        default:
            return false
        }
    }

    /// Reveals control, Bidi, format, separator, and noncharacter scalars as `<U+XXXX>`
    /// matching `totaldrop_l10n::reveal_controls` before rendering untrusted strings.
    public static func sanitizeUntrustedText(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            if isHiddenOrControlScalar(scalar) {
                let hex = String(scalar.value, radix: 16, uppercase: true)
                let padded = hex.count < 4 ? String(repeating: "0", count: 4 - hex.count) + hex : hex
                out.append("<U+\(padded)>")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Removes only a specific staged batch directory and removes `manifest.json`
    /// only when it references that batch, so cancelling before staging or cancelling
    /// a different batch never deletes an earlier unread share's manifest or `Checkpoints/`.
    public static func cleanupBatch(batchID: String?, containerRoot: URL) {
        guard let batchID, isSafeSingleFilename(batchID) else {
            return
        }
        let fm = FileManager.default
        let inbox = containerRoot.appendingPathComponent(inboxDirectoryName, isDirectory: true)
        if referencedShareDirectories(in: inbox).contains(batchID) {
            let manifestURL = inbox.appendingPathComponent(manifestFileName, isDirectory: false)
            try? fm.removeItem(at: manifestURL)
        }
        let batchDir = inbox.appendingPathComponent(batchID, isDirectory: true)
        try? fm.removeItem(at: batchDir)
    }

    /// Removes the pending `manifest.json` from `SharedInbox` without wiping active sibling
    /// transfer batches or `Checkpoints/`.
    public static func cleanupInbox(containerRoot: URL) {
        let fm = FileManager.default
        let inbox = containerRoot.appendingPathComponent(inboxDirectoryName, isDirectory: true)
        let manifestURL = inbox.appendingPathComponent(manifestFileName, isDirectory: false)
        try? fm.removeItem(at: manifestURL)
    }

    /// Computes TotalDrop protocol chunk count matching `totaldrop_proto::chunk_count`.
    public static func protocolChunkCount(byteSize: UInt64) -> UInt64 {
        if byteSize == 0 {
            return 1
        }
        return ((byteSize - 1) / protocolChunkSize) + 1
    }

    /// Mirrors `IOSAppModel.isSafeSingleFilename` (and `totaldrop_proto::validate_path`).
    public static func isProtocolSafeFilename(_ raw: String) -> Bool {
        isSafeSingleFilename(raw)
    }

    /// Validates whether a single filename segment conforms strictly to `totaldrop_proto::validate_path`.
    public static func isSafeSingleFilename(_ raw: String) -> Bool {
        let seg = raw.precomposedStringWithCanonicalMapping
        guard !seg.isEmpty, seg != ".", seg != "..", seg.utf8.count <= 255 else {
            return false
        }
        if seg.hasSuffix(".") || seg.hasSuffix(" ") {
            return false
        }
        for scalar in seg.unicodeScalars {
            if forbiddenFilenameScalars.contains(scalar)
                || isBidiControlScalar(scalar)
                || isHiddenOrControlScalar(scalar)
            {
                return false
            }
        }
        var trimmedStem = seg.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        while let lastScalar = trimmedStem.unicodeScalars.last, lastScalar.properties.isWhitespace {
            trimmedStem.unicodeScalars.removeLast()
        }
        if windowsReservedNames.contains(trimmedStem.uppercased()) {
            return false
        }
        return true
    }

    /// Returns `share-*` directory names referenced by `manifest.json` so stale
    /// cleanup never deletes files belonging to a retained pending manifest.
    static func referencedShareDirectories(in inbox: URL) -> Set<String> {
        let manifestURL = inbox.appendingPathComponent("manifest.json", isDirectory: false)
        guard let data = try? Data(contentsOf: manifestURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["entries"] as? [[String: Any]]
        else {
            return []
        }
        let inboxPrefix = inbox.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        var kept = Set<String>()
        for entry in entries {
            guard let rawPath = entry["stagedPath"] as? String else { continue }
            let path = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(inboxPrefix),
                  let firstComponent = path.dropFirst(inboxPrefix.count).split(separator: "/", maxSplits: 1).first,
                  firstComponent.hasPrefix(shareDirectoryPrefix)
            else {
                continue
            }
            kept.insert(String(firstComponent))
        }
        return kept
    }

    /// Removes `share-*` directories left by earlier shares whose manifest was
    /// overwritten before the app ingested it. Recent directories and any
    /// directories referenced by the retained `manifest.json` are kept so a
    /// pending or concurrent app-side ingestion is never disturbed.
    static func removeStaleShareDirectories(
        in inbox: URL,
        keeping retainedDirectories: Set<String> = [],
        now: Date = Date(),
        fileManager fm: FileManager = .default
    ) {
        guard let names = try? fm.contentsOfDirectory(atPath: inbox.path) else { return }
        for name in names where name.hasPrefix(shareDirectoryPrefix) && !retainedDirectories.contains(name) {
            let dir = inbox.appendingPathComponent(name, isDirectory: true)
            guard let attrs = try? fm.attributesOfItem(atPath: dir.path),
                  (attrs[.type] as? FileAttributeType) == .typeDirectory,
                  let modified = attrs[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > staleShareDirectoryAge
            else {
                continue
            }
            try? fm.removeItem(at: dir)
        }
    }

    /// Stages security-scoped file URLs into an isolated `SharedInbox/share-<UUID>/` batch and
    /// atomically writes `manifest.json` matching every invariant checked by Rust `handoff.rs`.
    public static func stageSecurityScopedURLs(
        _ urls: [URL],
        containerRoot: URL
    ) -> (names: [String], skipped: Int) {
        let result = stageFiles(urls, containerRoot: containerRoot)
        return (result.names, result.skipped)
    }

    /// Full staging implementation returning names, skipped count, total bytes, manifest URL,
    /// and isolated `batchID`.
    public static func stageFiles(
        _ urls: [URL],
        containerRoot: URL,
        moveSources: Bool = false
    ) -> ShareStagingResult {
        let fm = FileManager.default
        let inbox = containerRoot.appendingPathComponent(inboxDirectoryName, isDirectory: true)
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let batchID = "\(shareDirectoryPrefix)\(UUID().uuidString)"
        let batchDir = inbox.appendingPathComponent(batchID, isDirectory: true)
        try? fm.createDirectory(at: batchDir, withIntermediateDirectories: true)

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

            // Reject symlinks and non-regular files before copying into the App Group container.
            guard let sourceAttrs = try? fm.attributesOfItem(atPath: url.path),
                  (sourceAttrs[.type] as? FileAttributeType) == .typeRegular
            else {
                skippedRecords.append([
                    "originalName": rawName,
                    "reason": "unsafeName",
                ])
                continue
            }

            let slotDir = batchDir.appendingPathComponent("\(index)", isDirectory: true)
            let dest = slotDir.appendingPathComponent(safeName)
            do {
                try fm.createDirectory(at: slotDir, withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                if moveSources {
                    do {
                        try fm.moveItem(at: url, to: dest)
                    } catch {
                        try fm.copyItem(at: url, to: dest)
                    }
                } else {
                    try fm.copyItem(at: url, to: dest)
                }
                let attrs = try fm.attributesOfItem(atPath: dest.path)
                guard (attrs[.type] as? FileAttributeType) == .typeRegular else {
                    try? fm.removeItem(at: slotDir)
                    skippedRecords.append([
                        "originalName": rawName,
                        "reason": "unsafeName",
                    ])
                    continue
                }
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
                try? fm.removeItem(at: slotDir)
                skippedRecords.append([
                    "originalName": rawName,
                    "reason": "securityScopeDenied",
                ])
            }
        }

        if entries.isEmpty {
            try? fm.removeItem(at: batchDir)
            return ShareStagingResult(
                names: acceptedNames,
                skipped: skippedRecords.count,
                totalBytes: totalBytes,
                manifestURL: nil,
                batchID: nil
            )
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
                var kept = referencedShareDirectories(in: inbox)
                kept.insert(batchID)
                removeStaleShareDirectories(in: inbox, keeping: kept, fileManager: fm)
            } else {
                try? fm.removeItem(at: batchDir)
            }
        } else {
            try? fm.removeItem(at: batchDir)
        }
        return ShareStagingResult(
            names: acceptedNames,
            skipped: skippedRecords.count,
            totalBytes: totalBytes,
            manifestURL: manifestURL,
            batchID: entries.isEmpty || manifestURL == nil ? nil : batchID
        )
    }

    /// Stages shared plain text or URL text as a UTF-8 file inside an isolated `SharedInbox` batch.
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

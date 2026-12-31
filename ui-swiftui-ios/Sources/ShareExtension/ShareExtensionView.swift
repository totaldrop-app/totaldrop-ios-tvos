// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Thread-safe cancellation bridge between Swift concurrency task cancellation
/// and Foundation `Progress` handles returned by `NSItemProvider`.
final class ShareLoadProgressToken: @unchecked Sendable {
    private let lock = NSLock()
    private var progress: Progress?
    private var isCancelled = false

    func store(_ newProgress: Progress) {
        let shouldCancel: Bool
        lock.lock()
        if isCancelled {
            shouldCancel = true
        } else {
            progress = newProgress
            shouldCancel = false
        }
        lock.unlock()
        if shouldCancel {
            newProgress.cancel()
        }
    }

    func cancel() {
        let active: Progress?
        lock.lock()
        isCancelled = true
        active = progress
        progress = nil
        lock.unlock()
        active?.cancel()
    }
}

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
    public let doneButton: String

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
        doneButton: String = NSLocalizedString("done", comment: "Done button"),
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
        self.doneButton = doneButton == "done" ? "Done" : doneButton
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
        case "ro":
            if n == 1 { return "one" }
            if n == 0 || (1...19).contains(mod100) { return "few" }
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
    public let awaitingManualOpen: Bool
    public let copy: ShareExtensionCopy
    public let onConfirm: @MainActor () -> Void
    public let onCancel: @MainActor () -> Void
    public let onDiscard: (@MainActor () -> Void)?

    public init(
        stagedItemNames: [String],
        skippedCount: Int,
        isLoading: Bool = false,
        statusMessage: String? = nil,
        awaitingManualOpen: Bool = false,
        copy: ShareExtensionCopy = ShareExtensionCopy(),
        onConfirm: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void,
        onDiscard: (@MainActor () -> Void)? = nil
    ) {
        self.stagedItemNames = stagedItemNames
        self.skippedCount = skippedCount
        self.isLoading = isLoading
        self.statusMessage = statusMessage
        self.awaitingManualOpen = awaitingManualOpen
        self.copy = copy
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        self.onDiscard = onDiscard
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

                    if awaitingManualOpen {
                        Button(action: onCancel) {
                            Text(copy.doneButton)
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: minTapHeight)
                        }
                        .buttonStyle(.borderedProminent)

                        if let onDiscard {
                            Button(role: .cancel, action: onDiscard) {
                                Text(copy.cancelButton)
                                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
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
    public let manifestData: Data?

    public init(
        names: [String],
        skipped: Int,
        totalBytes: UInt64,
        manifestURL: URL?,
        batchID: String? = nil,
        manifestData: Data? = nil
    ) {
        self.names = names
        self.skipped = skipped
        self.totalBytes = totalBytes
        self.manifestURL = manifestURL
        self.batchID = batchID
        self.manifestData = manifestData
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
    private static let maxManifestBytes: UInt64 = 4 * 1024 * 1024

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

    /// Returns available disk capacity in bytes for the volume containing `url`.
    static func availableDiskBytes(at url: URL) -> Int64? {
        if let important = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage {
            return important
        }
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
              let free = attrs[.systemFreeSize] as? NSNumber
        else {
            return nil
        }
        return free.int64Value
    }

    /// Checks whether copying `fileSize` bytes into `dirURL` leaves at least `spareDiskBytes` free.
    static func hasSufficientDiskSpace(fileSize: Int64, at dirURL: URL, spareDiskBytes: Int64) -> Bool {
        if fileSize < 0 {
            return false
        }
        guard spareDiskBytes > 0 else {
            return true
        }
        guard let freeBytes = availableDiskBytes(at: dirURL),
              freeBytes > spareDiskBytes,
              fileSize <= freeBytes - spareDiskBytes
        else {
            return false
        }
        return true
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
        if referencedShareDirectories(in: inbox, includeClaimed: false).contains(batchID) {
            let manifestURL = inbox.appendingPathComponent(manifestFileName, isDirectory: false)
            try? fm.removeItem(at: manifestURL)
        }
        if referencedShareDirectories(in: inbox, includeClaimed: true).contains(batchID) {
            return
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

    /// Returns `share-*` directory names referenced by `manifest.json` or any
    /// in-flight `.manifest-consuming-*.json` claimed manifest so stale cleanup
    /// never deletes files belonging to a pending or currently importing share.
    static func referencedShareDirectories(in inbox: URL, includeClaimed: Bool = true) -> Set<String> {
        let fm = FileManager.default
        let inboxPrefix = inbox.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        var candidates = [manifestFileName]
        if includeClaimed, let names = try? fm.contentsOfDirectory(atPath: inbox.path) {
            for name in names where name.hasPrefix(".manifest-consuming-") && name.hasSuffix(".json") {
                candidates.append(name)
            }
        }
        var kept = Set<String>()
        for filename in candidates {
            let manifestURL = inbox.appendingPathComponent(filename, isDirectory: false)
            guard let attrs = try? fm.attributesOfItem(atPath: manifestURL.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular,
                  let size = (attrs[.size] as? NSNumber)?.uint64Value,
                  size <= maxManifestBytes,
                  let data = try? Data(contentsOf: manifestURL),
                  UInt64(data.count) <= maxManifestBytes,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = object["entries"] as? [[String: Any]]
            else {
                continue
            }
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
        }
        return kept
    }

    /// Removes `share-*` directories left by earlier shares whose manifest was
    /// overwritten before the app ingested it. Recent directories and any
    /// directories referenced by the retained `manifest.json` are kept so a
    /// pending or concurrent app-side ingestion is never disturbed.
    public static func removeStaleShareDirectories(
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

    /// Touches an unconfirmed `share-*` batch directory's modification date so
    /// stale-directory sweeps in either process leave a live Share Extension
    /// preview intact without holding POSIX locks (`0xdead10cc` safe).
    public static func refreshPreviewLease(
        batchID: String?,
        containerRoot: URL,
        now: Date = Date(),
        fileManager fm: FileManager = .default
    ) {
        guard let batchID, batchID.hasPrefix(shareDirectoryPrefix), isSafeSingleFilename(batchID) else {
            return
        }
        let inbox = containerRoot.appendingPathComponent(inboxDirectoryName, isDirectory: true)
        let batchDir = inbox.appendingPathComponent(batchID, isDirectory: true)
        guard let attrs = try? fm.attributesOfItem(atPath: batchDir.path),
              (attrs[.type] as? FileAttributeType) == .typeDirectory
        else {
            return
        }
        try? fm.setAttributes([.modificationDate: now], ofItemAtPath: batchDir.path)
    }

    private static func nextAvailableTextFilename(existingNames: Set<String>) -> String {
        var textName = "shared-text.txt"
        var suffix = 2
        while existingNames.contains(textName.lowercased()) {
            textName = "shared-text-\(suffix).txt"
            suffix += 1
        }
        return textName
    }

    private static func copyRegularFileFromURL(
        _ sourceURL: URL,
        into destDirPath: String,
        existingNames: Set<String>,
        spareDiskBytes: Int64,
        overrideFilename: String? = nil,
        requireNonEmpty: Bool = false
    ) -> URL? {
        guard sourceURL.isFileURL else {
            return nil
        }
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }
        let fm = FileManager.default
        // Reject symlinks and non-regular files.
        guard let attrs = try? fm.attributesOfItem(atPath: sourceURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let sizeNum = attrs[.size] as? NSNumber
        else {
            return nil
        }
        let fileSize = sizeNum.int64Value
        if requireNonEmpty && fileSize <= 0 {
            return nil
        }
        let filename: String
        if let overrideFilename {
            filename = isSafeSingleFilename(overrideFilename) ? overrideFilename : "shared-text.txt"
        } else {
            let rawName = sourceURL.lastPathComponent
            let normalized = rawName.precomposedStringWithCanonicalMapping
            filename = isSafeSingleFilename(normalized) ? normalized : "shared.bin"
        }
        // Skip duplicate filenames before copying to avoid double scratch disk usage.
        let lowercasedExisting = Set(existingNames.map { $0.lowercased() })
        if lowercasedExisting.contains(filename.lowercased()) {
            return nil
        }
        let destDirURL = URL(fileURLWithPath: destDirPath, isDirectory: true)
        guard hasSufficientDiskSpace(fileSize: fileSize, at: destDirURL, spareDiskBytes: spareDiskBytes) else {
            return nil
        }
        let slot = destDirURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destURL = slot.appendingPathComponent(filename, isDirectory: false)
        do {
            try fm.createDirectory(at: slot, withIntermediateDirectories: true)
            try fm.copyItem(at: sourceURL, to: destURL)
            guard let copiedAttrs = try? fm.attributesOfItem(atPath: destURL.path),
                  (copiedAttrs[.type] as? FileAttributeType) == .typeRegular
            else {
                try? fm.removeItem(at: slot)
                return nil
            }
            return destURL
        } catch {
            try? fm.removeItem(at: slot)
            return nil
        }
    }

    /// Copies a file URL exposed via `NSItemProvider.loadObject(ofClass: URL.self)` inside
    /// the completion handler so security-scoped access and file lifetime stay valid while
    /// copying, preserving the original safe filename and full file contents while enforcing
    /// duplicate-name skipping and spare disk capacity.
    /// Returns:
    /// - `.file(url)` when a regular local file was copied,
    /// - `.rejected` when a local `file://` URL was provided but rejected (symlink, folder,
    ///   duplicate name, or insufficient disk space) so media loaders cannot bypass rejection,
    /// - `nil` when no local `file://` URL representation is available (e.g. web URLs).
    /// Marked `@MainActor` so non-`Sendable` `NSItemProvider` is never sent across actors.
    @MainActor
    public static func copyFileURLAttachment(
        from provider: NSItemProvider,
        into scratchDir: URL,
        existingNames: Set<String> = [],
        spareDiskBytes: Int64 = 0
    ) async -> ResolvedAttachment? {
        guard provider.canLoadObject(ofClass: URL.self) else {
            return nil
        }
        let destDirPath = scratchDir.path
        let progressToken = ShareLoadProgressToken()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let progress = provider.loadObject(ofClass: URL.self) { @Sendable (url, _) in
                    guard let sourceURL = url, sourceURL.isFileURL else {
                        continuation.resume(returning: nil)
                        return
                    }
                    if let copied = copyRegularFileFromURL(
                        sourceURL,
                        into: destDirPath,
                        existingNames: existingNames,
                        spareDiskBytes: spareDiskBytes
                    ) {
                        continuation.resume(returning: .file(copied))
                    } else {
                        continuation.resume(returning: .rejected)
                    }
                }
                progressToken.store(progress)
            }
        } onCancel: {
            progressToken.cancel()
        }
    }

    private static let binaryPlistMagic: [UInt8] = Array("bplist00".utf8)

    /// Returns `true` when `sourceURL` refers to a regular non-symlink file starting
    /// with the `bplist00` binary property list magic header (which `NSItemProvider`
    /// produces for `loadFileRepresentation(forTypeIdentifier: "public.plain-text")`
    /// when backed by `NSItemProvider(item: NSString, typeIdentifier:)`).
    static func isBinaryPropertyList(at sourceURL: URL) -> Bool {
        guard sourceURL.isFileURL else {
            return false
        }
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }
        #if canImport(Darwin) || canImport(Glibc)
        let fd = open(sourceURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            return false
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        var header = [UInt8](repeating: 0, count: binaryPlistMagic.count)
        let readOK = header.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            var totalRead = 0
            while totalRead < buf.count {
                let n = read(fd, base.advanced(by: totalRead), buf.count - totalRead)
                if n > 0 {
                    totalRead += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return readOK && header == binaryPlistMagic
        #else
        return false
        #endif
    }

    /// Loads a `public.plain-text` attachment via disk-backed `loadFileRepresentation`
    /// so shared text of any size is checked on disk before copying instead of being
    /// pulled unboundedly into extension memory via `loadItem`.
    /// Returns:
    /// - `.file(url)` when a non-empty regular text file was copied onto disk (including `> 1 MiB`),
    /// - `.rejected` when a representation exists on disk but is empty, non-regular, or lacks spare disk space,
    /// - `nil` when the provider does not expose a file representation for `public.plain-text` or emits a `bplist00` keyed archive so fallback loaders (`extractText` / `loadItem`) may run.
    @MainActor
    public static func copyPlainTextFileAttachment(
        from provider: NSItemProvider,
        into scratchDir: URL,
        existingNames: Set<String> = [],
        spareDiskBytes: Int64 = 0
    ) async -> ResolvedAttachment? {
        let plainTextId = UTType.plainText.identifier
        guard provider.hasItemConformingToTypeIdentifier(plainTextId) else {
            return nil
        }
        let destDirPath = scratchDir.path
        let lowercasedExisting = Set(existingNames.map { $0.lowercased() })
        let targetName = nextAvailableTextFilename(existingNames: lowercasedExisting)
        let progressToken = ShareLoadProgressToken()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let progress = provider.loadFileRepresentation(forTypeIdentifier: plainTextId) { @Sendable (url, _) in
                    guard let sourceURL = url else {
                        continuation.resume(returning: nil)
                        return
                    }
                    // NSItemProvider(item: NSString, typeIdentifier: "public.plain-text")
                    // materializes a keyed binary plist archive instead of UTF-8 text; return
                    // nil so extractText decodes it via loadItem under the 1 MiB cap.
                    if isBinaryPropertyList(at: sourceURL) {
                        continuation.resume(returning: nil)
                        return
                    }
                    if let copied = copyRegularFileFromURL(
                        sourceURL,
                        into: destDirPath,
                        existingNames: lowercasedExisting,
                        spareDiskBytes: spareDiskBytes,
                        overrideFilename: targetName,
                        requireNonEmpty: true
                    ) {
                        continuation.resume(returning: .file(copied))
                    } else {
                        continuation.resume(returning: .rejected)
                    }
                }
                progressToken.store(progress)
            }
        } onCancel: {
            progressToken.cancel()
        }
    }

    /// Outcome of evaluating the Share Extension provider fallback chain in order.
    public enum ResolvedAttachment: Equatable, Sendable {
        case file(URL)
        case text(String)
        case rejected
    }

    /// Runs the Share Extension provider fallback chain while ensuring a rejected
    /// `public.file-url` attachment (for example, a folder or symlink) never falls through to
    /// media, text/URL, or generic `.data`/`.item` loaders.
    @MainActor
    public static func resolveAttachment(
        conformsToFileURL: Bool,
        copyFileURL: @MainActor () async -> ResolvedAttachment? = { nil },
        copyMedia: @MainActor () async -> URL?,
        copyPlainText: @MainActor () async -> ResolvedAttachment? = { nil },
        extractText: @MainActor () async -> String?,
        copyGenericData: @MainActor () async -> URL?
    ) async -> ResolvedAttachment {
        if let fileOutcome = await copyFileURL() {
            return fileOutcome
        }
        if let mediaURL = await copyMedia() {
            return .file(mediaURL)
        }
        if conformsToFileURL {
            return .rejected
        }
        if let plainOutcome = await copyPlainText() {
            return plainOutcome
        }
        if let sharedText = await extractText() {
            return .text(sharedText)
        }
        if let fallbackURL = await copyGenericData() {
            return .file(fallbackURL)
        }
        return .rejected
    }

    /// Atomically writes a staged batch's `manifest.json` payload into `SharedInbox`
    /// and sweeps stale unreferenced `share-*` directories.
    public static func commitManifest(
        data: Data,
        batchID: String,
        containerRoot: URL
    ) -> URL? {
        guard batchID.hasPrefix(shareDirectoryPrefix), isSafeSingleFilename(batchID) else {
            return nil
        }
        let fm = FileManager.default
        let inbox = containerRoot.appendingPathComponent(inboxDirectoryName, isDirectory: true)
        let batchDir = inbox.appendingPathComponent(batchID, isDirectory: true)
        guard let attrs = try? fm.attributesOfItem(atPath: batchDir.path),
              (attrs[.type] as? FileAttributeType) == .typeDirectory
        else {
            return nil
        }
        let target = inbox.appendingPathComponent(manifestFileName, isDirectory: false)
        guard (try? data.write(to: target, options: [.atomic])) != nil else {
            return nil
        }
        var kept = referencedShareDirectories(in: inbox)
        kept.insert(batchID)
        removeStaleShareDirectories(in: inbox, keeping: kept, fileManager: fm)
        return target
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
    /// isolated `batchID`, and serialized `manifestData` (written immediately only when
    /// `writeManifest` is `true`, or deferred for `commitManifest(data:batchID:containerRoot:)`).
    public static func stageFiles(
        _ urls: [URL],
        containerRoot: URL,
        moveSources: Bool = false,
        writeManifest: Bool = true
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
                // Omit `collisionKey` so Rust (`handoff.rs`) computes it authoritatively
                // and avoids Unicode casing mismatches (e.g. Greek final sigma).
                entries.append([
                    "stagedPath": dest.path,
                    "safeName": safeName,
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
                batchID: nil,
                manifestData: nil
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
        guard let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]),
              UInt64(data.count) <= maxManifestBytes
        else {
            try? fm.removeItem(at: batchDir)
            return ShareStagingResult(
                names: [],
                skipped: skippedRecords.count + entries.count,
                totalBytes: 0,
                manifestURL: nil,
                batchID: nil,
                manifestData: nil
            )
        }
        var manifestURL: URL?
        if writeManifest {
            manifestURL = commitManifest(data: data, batchID: batchID, containerRoot: containerRoot)
            if manifestURL == nil {
                try? fm.removeItem(at: batchDir)
            }
        }
        let succeeded = !writeManifest || manifestURL != nil
        return ShareStagingResult(
            names: succeeded ? acceptedNames : [],
            skipped: succeeded ? skippedRecords.count : skippedRecords.count + entries.count,
            totalBytes: succeeded ? totalBytes : 0,
            manifestURL: manifestURL,
            batchID: succeeded ? batchID : nil,
            manifestData: succeeded ? data : nil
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

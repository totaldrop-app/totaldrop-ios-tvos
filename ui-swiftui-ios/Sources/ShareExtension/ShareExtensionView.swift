// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// iOS/iPadOS Share Extension view staging security-scoped `NSItemProvider` attachments
/// into the `group.app.totaldrop.ios` shared container manifest.
public struct ShareExtensionView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    public let stagedItemNames: [String]
    public let skippedCount: Int
    public let onConfirm: @MainActor () -> Void
    public let onCancel: @MainActor () -> Void

    public init(
        stagedItemNames: [String],
        skippedCount: Int,
        onConfirm: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        self.stagedItemNames = stagedItemNames
        self.skippedCount = skippedCount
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
                    Text("Send with TotalDrop")
                        .font(.title3.weight(.semibold))

                    if skippedCount > 0 {
                        Text(skippedCount == 1
                             ? "One shared item could not be read or has an unsupported name and was left out."
                             : "\(skippedCount) shared items could not be read or have unsupported names and were left out.")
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
                        Text("Create code in TotalDrop")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: minTapHeight)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(stagedItemNames.isEmpty)

                    Button(role: .cancel, action: onCancel) {
                        Text("Cancel")
                            .frame(maxWidth: .infinity, minHeight: minTapHeight)
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
            }
        }
    }
}

/// Helper that stages security-scoped `URL`s into `group.app.totaldrop.ios/SharedInbox`
/// and writes `manifest.json` matching `totaldrop-apple-mobile-bridge`.
public enum ShareExtensionManifestStaging {
    public static let appGroupID = "group.app.totaldrop.ios"

    /// Prefix of the unique per-share staging directory under `SharedInbox`.
    public static let shareDirectoryPrefix = "share-"

    /// Staging directories older than this are treated as orphans from an earlier
    /// share whose manifest was replaced before the app consumed it.
    static let staleShareDirectoryAge: TimeInterval = 10 * 60

    private static let windowsReservedNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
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

    /// Mirrors `IOSAppModel.isSafeSingleFilename` (and `totaldrop_proto::validate_path`).
    /// The extension target does not link the Rust FFI, so the rules are duplicated
    /// here to keep names the app would reject out of the manifest entirely.
    public static func isProtocolSafeFilename(_ raw: String) -> Bool {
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

    public static func stageSecurityScopedURLs(_ urls: [URL], containerRoot: URL) -> (names: [String], skipped: Int) {
        let fm = FileManager.default
        let inbox = containerRoot.appendingPathComponent("SharedInbox", isDirectory: true)
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)

        // Each share stages into its own unique directory so a second share can never
        // overwrite bytes the app has not consumed yet from the first one.
        let shareDir = inbox.appendingPathComponent("\(shareDirectoryPrefix)\(UUID().uuidString)", isDirectory: true)

        var entries: [[String: Any]] = []
        var acceptedNames: [String] = []
        var seenCollisionKeys = Set<String>()
        var skipped = 0

        for (index, url) in urls.enumerated() {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let safeName = url.lastPathComponent.precomposedStringWithCanonicalMapping
            let collisionKey = safeName.lowercased()
            guard isProtocolSafeFilename(safeName),
                  !seenCollisionKeys.contains(collisionKey)
            else {
                skipped += 1
                continue
            }

            let slotDir = shareDir.appendingPathComponent("\(index)", isDirectory: true)
            let dest = slotDir.appendingPathComponent(safeName)
            do {
                try fm.createDirectory(at: slotDir, withIntermediateDirectories: true)
                try fm.copyItem(at: url, to: dest)
                let attrs = try fm.attributesOfItem(atPath: dest.path)
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                seenCollisionKeys.insert(collisionKey)
                acceptedNames.append(safeName)
                entries.append([
                    "stagedPath": dest.path,
                    "safeName": safeName,
                    "collisionKey": collisionKey,
                    "byteSize": size,
                ])
            } catch {
                try? fm.removeItem(at: slotDir)
                skipped += 1
            }
        }

        if entries.isEmpty {
            try? fm.removeItem(at: shareDir)
            return (acceptedNames, skipped)
        }

        let manifest: [String: Any] = [
            "appGroup": appGroupID,
            "skippedCount": skipped,
            "entries": entries,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]) {
            let manifestURL = inbox.appendingPathComponent("manifest.json")
            do {
                try data.write(to: manifestURL, options: [.atomic])
                var kept = referencedShareDirectories(in: inbox)
                kept.insert(shareDir.lastPathComponent)
                removeStaleShareDirectories(in: inbox, keeping: kept, fileManager: fm)
            } catch {
                try? fm.removeItem(at: shareDir)
            }
        } else {
            try? fm.removeItem(at: shareDir)
        }
        return (acceptedNames, skipped)
    }
}

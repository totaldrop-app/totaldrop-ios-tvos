// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Observation
import SwiftUI
#if canImport(BackgroundTasks)
import BackgroundTasks
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Active top-level tab in the iPhone interface.
public enum IOSTab: Hashable, Sendable {
    case send
    case receive
    case settings
}

/// Active send input mode on iPhone (files/photos vs. inline text).
public enum IOSSendMode: Hashable, Sendable {
    case files
    case text
}

/// High-level transfer lifecycle state presented by SwiftUI views.
public enum IOSTransferPhase: Equatable, Sendable {
    case idle
    case preparing(isText: Bool)
    case waitingForPeer(
        code: String,
        universalLink: String,
        spokenCode: String,
        shareMessage: String,
        isText: Bool
    )
    case connecting(code: String)
    case incomingOffer(
        files: Int,
        totalBytes: UInt64,
        formattedSize: String,
        isText: Bool,
        headline: String,
        summaryLine: String,
        words: [String],
        topLevelNames: [String],
        moreNamesLine: String?,
        hasHiddenControls: Bool
    )
    case transferring(
        isSending: Bool,
        percent: Int,
        percentText: String,
        summaryText: String,
        words: [String]
    )
    case finished(
        isSending: Bool,
        isText: Bool,
        headline: String,
        message: String,
        rawText: String?,
        sanitizedText: String?,
        textShortened: Bool,
        textHadHiddenControls: Bool,
        filesFailed: Int,
        savedPaths: [String]
    )
    case failed(headline: String, cause: String?, technicalDetail: String)

    public var isBusy: Bool {
        switch self {
        case .idle, .finished, .failed:
            return false
        case .preparing, .waitingForPeer, .connecting, .incomingOffer, .transferring:
            return true
        }
    }

    public var activitySlug: String {
        switch self {
        case .idle, .finished, .failed:
            return "idle"
        case .preparing, .waitingForPeer:
            return "active_send"
        case .connecting:
            return "active_receive"
        case .incomingOffer:
            return "awaiting_user_decision"
        case .transferring(let isSending, _, _, _, _):
            return isSending ? "active_send" : "active_receive"
        }
    }
}

private final class SecurityScopeTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var activeURLs: [URL] = []

    func acquire(_ url: URL) {
        guard url.startAccessingSecurityScopedResource() else { return }
        lock.lock()
        activeURLs.append(url)
        lock.unlock()
    }

    func release(_ url: URL) {
        lock.lock()
        guard let idx = activeURLs.firstIndex(of: url) else {
            lock.unlock()
            return
        }
        activeURLs.remove(at: idx)
        lock.unlock()
        url.stopAccessingSecurityScopedResource()
    }

    func releaseAll() {
        lock.lock()
        let urls = activeURLs
        activeURLs.removeAll()
        lock.unlock()
        for url in urls {
            url.stopAccessingSecurityScopedResource()
        }
    }

    deinit {
        releaseAll()
    }
}

/// Owns the live Rust session handle so it is destroyed even when the `@MainActor`
/// model is deallocated mid-transfer: a nonisolated `deinit` cannot read the
/// model's isolated state, so the handle lives in this lock-protected box instead.
final class ActiveSessionOwner: @unchecked Sendable {
    private let lock = NSLock()
    private let bridge: any MobileBridgeProtocol
    private var storedHandle: UInt64 = 0

    init(bridge: any MobileBridgeProtocol) {
        self.bridge = bridge
    }

    var handle: UInt64 {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedHandle
        }
        set {
            lock.lock()
            storedHandle = newValue
            lock.unlock()
        }
    }

    deinit {
        if storedHandle != 0 {
            _ = bridge.destroySession(handle: storedHandle)
        }
    }
}

/// Main `@Observable` state model for TotalDrop on iPhone and iPad backed by live Rust FFI.
@Observable
@MainActor
public final class IOSAppModel {
    public nonisolated static let appGroupID = "group.app.totaldrop.ios"

    public var selectedTab: IOSTab = .send
    public var sendMode: IOSSendMode = .files
    public var selectedURLs: [URL] = []
    public var sendTextInput: String = ""
    public var strongerCode: Bool = false
    public var receiveCodeInput: String = ""
    public var phase: IOSTransferPhase = .idle
    public var bannerMessage: String?
    public var isAppInForeground: Bool = true
    public var lastInterruptedCheckpoint: RustMobileCheckpoint?

    public var rendezvousServer: String = PersistedIOSSettings.defaultRendezvousServer
    public var relayServer: String = PersistedIOSSettings.defaultRelayServer
    public var stunServer: String = PersistedIOSSettings.defaultStunServer
    public var privacyMode: Bool = false
    public var layoutDirection: LayoutDirection = .leftToRight
    public var uiBundle: RustMobileUIBundle
    public var versionInfo: RustMobileVersionInfo?

    public let preferredLanguages: [String]
    public let numericLocale: String?

    private let bridge: any MobileBridgeProtocol
    private let settingsStore: IOSSettingsStore
    private let notificationService: any TransferNotificationDelivering
    private let appGroupContainerOverride: URL?
    let bgLifecycle: BackgroundTransferLifecycle
    private let securityScopes = SecurityScopeTracker()
    private var stagedTemporaryURLs: Set<URL> = []
    private let sessionOwner: ActiveSessionOwner
    private var activeSessionHandle: UInt64 {
        get { sessionOwner.handle }
        set { sessionOwner.handle = newValue }
    }
    /// Private per-ingestion copy of shared files (`SharedInbox/.ingested-<UUID>`).
    @ObservationIgnored private var ingestedShareDirectory: URL?
    private var activeSessionIsSending: Bool = false
    private var activeDoneBytes: UInt64 = 0
    private var activeTotalBytes: UInt64 = 0
    private var activeVerificationWords: [String] = []
    private var activeOfferIsText: Bool = false
    private var offerDecisionSubmitted: Bool = false
    private var pollTask: Task<Void, Never>?

    public init(
        bridge: any MobileBridgeProtocol = LiveRustMobileBridge(),
        preferredLanguages: [String] = Locale.preferredLanguages,
        numericLocale: String? = Locale.current.identifier,
        registerBackgroundTasks: Bool = false,
        backgroundLifecycle: BackgroundTransferLifecycle? = nil,
        settingsSuiteName: String? = nil,
        appGroupContainerURL: URL? = nil,
        notificationService: (any TransferNotificationDelivering)? = nil
    ) {
        self.bridge = bridge
        self.sessionOwner = ActiveSessionOwner(bridge: bridge)
        self.bgLifecycle = backgroundLifecycle
            ?? (registerBackgroundTasks ? .shared : BackgroundTransferLifecycle())
        let langs = preferredLanguages.isEmpty ? ["en"] : preferredLanguages
        self.preferredLanguages = langs
        self.numericLocale = numericLocale
        self.settingsStore = IOSSettingsStore(suiteName: settingsSuiteName)
        self.appGroupContainerOverride = appGroupContainerURL
        self.notificationService = notificationService ?? LiveUserNotificationService()

        let bundle = bridge.loadUIBundle(preferredLanguages: langs, numericLocale: numericLocale)
        self.uiBundle = bundle
        self.versionInfo = bridge.versionInfo()
        self.layoutDirection = bundle.isRtl ? .rightToLeft : .leftToRight

        let saved = self.settingsStore.load(using: bridge)
        self.rendezvousServer = saved.rendezvousServer
        self.relayServer = saved.relayServer
        self.privacyMode = saved.privacyMode
        self.strongerCode = saved.strongerCode

        bgLifecycle.setSystemExpirationHandler { [weak self] in
            self?.stopTransfer(expiredBySystem: true)
        }
        if registerBackgroundTasks {
            bgLifecycle.register { [weak self] in
                self?.stopTransfer(expiredBySystem: true)
            }
        }
    }

    func attachBackgroundExpirationHandler() {
        bgLifecycle.setSystemExpirationHandler { [weak self] in
            self?.stopTransfer(expiredBySystem: true)
        }
    }

    public nonisolated static let maxShareManifestBytes = 4 * 1024 * 1024
    public nonisolated static let maxShareManifestEntries = 100_000
    public nonisolated static let maxShareNoticeBytes = 4_096

    /// Result of atomically consuming and validating `SharedInbox/manifest.json`.
    public enum ShareManifestResult: Equatable, Sendable {
        case missing
        case valid(stagedURLs: [URL], sanitizedNotice: String?)
        case rejected
    }

    private nonisolated static let windowsReservedNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "CONIN$", "CONOUT$", "CLOCK$",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "COM\u{00B9}", "COM\u{00B2}", "COM\u{00B3}",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
        "LPT\u{00B9}", "LPT\u{00B2}", "LPT\u{00B3}",
    ]

    private nonisolated static let forbiddenFilenameScalars: Set<Unicode.Scalar> = [
        "/", "\\", "\u{0000}", ":", "<", ">", "\"", "|", "?", "*",
    ]

    private nonisolated static func isBidiControlScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v == 0x061C
            || v == 0x200E
            || v == 0x200F
            || (0x202A...0x202E).contains(v)
            || (0x2066...0x2069).contains(v)
    }

    private nonisolated static func isHiddenOrControlScalar(_ scalar: Unicode.Scalar) -> Bool {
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
    public nonisolated static func sanitizeUntrustedText(_ raw: String) -> String {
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

    /// Validates a single filename or relative path segment against `totaldrop_proto::validate_path` rules.
    public nonisolated static func isSafeSingleFilename(_ raw: String) -> Bool {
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

    public nonisolated static let maxRelativePathBytes = 4_096

    /// Verifies that `rawPath` is an absolute regular file strictly confined inside `confinedRoot`,
    /// rejecting `..`/`.` traversal, NUL/control/Bidi segments, absolute escapes, and any symlink hop.
    public nonisolated static func validateConfinedStagedPath(
        _ rawPath: String,
        within confinedRoot: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        guard !rawPath.isEmpty,
              !rawPath.contains("\0"),
              rawPath.hasPrefix("/")
        else {
            return nil
        }

        let rawParts = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if rawParts.contains("..") || rawParts.contains(".") {
            return nil
        }

        let canonicalContainer = confinedRoot.resolvingSymlinksInPath().standardizedFileURL
        guard let rootAttrs = try? fileManager.attributesOfItem(atPath: canonicalContainer.path),
              (rootAttrs[.type] as? FileAttributeType) == .typeDirectory
        else {
            return nil
        }

        let rawRootPrefix = confinedRoot.path.hasSuffix("/") ? confinedRoot.path : confinedRoot.path + "/"
        let canonicalRootPrefix = canonicalContainer.path.hasSuffix("/")
            ? canonicalContainer.path
            : canonicalContainer.path + "/"

        let relativeSuffix: String
        if rawPath.hasPrefix(canonicalRootPrefix) {
            relativeSuffix = String(rawPath.dropFirst(canonicalRootPrefix.count))
        } else if rawPath.hasPrefix(rawRootPrefix) {
            relativeSuffix = String(rawPath.dropFirst(rawRootPrefix.count))
        } else {
            return nil
        }

        let relSegments = relativeSuffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !relSegments.isEmpty, relSegments.count <= 64 else {
            return nil
        }

        var cursor = canonicalContainer
        var totalRelBytes = 0
        for (idx, segment) in relSegments.enumerated() {
            guard isSafeSingleFilename(segment) else {
                return nil
            }
            let normalizedSegment = segment.precomposedStringWithCanonicalMapping
            totalRelBytes += normalizedSegment.utf8.count + (idx > 0 ? 1 : 0)
            guard totalRelBytes <= maxRelativePathBytes else {
                return nil
            }
            cursor = cursor.appendingPathComponent(segment, isDirectory: idx < relSegments.count - 1)
            // `attributesOfItem(atPath:)` uses `lstat` and does not traverse symlinks.
            guard let attrs = try? fileManager.attributesOfItem(atPath: cursor.path),
                  let fileType = attrs[.type] as? FileAttributeType
            else {
                return nil
            }
            if fileType == .typeSymbolicLink {
                return nil
            }
            if idx < relSegments.count - 1 {
                guard fileType == .typeDirectory else { return nil }
            } else {
                guard fileType == .typeRegular else { return nil }
            }
        }

        let resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(canonicalRootPrefix) else {
            return nil
        }
        return resolved
    }

    /// Atomically claims, validates, and deletes `SharedInbox/manifest.json` inside `container`.
    public nonisolated static func consumeShareExtensionManifest(
        in container: URL,
        fileManager: FileManager = .default
    ) -> ShareManifestResult {
        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        guard let inboxAttrs = try? fileManager.attributesOfItem(atPath: inbox.path),
              (inboxAttrs[.type] as? FileAttributeType) == .typeDirectory
        else {
            return .missing
        }

        let manifestURL = inbox.appendingPathComponent("manifest.json", isDirectory: false)
        guard let attrs = try? fileManager.attributesOfItem(atPath: manifestURL.path),
              let fileType = attrs[.type] as? FileAttributeType
        else {
            return .missing
        }

        // Never follow symlinks for manifest.json; remove any suspicious node immediately.
        if fileType == .typeSymbolicLink || fileType != .typeRegular {
            try? fileManager.removeItem(at: manifestURL)
            return .rejected
        }

        guard let reportedSize = (attrs[.size] as? NSNumber)?.uint64Value,
              reportedSize <= UInt64(maxShareManifestBytes)
        else {
            try? fileManager.removeItem(at: manifestURL)
            return .rejected
        }

        // Atomically rename to a unique sibling path before reading so concurrent
        // foreground activations cannot double-consume or replay the manifest.
        let claimedURL = inbox.appendingPathComponent(".manifest-consuming-\(UUID().uuidString).json", isDirectory: false)
        do {
            try fileManager.moveItem(at: manifestURL, to: claimedURL)
        } catch {
            return .missing
        }
        defer {
            try? fileManager.removeItem(at: claimedURL)
        }

        guard let data = try? Data(contentsOf: claimedURL),
              data.count <= maxShareManifestBytes,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let appGroup = json["appGroup"] as? String,
              appGroup == Self.appGroupID,
              let rawEntries = json["entries"] as? [[String: Any]],
              rawEntries.count <= maxShareManifestEntries
        else {
            return .rejected
        }

        let rejectedBusy: Bool
        if let rawBusy = json["rejectedBusy"] {
            guard let boolBusy = rawBusy as? Bool else { return .rejected }
            rejectedBusy = boolBusy
        } else {
            rejectedBusy = false
        }
        if rejectedBusy && !rawEntries.isEmpty {
            return .rejected
        }

        var validatedURLs: [URL] = []
        validatedURLs.reserveCapacity(rawEntries.count)
        var seenCollisionKeys = Set<String>()

        for entry in rawEntries {
            guard let rawPath = entry["stagedPath"] as? String,
                  let confinedURL = validateConfinedStagedPath(rawPath, within: inbox, fileManager: fileManager),
                  confinedURL.lastPathComponent != "manifest.json",
                  !confinedURL.lastPathComponent.hasPrefix(".manifest-consuming-")
            else {
                return .rejected
            }
            let declaredName = (entry["safeName"] as? String) ?? confinedURL.lastPathComponent
            guard isSafeSingleFilename(declaredName) else {
                return .rejected
            }
            let normalizedName = declaredName.precomposedStringWithCanonicalMapping
            let collisionKey = normalizedName.lowercased()
            if let providedKey = entry["collisionKey"] as? String, providedKey != collisionKey {
                return .rejected
            }
            guard seenCollisionKeys.insert(collisionKey).inserted else {
                return .rejected
            }
            validatedURLs.append(confinedURL)
        }

        var sanitizedNotice: String? = nil
        if let rawNotice = json["notice"], !(rawNotice is NSNull) {
            guard let noticeStr = rawNotice as? String,
                  noticeStr.utf8.count <= maxShareNoticeBytes
            else {
                return .rejected
            }
            let cleaned = sanitizeUntrustedText(noticeStr)
            if !cleaned.isEmpty {
                sanitizedNotice = cleaned
            }
        }

        return .valid(stagedURLs: validatedURLs, sanitizedNotice: sanitizedNotice)
    }


    /// Resolves the shared App Group container directory (or the injected test directory).
    public var resolvedAppGroupContainer: URL? {
        if let appGroupContainerOverride {
            return appGroupContainerOverride
        }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID)
    }

    /// Resolves a parameterless 35-language key from the negotiated `totaldrop-l10n` bundle.
    public func l10n(_ key: String) -> String {
        uiBundle.text(key, fallback: key)
    }

    /// Resolves a 35-language key with an explicit fallback string.
    public func l10n(_ key: String, fallback: String) -> String {
        uiBundle.text(key, fallback: fallback)
    }

    /// Formats a parameterized ICU message through Rust `totaldrop-l10n`, enforcing
    /// `l10n/status.json` critical security string gates.
    public func formatMessage(
        _ key: String,
        args: [String: RustMobileMessageArg] = [:]
    ) -> String {
        if let formatted = bridge.formatMessage(
            key: key,
            args: args,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        ),
            formatted.ok
        {
            return formatted.text
        }
        return l10n(key)
    }

    public var currentTransferConfig: RustMobileTransferConfig {
        RustMobileTransferConfig(
            server: rendezvousServer,
            relay: relayServer,
            stun: stunServer,
            privacyMode: privacyMode,
            strongerCode: strongerCode
        )
    }

    public var defaultReceiveDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return docs.appendingPathComponent("TotalDrop", isDirectory: true)
    }

    /// Validates a rendezvous or relay URL strictly through Rust (`wss://` or loopback `ws://`).
    public func validateServerURL(_ rawURL: String) -> RustMobileServerURLValidation? {
        bridge.validateServerURL(rawURL)
    }

    /// Validates and persists the current settings via `IOSSettingsStore`.
    @discardableResult
    public func saveSettings(
        rendezvous: String? = nil,
        relay: String? = nil,
        privacyMode newPrivacy: Bool? = nil,
        strongerCode newStronger: Bool? = nil
    ) -> SettingsSaveResult {
        let candidate = PersistedIOSSettings(
            rendezvousServer: rendezvous ?? rendezvousServer,
            relayServer: relay ?? relayServer,
            privacyMode: newPrivacy ?? privacyMode,
            strongerCode: newStronger ?? strongerCode
        )
        let result = settingsStore.save(candidate, using: bridge)
        if case .saved(let normalized) = result {
            rendezvousServer = normalized.rendezvousServer
            relayServer = normalized.relayServer
            privacyMode = normalized.privacyMode
            strongerCode = normalized.strongerCode
        }
        return result
    }

    /// Resets the rendezvous and relay server URLs back to canonical TotalDrop defaults.
    public func resetServersToDefault() {
        _ = saveSettings(
            rendezvous: PersistedIOSSettings.defaultRendezvousServer,
            relay: PersistedIOSSettings.defaultRelayServer
        )
    }

    /// Inspects outbound text against `totaldrop_core::MAX_TEXT` via Rust FFI.
    public func inspectSendText(_ rawText: String) -> RustMobileSendTextInspection? {
        bridge.inspectSendText(
            rawText,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
    }

    /// Returns English BIP-39 autocomplete suggestions for the receive code input via Rust FFI.
    public func codeSuggestions(
        for input: String,
        maxResults: UInt32 = 6
    ) -> RustMobileCodeSuggestions? {
        bridge.codeSuggestions(partialInput: input, maxResults: maxResults)
    }

    /// Adds picked file URLs while acquiring security-scoped access when provided by iOS Files.
    public func addSelectedURLs(_ urls: [URL], isStagedTemporary: Bool = false) {
        for url in urls {
            if !selectedURLs.contains(url) {
                if !isStagedTemporary {
                    securityScopes.acquire(url)
                }
                if isStagedTemporary {
                    stagedTemporaryURLs.insert(url)
                }
                selectedURLs.append(url)
            }
        }
    }

    /// Removes one selected URL and releases its security scope or temporary staged file.
    public func removeSelectedURL(_ url: URL) {
        selectedURLs.removeAll { $0 == url }
        releaseResource(for: url)
    }

    /// Clears all selected URLs and cleans up security-scoped handles and temporary media copies.
    public func clearSelectedURLs() {
        let urls = selectedURLs
        selectedURLs.removeAll()
        securityScopes.releaseAll()
        if let dir = ingestedShareDirectory {
            ingestedShareDirectory = nil
            try? FileManager.default.removeItem(at: dir)
        }
        for url in urls {
            releaseResource(for: url)
        }
    }

    private func releaseResource(for url: URL) {
        securityScopes.release(url)
        if stagedTemporaryURLs.remove(url) != nil {
            let fm = FileManager.default
            try? fm.removeItem(at: url)
            pruneEmptyStagedParents(of: url, fileManager: fm)
        }
    }

    private func pruneEmptyStagedParents(of fileURL: URL, fileManager fm: FileManager) {
        let stopRoots: [URL] = [
            resolvedAppGroupContainer?.appendingPathComponent("SharedInbox", isDirectory: true),
            fm.temporaryDirectory,
        ].compactMap { $0?.resolvingSymlinksInPath().standardizedFileURL }

        var dir = fileURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        for _ in 0..<4 {
            guard !stopRoots.contains(dir) else { break }
            let withinStopRoot = stopRoots.contains { root in
                let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
                return dir.path.hasPrefix(prefix)
            }
            guard withinStopRoot else { break }
            guard let contents = try? fm.contentsOfDirectory(atPath: dir.path), contents.isEmpty else {
                break
            }
            try? fm.removeItem(at: dir)
            dir = dir.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        }
    }

    private func cleanupRejectedBatchDirectories(
        rawJSON: String,
        inbox: URL,
        fileManager fm: FileManager
    ) {
        guard let data = rawJSON.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["entries"] as? [[String: Any]]
        else {
            return
        }
        let canonicalInbox = inbox.resolvingSymlinksInPath().standardizedFileURL
        let inboxPrefix = canonicalInbox.path.hasSuffix("/") ? canonicalInbox.path : canonicalInbox.path + "/"
        let activePaths = Set(selectedURLs.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })

        var batchDirsToRemove = Set<URL>()
        for entry in entries {
            guard let rawPath = entry["stagedPath"] as? String,
                  !rawPath.isEmpty,
                  !rawPath.contains("\0"),
                  !rawPath.split(separator: "/").contains("..")
            else {
                continue
            }
            let candidate = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL
            guard candidate.path.hasPrefix(inboxPrefix) else { continue }
            let suffix = String(candidate.path.dropFirst(inboxPrefix.count))
            guard let firstSegment = suffix.split(separator: "/").first.map(String.init),
                  !firstSegment.isEmpty,
                  firstSegment != "manifest.json",
                  !firstSegment.hasPrefix(".manifest-consuming-")
            else {
                continue
            }
            let batchDir = canonicalInbox.appendingPathComponent(firstSegment, isDirectory: true)
            let batchPrefix = batchDir.path.hasSuffix("/") ? batchDir.path : batchDir.path + "/"
            let hasActiveTransferFile = activePaths.contains { $0.hasPrefix(batchPrefix) }
            if !hasActiveTransferFile {
                batchDirsToRemove.insert(batchDir)
            }
        }
        for dir in batchDirsToRemove {
            if let attrs = try? fm.attributesOfItem(atPath: dir.path),
               (attrs[.type] as? FileAttributeType) == .typeDirectory
            {
                try? fm.removeItem(at: dir)
            }
        }
    }

    /// Computes a localized summary of selected items and their combined byte size.
    public func selectedFilesSummary() -> String? {
        guard !selectedURLs.isEmpty else { return nil }
        var totalBytes: UInt64 = 0
        for url in selectedURLs {
            if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
               let size = values.fileSize,
               size > 0
            {
                let add = UInt64(size)
                totalBytes = totalBytes > UInt64.max - add ? UInt64.max : totalBytes + add
            }
        }
        let formattedSize = bridge.formatProgress(
            doneBytes: totalBytes,
            totalBytes: totalBytes,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )?.doneBytesText ?? ""
        return formatMessage(
            "itemsAndSize",
            args: [
                "count": .count(UInt64(selectedURLs.count)),
                "size": .text(formattedSize),
            ]
        )
    }

    /// Parses an incoming Universal Link (`https://totaldrop.app/r#<code>`) or `totaldrop://r/<code>`
    /// through the live Rust protocol validator.
    public func handleUniversalLink(_ url: URL) {
        if url.scheme?.lowercased() == "totaldrop",
           url.host?.lowercased() == "share-extension"
        {
            ingestShareExtensionManifest()
            return
        }
        let routed = bridge.handleURL(
            rawURL: url.absoluteString,
            activity: phase.activitySlug,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
        guard let routed, routed.ok else {
            bannerMessage = l10n("errorInvalidCode")
            return
        }
        switch routed.outcome {
        case "connect_receive":
            guard let code = routed.displayCode, !code.isEmpty else {
                bannerMessage = l10n("errorInvalidCode")
                return
            }
            bannerMessage = nil
            if !phase.isBusy {
                phase = .idle
            }
            selectedTab = .receive
            receiveCodeInput = code
        case "busy":
            bannerMessage = routed.message ?? l10n("linkBusy")
        default:
            bannerMessage = l10n("errorInvalidCode")
        }
    }

    public static func parseLinkCode(
        _ url: URL,
        bridge: any MobileBridgeProtocol = LiveRustMobileBridge()
    ) -> String? {
        guard let routed = bridge.handleURL(
            rawURL: url.absoluteString,
            activity: "idle",
            preferredLanguages: ["en"],
            numericLocale: "en_US"
        ),
            routed.ok,
            routed.outcome == "connect_receive",
            let code = routed.displayCode,
            !code.isEmpty
        else {
            return nil
        }
        return code
    }

    public static func spokenVoiceOverCode(
        _ code: String,
        bridge: any MobileBridgeProtocol = LiveRustMobileBridge()
    ) -> String {
        if let res = bridge.voiceoverCode(code), res.ok, let spoken = res.spoken, !spoken.isEmpty {
            return spoken
        }
        return code.split(separator: "-").joined(separator: ", ")
    }

    public func extractClipboardCode(_ rawText: String) -> String {
        if let res = bridge.extractClipboardCode(rawText),
           res.ok,
           let display = res.displayCode,
           !display.isEmpty
        {
            return display
        }
        return rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validates a QR code payload (from camera or photo) strictly through Rust and
    /// applies the extracted transfer code to `receiveCodeInput`.
    @discardableResult
    public func applyScannedQRPayload(_ rawPayload: String) -> Bool {
        if let res = bridge.extractClipboardCode(rawPayload),
           res.ok,
           let display = res.displayCode,
           !display.isEmpty
        {
            bannerMessage = nil
            receiveCodeInput = display
            return true
        }
        bannerMessage = l10n("receiveQrNotFound")
        return false
    }

    public func displayFilename(for url: URL) -> String {
        let raw = url.lastPathComponent
        if let res = bridge.sanitizeFilename(raw), res.ok {
            return res.sanitized
        }
        return Self.sanitizeUntrustedText(raw)
    }

    /// Reads, Rust-validates, and atomically consumes a pending Share Extension `manifest.json`
    /// from the shared App Group (`group.app.totaldrop.ios/SharedInbox`), verifying per-entry
    /// on-disk confinement under `SharedInbox` before staging files into `selectedURLs`.
    @discardableResult
    public func ingestShareExtensionManifest() -> Bool {
        let fm = FileManager.default
        guard let container = resolvedAppGroupContainer else {
            return false
        }
        return ingestShareExtensionManifest(in: container, fileManager: fm)
    }

    @discardableResult
    func ingestShareExtensionManifest(in container: URL, fileManager fm: FileManager = .default) -> Bool {
        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        let manifestURL = inbox.appendingPathComponent("manifest.json", isDirectory: false)
        guard let attrs = try? fm.attributesOfItem(atPath: manifestURL.path),
              let fileType = attrs[.type] as? FileAttributeType
        else {
            return false
        }
        guard !phase.isBusy else {
            bannerMessage = l10n("shareBusy")
            return false
        }
        let maxManifestBytes: UInt64 = 4 * 1024 * 1024
        guard fileType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size <= maxManifestBytes
        else {
            try? fm.removeItem(at: manifestURL)
            bannerMessage = l10n("errorOther")
            return false
        }
        let claimedURL = inbox.appendingPathComponent(".manifest-consuming-\(UUID().uuidString).json", isDirectory: false)
        do {
            try fm.moveItem(at: manifestURL, to: claimedURL)
        } catch {
            return false
        }
        defer {
            try? fm.removeItem(at: claimedURL)
        }
        guard let rawJSON = try? String(contentsOf: claimedURL, encoding: .utf8) else {
            bannerMessage = l10n("errorOther")
            return false
        }
        guard let parsed = bridge.parseShareManifest(
            manifestJSON: rawJSON,
            appGroupRoot: container.path
        ),
            parsed.ok
        else {
            cleanupRejectedBatchDirectories(rawJSON: rawJSON, inbox: inbox, fileManager: fm)
            bannerMessage = l10n("errorOther")
            return false
        }
        let entries = parsed.entries ?? []
        if parsed.rejectedBusy == true && !entries.isEmpty {
            cleanupRejectedBatchDirectories(rawJSON: rawJSON, inbox: inbox, fileManager: fm)
            bannerMessage = l10n("errorOther")
            return false
        }
        guard !entries.isEmpty else {
            cleanupRejectedBatchDirectories(rawJSON: rawJSON, inbox: inbox, fileManager: fm)
            if let skipped = parsed.skipped, !skipped.isEmpty {
                bannerMessage = formatMessage(
                    "shareSkipped",
                    args: ["count": .count(UInt64(skipped.count))]
                )
            }
            return false
        }
        let inboxPrefix = inbox.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        var validatedURLs: [URL] = []
        validatedURLs.reserveCapacity(entries.count)
        for entry in entries {
            guard let confinedURL = Self.validateConfinedStagedPath(
                entry.stagedPath,
                within: inbox,
                fileManager: fm
            ),
                confinedURL.lastPathComponent != "manifest.json",
                !confinedURL.lastPathComponent.hasPrefix(".manifest-consuming-")
            else {
                cleanupRejectedBatchDirectories(rawJSON: rawJSON, inbox: inbox, fileManager: fm)
                bannerMessage = l10n("errorOther")
                return false
            }
            let confinedPath = confinedURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard confinedPath.hasPrefix(inboxPrefix),
                let firstRelComponent = confinedPath
                    .dropFirst(inboxPrefix.count)
                    .split(separator: "/", maxSplits: 1)
                    .first,
                !firstRelComponent.hasPrefix(Self.ingestedDirectoryPrefix)
            else {
                cleanupRejectedBatchDirectories(rawJSON: rawJSON, inbox: inbox, fileManager: fm)
                bannerMessage = l10n("errorOther")
                return false
            }
            validatedURLs.append(confinedURL)
        }
        guard !validatedURLs.isEmpty else {
            if let notice = parsed.notice, !notice.isEmpty {
                bannerMessage = notice
            }
            return false
        }
        // Move the verified files into a private per-ingestion directory so a later
        // share cannot overwrite staged bytes before Rust reads them.
        let ingestDir = inbox.appendingPathComponent(
            "\(Self.ingestedDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        var claimedURLs: [URL] = []
        var movedPairs: [(source: URL, dest: URL)] = []
        claimedURLs.reserveCapacity(validatedURLs.count)
        movedPairs.reserveCapacity(validatedURLs.count)
        do {
            try fm.createDirectory(at: ingestDir, withIntermediateDirectories: false)
            for (index, source) in validatedURLs.enumerated() {
                let slot = ingestDir.appendingPathComponent("\(index)", isDirectory: true)
                try fm.createDirectory(at: slot, withIntermediateDirectories: false)
                let dest = slot.appendingPathComponent(source.lastPathComponent, isDirectory: false)
                try fm.moveItem(at: source, to: dest)
                claimedURLs.append(dest)
                movedPairs.append((source: source, dest: dest))
            }
        } catch {
            var allRestored = true
            for pair in movedPairs.reversed() {
                do {
                    try fm.moveItem(at: pair.dest, to: pair.source)
                } catch {
                    allRestored = false
                }
            }
            if allRestored {
                try? fm.removeItem(at: ingestDir)
                if !fm.fileExists(atPath: manifestURL.path) {
                    try? fm.moveItem(at: claimedURL, to: manifestURL)
                }
            }
            bannerMessage = l10n("errorOther")
            return false
        }
        for pair in movedPairs {
            Self.removeEmptyStagingDirectories(
                startingAt: pair.source.deletingLastPathComponent(),
                within: inbox,
                fileManager: fm
            )
        }
        clearSelectedURLs()
        Self.removeStaleIngestedDirectories(in: inbox, keeping: ingestDir, fileManager: fm)
        addSelectedURLs(claimedURLs, isStagedTemporary: true)
        ingestedShareDirectory = ingestDir
        // The busy guard above admits only .idle/.finished/.failed; reset the terminal
        // phase so the new selection is not hidden behind the previous result card.
        phase = .idle
        if let notice = parsed.notice, !notice.isEmpty {
            bannerMessage = notice
        } else if let skipped = parsed.skipped, !skipped.isEmpty {
            bannerMessage = formatMessage(
                "shareSkipped",
                args: ["count": .count(UInt64(skipped.count))]
            )
        } else {
            bannerMessage = nil
        }
        sendMode = .files
        selectedTab = .send
        return true
    }

    /// Loads and consumes any Rust-verified background expiration checkpoint saved
    /// while the app was suspended (`group.app.totaldrop.ios/Checkpoints/checkpoint.json`).
    @discardableResult
    public func restoreInterruptedCheckpointIfPresent() -> RustMobileCheckpoint? {
        guard let container = resolvedAppGroupContainer,
              let checkpoint = bgLifecycle.consumePersistedCheckpoint(
                  bridge: bridge,
                  containerRoot: container
              )
        else {
            return nil
        }
        lastInterruptedCheckpoint = checkpoint
        if (checkpoint.expiredBySystem ?? false) && !phase.isBusy {
            bannerMessage = l10n("errorStopped")
        }
        return checkpoint
    }

    nonisolated static let ingestedDirectoryPrefix = ".ingested-"
    nonisolated static let shareDirectoryPrefix = "share-"
    nonisolated static let staleShareDirectoryAge: TimeInterval = 10 * 60

    nonisolated static func referencedShareDirectories(in inbox: URL) -> Set<String> {
        let fm = FileManager.default
        let inboxPrefix = inbox.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        var candidates = ["manifest.json"]
        if let names = try? fm.contentsOfDirectory(atPath: inbox.path) {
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
                  size <= UInt64(maxShareManifestBytes),
                  let data = try? Data(contentsOf: manifestURL),
                  data.count <= maxShareManifestBytes,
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

    /// Sweeps expired unreferenced `share-*` directories inside the resolved App Group inbox.
    func sweepStaleShareDirectories() {
        guard let container = resolvedAppGroupContainer else { return }
        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        Self.removeStaleShareDirectories(in: inbox)
    }

    /// Removes orphaned `share-*` staging directories older than `staleShareDirectoryAge`
    /// that are not referenced by the current pending `manifest.json` or claimed manifests.
    nonisolated static func removeStaleShareDirectories(
        in inbox: URL,
        keeping retainedDirectories: Set<String> = [],
        now: Date = Date(),
        fileManager fm: FileManager = .default
    ) {
        let kept = retainedDirectories.union(referencedShareDirectories(in: inbox))
        guard let names = try? fm.contentsOfDirectory(atPath: inbox.path) else { return }
        for name in names where name.hasPrefix(shareDirectoryPrefix) && !kept.contains(name) {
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

    /// Removes now-empty staging directories left behind after a move, walking up
    /// to (but never removing) `inbox`.
    nonisolated static func removeEmptyStagingDirectories(
        startingAt directory: URL,
        within inbox: URL,
        fileManager fm: FileManager
    ) {
        let inboxPath = inbox.resolvingSymlinksInPath().standardizedFileURL.path
        var cursor = directory.resolvingSymlinksInPath().standardizedFileURL
        for _ in 0..<64 {
            let path = cursor.path
            guard path.hasPrefix(inboxPath + "/"),
                  let contents = try? fm.contentsOfDirectory(atPath: path),
                  contents.isEmpty
            else {
                return
            }
            guard (try? fm.removeItem(at: cursor)) != nil else { return }
            cursor = cursor.deletingLastPathComponent()
        }
    }

    /// Deletes `.ingested-*` directories from earlier ingestions (including ones left
    /// behind when the app was terminated) except the one now in use.
    nonisolated static func removeStaleIngestedDirectories(
        in inbox: URL,
        keeping current: URL,
        fileManager fm: FileManager
    ) {
        guard let names = try? fm.contentsOfDirectory(atPath: inbox.path) else { return }
        for name in names where name.hasPrefix(ingestedDirectoryPrefix) && name != current.lastPathComponent {
            try? fm.removeItem(at: inbox.appendingPathComponent(name, isDirectory: true))
        }
    }

    public func startSend() {
        guard !phase.isBusy, !selectedURLs.isEmpty else { return }
        notificationService.requestAuthorizationIfNeeded()
        let paths = selectedURLs.map(\.path)
        let handle = bridge.startSendFiles(
            paths: paths,
            config: currentTransferConfig,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
        guard handle != 0 else {
            phase = .failed(
                headline: l10n("errorOther"),
                cause: nil,
                technicalDetail: "totaldrop_mobile_session_start_send_files returned 0"
            )
            return
        }
        phase = .preparing(isText: false)
        beginSession(handle: handle, isSending: true)
        bgLifecycle.submitContinuedTransferRequest(isSending: true)
    }

    public func startSendText(_ text: String) {
        guard !phase.isBusy, !text.isEmpty else { return }
        if text.utf8.contains(0) {
            phase = .failed(
                headline: l10n("errorOther"),
                cause: nil,
                technicalDetail: "outbound text contained embedded NUL byte"
            )
            return
        }
        if let inspection = inspectSendText(text), inspection.tooLong {
            phase = .failed(
                headline: inspection.tooLongMessage ?? l10n("errorOther"),
                cause: nil,
                technicalDetail: "outbound text exceeded MAX_TEXT (\(inspection.byteLen) > \(inspection.maxBytes))"
            )
            return
        }
        notificationService.requestAuthorizationIfNeeded()
        let handle = bridge.startSendText(
            text: text,
            config: currentTransferConfig,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
        guard handle != 0 else {
            phase = .failed(
                headline: l10n("errorOther"),
                cause: nil,
                technicalDetail: "totaldrop_mobile_session_start_send_text returned 0"
            )
            return
        }
        phase = .preparing(isText: true)
        beginSession(handle: handle, isSending: true)
        bgLifecycle.submitContinuedTransferRequest(isSending: true)
    }

    public func connectToSender() {
        let code = receiveCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !phase.isBusy else { return }
        notificationService.requestAuthorizationIfNeeded()
        let handle = bridge.startReceive(
            codeOrLink: code,
            config: currentTransferConfig,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
        guard handle != 0 else {
            phase = .failed(
                headline: l10n("errorInvalidCode"),
                cause: nil,
                technicalDetail: "totaldrop_mobile_session_start_receive returned 0"
            )
            return
        }
        phase = .connecting(code: code)
        beginSession(handle: handle, isSending: false)
        bgLifecycle.submitContinuedTransferRequest(isSending: false)
    }

    public func acceptOffer(destination: URL? = nil) {
        guard activeSessionHandle != 0,
              case .incomingOffer = phase,
              !offerDecisionSubmitted
        else { return }
        let destPath: String?
        if activeOfferIsText {
            destPath = nil
        } else {
            let dir = destination ?? defaultReceiveDirectory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            destPath = dir.path
        }
        let status = bridge.acceptOffer(handle: activeSessionHandle, destDir: destPath)
        if status == 0 {
            offerDecisionSubmitted = true
            let zeroPercent = formatMessage("progressPercent", args: ["percent": .count(0)])
            phase = .transferring(
                isSending: false,
                percent: 0,
                percentText: zeroPercent,
                summaryText: "",
                words: activeVerificationWords
            )
        } else if status == -5 {
            bannerMessage = l10n("errorStorage")
        } else {
            bgLifecycle.cancelPendingRequests(taskSucceeded: false)
            phase = .failed(
                headline: l10n("errorOther"),
                cause: nil,
                technicalDetail: "totaldrop_mobile_session_accept_offer returned \(status)"
            )
            teardownActiveSession()
        }
    }

    public func declineOffer() {
        guard !offerDecisionSubmitted else { return }
        if activeSessionHandle != 0, case .incomingOffer = phase {
            offerDecisionSubmitted = true
            _ = bridge.declineOffer(handle: activeSessionHandle)
        }
        let declinedMessage = activeOfferIsText
            ? l10n("receiveTextDeclined")
            : l10n("receiveDeclined")
        bgLifecycle.cancelPendingRequests(taskSucceeded: true)
        teardownActiveSession()
        bannerMessage = declinedMessage
        phase = .idle
    }

    public func stopTransfer(expiredBySystem: Bool = false) {
        if expiredBySystem && !phase.isBusy && activeSessionHandle == 0 {
            bgLifecycle.cancelPendingRequests(
                taskSucceeded: false,
                completeActiveTask: false
            )
            return
        }
        let wasSending = activeSessionIsSending
        let doneBytes = activeDoneBytes
        let totalBytes = activeTotalBytes
        if activeSessionHandle != 0 {
            _ = bridge.stopSession(handle: activeSessionHandle)
        }
        if expiredBySystem, let container = resolvedAppGroupContainer {
            _ = bgLifecycle.persistCheckpoint(
                isSending: wasSending,
                doneBytes: doneBytes,
                totalBytes: totalBytes,
                expiredBySystem: true,
                preferredLanguages: preferredLanguages,
                numericLocale: numericLocale,
                bridge: bridge,
                containerRoot: container
            )
        }
        // On system expiration the lifecycle completes the expiring task by token.
        bgLifecycle.cancelPendingRequests(
            taskSucceeded: !expiredBySystem,
            completeActiveTask: !expiredBySystem
        )
        teardownActiveSession()
        if expiredBySystem {
            let headline = l10n("errorStopped")
            let cause = l10n("causeTimedOut")
            deliverBackgroundNotification(.interrupted(headline: headline, cause: cause))
            phase = .failed(
                headline: headline,
                cause: cause,
                technicalDetail: "BGContinuedProcessingTask expirationHandler invoked"
            )
        } else {
            phase = .idle
        }
    }

    private func deliverBackgroundNotification(_ event: TransferNotificationEvent) {
        if let payload = TransferNotificationPlanner.plan(
            event: event,
            isAppInForeground: isAppInForeground
        ) {
            notificationService.deliver(payload)
        }
    }

    private func beginSession(handle: UInt64, isSending: Bool) {
        teardownActiveSession()
        activeSessionHandle = handle
        activeSessionIsSending = isSending
        activeDoneBytes = 0
        activeTotalBytes = 0
        activeVerificationWords = []
        activeOfferIsText = false
        offerDecisionSubmitted = false
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.activeSessionHandle == handle else { return }
                let events = self.bridge.pollEvents(handle: handle)
                for ev in events {
                    self.apply(event: ev)
                    if self.activeSessionHandle != handle {
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func apply(event: RustMobileSessionEvent) {
        switch event {
        case .codeReady(
            let displayCode,
            _,
            let universalLink,
            let voiceoverSpokenCode,
            let shareMessage,
            _,
            let totalBytes,
            _,
            _,
            let isText
        ):
            activeTotalBytes = totalBytes
            phase = .waitingForPeer(
                code: displayCode,
                universalLink: universalLink,
                spokenCode: voiceoverSpokenCode,
                shareMessage: shareMessage,
                isText: isText
            )
        case .waiting:
            break
        case .connected(let words, _):
            activeVerificationWords = words
            let zeroPercent = formatMessage("progressPercent", args: ["percent": .count(0)])
            phase = .transferring(
                isSending: activeSessionIsSending,
                percent: 0,
                percentText: zeroPercent,
                summaryText: "",
                words: words
            )
        case .offerReady(
            let files,
            _,
            let totalBytes,
            let formattedSize,
            let isText,
            let headline,
            let summaryLine,
            let topLevelNames,
            _,
            let moreNamesLine,
            let hasHiddenControls,
            let words,
            _
        ):
            activeTotalBytes = totalBytes
            activeVerificationWords = words
            activeOfferIsText = isText
            offerDecisionSubmitted = false
            phase = .incomingOffer(
                files: files,
                totalBytes: totalBytes,
                formattedSize: formattedSize,
                isText: isText,
                headline: headline,
                summaryLine: summaryLine,
                words: words,
                topLevelNames: topLevelNames,
                moreNamesLine: moreNamesLine,
                hasHiddenControls: hasHiddenControls
            )
        case .progress(let doneBytes, let totalBytes, let percentValue, let percentText, _, _, let fractionText):
            activeDoneBytes = doneBytes
            activeTotalBytes = totalBytes
            phase = .transferring(
                isSending: activeSessionIsSending,
                percent: percentValue,
                percentText: percentText,
                summaryText: fractionText,
                words: activeVerificationWords
            )
        case .done(
            let filesOk,
            let filesFailed,
            _,
            let formattedBytes,
            let isText,
            let headline,
            let summaryLine,
            _,
            let placed,
            let placedPaths,
            let receivedText,
            let sanitizedText,
            let textShortened,
            let textHadHiddenControls
        ):
            let missingVerifiedText = isText && !activeSessionIsSending && (sanitizedText == nil || receivedText == nil)
            if (filesFailed > 0 && filesOk == 0) || missingVerifiedText {
                bgLifecycle.cancelPendingRequests(taskSucceeded: false)
                let failHeadline = isText
                    ? l10n("errorTextDamaged")
                    : formatMessage("sendSomeFailed", args: ["count": .count(UInt64(max(1, filesFailed)))])
                deliverBackgroundNotification(.interrupted(headline: failHeadline, cause: nil))
                phase = .failed(
                    headline: failHeadline,
                    cause: nil,
                    technicalDetail: "files_ok=\(filesOk), files_failed=\(filesFailed)"
                )
                teardownActiveSession()
                return
            }

            bgLifecycle.cancelPendingRequests(taskSucceeded: filesFailed == 0)
            let resolvedHeadline: String
            if !headline.isEmpty {
                resolvedHeadline = headline
            } else if activeSessionIsSending {
                resolvedHeadline = l10n("sendDone")
            } else {
                resolvedHeadline = isText ? l10n("receiveTextDone") : l10n("receiveDone")
            }
            let fallbackSummary = filesFailed > 0
                ? formatMessage("sendSomeFailed", args: ["count": .count(UInt64(filesFailed))])
                : formattedBytes
            let resolvedSummary = summaryLine.isEmpty ? fallbackSummary : summaryLine
            deliverBackgroundNotification(
                .completed(
                    isSending: activeSessionIsSending,
                    isText: isText,
                    headline: resolvedHeadline,
                    safeSummary: isText ? resolvedHeadline : resolvedSummary
                )
            )
            phase = .finished(
                isSending: activeSessionIsSending,
                isText: isText,
                headline: resolvedHeadline,
                message: resolvedSummary,
                rawText: receivedText,
                sanitizedText: sanitizedText,
                textShortened: textShortened,
                textHadHiddenControls: textHadHiddenControls,
                filesFailed: filesFailed,
                savedPaths: placedPaths
            )
            teardownActiveSession()
        case .declined(_, let headline):
            bgLifecycle.cancelPendingRequests(taskSucceeded: true)
            let cleanHeadline = headline.isEmpty ? l10n("errorDeclined") : headline
            deliverBackgroundNotification(.interrupted(headline: cleanHeadline, cause: nil))
            phase = .failed(
                headline: cleanHeadline,
                cause: nil,
                technicalDetail: "Offer declined by peer"
            )
            teardownActiveSession()
        case .failed(let headline, let cause, let technicalDetail):
            bgLifecycle.cancelPendingRequests(taskSucceeded: false)
            let cleanHeadline = headline.isEmpty ? l10n("errorOther") : headline
            deliverBackgroundNotification(.interrupted(headline: cleanHeadline, cause: cause))
            phase = .failed(
                headline: cleanHeadline,
                cause: cause,
                technicalDetail: technicalDetail
            )
            teardownActiveSession()
        }
    }

    private func teardownActiveSession() {
        pollTask?.cancel()
        pollTask = nil
        offerDecisionSubmitted = false
        if activeSessionHandle != 0 {
            let handle = activeSessionHandle
            activeSessionHandle = 0
            _ = bridge.destroySession(handle: handle)
        }
    }
}

#if TOTALDROP_APP_ENTRY
@main
#endif
public struct TotalDropIOSApp: App {
    @State private var model = IOSAppModel(registerBackgroundTasks: true)
    @Environment(\.scenePhase) private var scenePhase

    public init() {}

    public var body: some Scene {
        WindowGroup {
            IOSRootTabView(model: model)
                .environment(\.layoutDirection, model.layoutDirection)
                .onOpenURL { url in
                    model.handleUniversalLink(url)
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL {
                        model.handleUniversalLink(url)
                    }
                }
                .onChange(of: scenePhase, initial: true) { _, newPhase in
                    model.isAppInForeground = (newPhase == .active)
                    if newPhase == .active {
                        _ = model.ingestShareExtensionManifest()
                        model.sweepStaleShareDirectories()
                        _ = model.restoreInterruptedCheckpointIfPresent()
                    }
                }
        }
    }
}

struct IOSRootTabView: View {
    @Bindable var model: IOSAppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        TabView(selection: $model.selectedTab) {
            NavigationStack {
                SendView(model: model)
            }
            .tabItem {
                Label(model.l10n("homeSendTitle"), systemImage: "arrow.up.circle")
            }
            .tag(IOSTab.send)

            NavigationStack {
                ReceiveView(model: model)
            }
            .tabItem {
                Label(model.l10n("homeReceiveTitle"), systemImage: "arrow.down.circle")
            }
            .tag(IOSTab.receive)

            NavigationStack {
                IOSSettingsView(model: model)
            }
            .tabItem {
                Label(model.l10n("settings"), systemImage: "gearshape")
            }
            .tag(IOSTab.settings)
        }
        .safeAreaInset(edge: .top) {
            if let banner = model.bannerMessage {
                AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                    Text(banner)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(model.l10n("done")) {
                        model.bannerMessage = nil
                    }
                    .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 56 : 44)
                }
                .padding(12)
                .background(.regularMaterial)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// Switches automatically from `HStack` to `VStack` at `accessibility1`…`accessibility5`
/// so controls never clip or overlap under extreme Dynamic Type scales.
struct AdaptiveAccessibilityStack<Content: View>: View {
    let isAccessibilitySize: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if isAccessibilitySize {
            VStack(alignment: .leading, spacing: 12, content: content)
        } else {
            HStack(alignment: .center, spacing: 12, content: content)
        }
    }
}

struct IOSSettingsView: View {
    @Bindable var model: IOSAppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var rendezvousDraft: String = ""
    @State private var relayDraft: String = ""
    @State private var serverValidationError: String?
    @State private var showingPrivacyConfirm = false

    private var minTapHeight: CGFloat {
        dynamicTypeSize >= .accessibility3 ? 68 : (dynamicTypeSize.isAccessibilitySize ? 56 : 44)
    }

    var body: some View {
        Form {
            Section {
                TextField(
                    PersistedIOSSettings.defaultRendezvousServer,
                    text: $rendezvousDraft
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .environment(\.layoutDirection, .leftToRight)

                TextField(
                    PersistedIOSSettings.defaultRelayServer,
                    text: $relayDraft
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .environment(\.layoutDirection, .leftToRight)

                if let serverValidationError {
                    Text(serverValidationError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                    Button {
                        applyServerEdits()
                    } label: {
                        Text(model.l10n("settingsSave"))
                            .frame(maxWidth: .infinity, minHeight: minTapHeight)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        model.resetServersToDefault()
                        rendezvousDraft = model.rendezvousServer
                        relayDraft = model.relayServer
                        serverValidationError = nil
                    } label: {
                        Text(model.l10n("settingsServerReset"))
                            .frame(maxWidth: .infinity, minHeight: minTapHeight)
                    }
                    .buttonStyle(.bordered)
                }
            } header: {
                Text(model.l10n("settingsServer"))
            } footer: {
                Text(model.l10n("settingsServerHelp"))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Toggle(
                    model.l10n("privacyMode"),
                    isOn: Binding(
                        get: { model.privacyMode },
                        set: { wantsOn in
                            if wantsOn && !model.privacyMode {
                                showingPrivacyConfirm = true
                            } else if !wantsOn && model.privacyMode {
                                _ = model.saveSettings(privacyMode: false)
                            }
                        }
                    )
                )
                .frame(minHeight: minTapHeight)

                Text(model.l10n("privacyModeHint"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(model.l10n("settingsPrivacyBody"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(model.l10n("settingsPrivacy"))
            }

            Section {
                Text(model.l10n("settingsWordsEnglish"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(model.l10n("settingsAboutBody"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if model.uiBundle.isDraft {
                    Text(model.l10n("draftTranslation"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let version = model.versionInfo {
                    Text(
                        model.formatMessage(
                            "settingsVersion",
                            args: ["version": .text("\(version.appVersion) (\(version.bundleVersion))")]
                        )
                    )
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text(model.l10n("settingsAbout"))
            }
        }
        .navigationTitle(model.l10n("settings"))
        .onAppear {
            rendezvousDraft = model.rendezvousServer
            relayDraft = model.relayServer
        }
        .alert(model.l10n("privacyModeConfirmTitle"), isPresented: $showingPrivacyConfirm) {
            Button(model.l10n("privacyModeTurnOn")) {
                _ = model.saveSettings(privacyMode: true)
            }
            Button(model.l10n("cancel"), role: .cancel) {}
        } message: {
            Text(model.l10n("privacyModeConfirmBody"))
        }
    }

    private func applyServerEdits() {
        switch model.saveSettings(rendezvous: rendezvousDraft, relay: relayDraft) {
        case .saved(let normalized):
            rendezvousDraft = normalized.rendezvousServer
            relayDraft = normalized.relayServer
            serverValidationError = nil
        case .invalidRendezvousURL, .invalidRelayURL:
            serverValidationError = model.l10n("settingsServerInvalid")
        }
    }
}

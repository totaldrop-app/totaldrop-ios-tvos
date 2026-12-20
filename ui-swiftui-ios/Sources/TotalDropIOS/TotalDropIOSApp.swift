// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import BackgroundTasks
import Foundation
import Observation
import SwiftUI

/// Primary tabs in the iOS and iPadOS SwiftUI interface.
public enum IOSTab: String, CaseIterable, Identifiable, Sendable {
    case send
    case receive
    case settings

    public var id: String { rawValue }
}

/// Transfer lifecycle state on iOS and iPadOS, driven live by `totaldrop-apple-mobile-ffi`.
public enum IOSTransferPhase: Equatable, Sendable {
    case idle
    case preparing(isText: Bool)
    case waitingForPeer(code: String, universalLink: String, spokenCode: String, shareMessage: String)
    case connecting(code: String)
    case incomingOffer(
        files: Int,
        totalBytes: UInt64,
        formattedSize: String,
        isText: Bool,
        words: [String],
        topLevelNames: [String],
        hasHiddenControls: Bool
    )
    case transferring(isSending: Bool, percent: Int, summaryText: String, words: [String])
    case finished(
        message: String,
        receivedText: String?,
        fullReceivedText: String?,
        textShortened: Bool,
        filesFailed: Int,
        placedFiles: [String]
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
        case .transferring(let isSending, _, _, _):
            return isSending ? "active_send" : "active_receive"
        }
    }
}

/// Minimal completion interface satisfied by `BGTask` on iOS and mock tasks in tests.
protocol BackgroundTaskCompletable: AnyObject {
    func setTaskCompleted(success: Bool)
}

#if os(iOS)
extension BGTask: BackgroundTaskCompletable {}
#endif

/// Thread-safe holder for the active background task so launch, expiration, and
/// cancellation callbacks can store and finish it synchronously on any queue
/// without racing an asynchronous `Task { @MainActor in ... }` hop.
final class ActiveBGTaskSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var entry: (token: UUID, task: any BackgroundTaskCompletable)?

    @discardableResult
    func store(_ task: any BackgroundTaskCompletable) -> UUID {
        let token = UUID()
        let superseded: (any BackgroundTaskCompletable)?
        lock.lock()
        superseded = entry?.task
        entry = (token, task)
        lock.unlock()
        superseded?.setTaskCompleted(success: false)
        return token
    }

    @discardableResult
    func completeCurrent(success: Bool) -> Bool {
        let current: (any BackgroundTaskCompletable)?
        lock.lock()
        current = entry?.task
        entry = nil
        lock.unlock()
        guard let current else { return false }
        current.setTaskCompleted(success: success)
        return true
    }

    @discardableResult
    func complete(token: UUID, success: Bool) -> Bool {
        let matched: (any BackgroundTaskCompletable)?
        lock.lock()
        if entry?.token == token {
            matched = entry?.task
            entry = nil
        } else {
            matched = nil
        }
        lock.unlock()
        guard let matched else { return false }
        matched.setTaskCompleted(success: success)
        return true
    }

    func isCurrent(token: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entry?.token == token
    }

    func resetForTesting() {
        lock.lock()
        entry = nil
        lock.unlock()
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

/// Coordinates `BGContinuedProcessingTask` (iOS 26+) and `BGProcessingTask` fallback
/// so active transfers started by the user continue across app switches and screen lock.
@MainActor
public final class BackgroundTransferLifecycle {
    public static let taskIdentifier = "app.totaldrop.ios.transfer"
    public static let shared = BackgroundTransferLifecycle()
    private static var registered = false
    private var currentHandler: (@MainActor () -> Void)?
    nonisolated let activeTaskSlot = ActiveBGTaskSlot()

    public init() {}

    nonisolated func handleTaskLaunch(
        _ task: any BackgroundTaskCompletable,
        installExpirationHandler: (@escaping @Sendable () -> Void) -> Void
    ) {
        // Store the task synchronously on the launch queue before installing the
        // expiration handler so immediate expiration never sees `nil`, and capture
        // only the `Sendable` UUID token across actor boundaries.
        let token = activeTaskSlot.store(task)
        installExpirationHandler { [weak self] in
            guard let lifecycle = self else { return }
            Task { @MainActor in
                guard lifecycle.activeTaskSlot.isCurrent(token: token) else { return }
                // The handler stops the session without completing "the current"
                // task; only the expiring token is completed here, so a replacement
                // task stored concurrently on the launch queue is never finished.
                lifecycle.currentHandler?()
                lifecycle.activeTaskSlot.complete(token: token, success: false)
            }
        }
    }

    public func setSystemExpirationHandler(_ onSystemExpiration: @escaping @MainActor () -> Void) {
        currentHandler = onSystemExpiration
    }

    nonisolated static func makeLaunchHandler<T: BackgroundTaskCompletable>(
        for lifecycle: BackgroundTransferLifecycle,
        installExpiration: @escaping @Sendable (T, @escaping @Sendable () -> Void) -> Void
    ) -> @Sendable (T) -> Void {
        { @Sendable task in
            lifecycle.handleTaskLaunch(task) { onExpire in
                installExpiration(task, onExpire)
            }
        }
    }

    #if os(iOS)
    nonisolated static func makeBGTaskLaunchHandler(
        for lifecycle: BackgroundTransferLifecycle
    ) -> @Sendable (BGTask) -> Void {
        { @Sendable task in
            lifecycle.handleTaskLaunch(task) { onExpire in
                task.expirationHandler = onExpire
            }
        }
    }
    #endif

    public func register(onSystemExpiration: @escaping @MainActor () -> Void) {
        currentHandler = onSystemExpiration
        #if os(iOS)
        guard !Self.registered else { return }
        Self.registered = true
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.taskIdentifier,
            using: nil,
            launchHandler: Self.makeBGTaskLaunchHandler(for: self)
        )
        #endif
    }

    public func submitContinuedTransferRequest(isSending: Bool) {
        #if os(iOS)
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
        #endif
        _ = isSending
    }

    public func finishActiveTask(success: Bool = true) {
        activeTaskSlot.completeCurrent(success: success)
    }

    /// Cancels queued requests and, unless `completeActiveTask` is false, completes
    /// the active task. The system-expiration path passes false because it completes
    /// the expiring task by its own token.
    public func cancelPendingRequests(taskSucceeded: Bool = true, completeActiveTask: Bool = true) {
        #if os(iOS)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        #endif
        if completeActiveTask {
            finishActiveTask(success: taskSucceeded)
        }
    }
}

/// Main `@Observable` state model for iOS and iPadOS backed by live Rust FFI.
@Observable
@MainActor
public final class IOSAppModel {
    public nonisolated static let appGroupID = "group.app.totaldrop.ios"

    public var selectedTab: IOSTab = .send
    public var selectedURLs: [URL] = []
    public var strongerCode: Bool = false
    public var receiveCodeInput: String = ""
    public var phase: IOSTransferPhase = .idle
    public var bannerMessage: String?

    public var rendezvousServer: String = "wss://rendezvous.totaldrop.app"
    public var relayServer: String = "wss://relay.totaldrop.app/v0/relay"
    public var stunServer: String = "stun.cloudflare.com:3478"
    public var privacyMode: Bool = false
    public var layoutDirection: LayoutDirection = .leftToRight
    public var uiBundle: RustMobileUIBundle
    public var versionInfo: RustMobileVersionInfo?

    private let bridge: any MobileBridgeProtocol
    let bgLifecycle: BackgroundTransferLifecycle
    private let securityScopes = SecurityScopeTracker()
    private let sessionOwner: ActiveSessionOwner
    private var activeSessionHandle: UInt64 {
        get { sessionOwner.handle }
        set { sessionOwner.handle = newValue }
    }
    /// Private per-ingestion copy of shared files (`SharedInbox/.ingested-<UUID>`).
    @ObservationIgnored private var ingestedShareDirectory: URL?
    private var activeSessionIsSending: Bool = false
    private var activeVerificationWords: [String] = []
    private var activeOfferIsText: Bool = false
    private var offerDecisionSubmitted: Bool = false
    private var pollTask: Task<Void, Never>?

    public init(
        bridge: any MobileBridgeProtocol = LiveRustMobileBridge(),
        preferredLanguages: [String] = Locale.preferredLanguages,
        numericLocale: String? = Locale.current.identifier,
        registerBackgroundTasks: Bool = false,
        backgroundLifecycle: BackgroundTransferLifecycle? = nil
    ) {
        self.bridge = bridge
        self.sessionOwner = ActiveSessionOwner(bridge: bridge)
        self.bgLifecycle = backgroundLifecycle
            ?? (registerBackgroundTasks ? .shared : BackgroundTransferLifecycle())
        let langs = preferredLanguages.isEmpty ? ["en"] : preferredLanguages
        let bundle = bridge.loadUIBundle(preferredLanguages: langs, numericLocale: numericLocale)
        self.uiBundle = bundle
        self.versionInfo = bridge.versionInfo()
        self.layoutDirection = bundle.isRtl ? .rightToLeft : .leftToRight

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
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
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


    public func l10n(_ key: String, fallback: String) -> String {
        uiBundle.text(key, fallback: fallback)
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

    public func addImportedURLs(_ urls: [URL]) {
        for url in urls {
            guard !selectedURLs.contains(url) else { continue }
            securityScopes.acquire(url)
            selectedURLs.append(url)
        }
    }

    public func removeSelectedURL(_ url: URL) {
        selectedURLs.removeAll { $0 == url }
        securityScopes.release(url)
    }

    public func clearSelectedURLs() {
        selectedURLs.removeAll()
        securityScopes.releaseAll()
        if let dir = ingestedShareDirectory {
            ingestedShareDirectory = nil
            try? FileManager.default.removeItem(at: dir)
        }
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
        let langs = Locale.preferredLanguages.isEmpty ? ["en"] : Locale.preferredLanguages
        let routed = bridge.handleURL(
            rawURL: url.absoluteString,
            activity: phase.activitySlug,
            preferredLanguages: langs,
            numericLocale: Locale.current.identifier
        )
        guard let routed, routed.ok else {
            bannerMessage = l10n("errorBadCode", fallback: "That link does not hold a valid TotalDrop code.")
            return
        }
        switch routed.outcome {
        case "connect_receive":
            guard let code = routed.displayCode, !code.isEmpty else {
                bannerMessage = l10n("errorBadCode", fallback: "That link does not hold a valid TotalDrop code.")
                return
            }
            bannerMessage = nil
            if !phase.isBusy {
                phase = .idle
            }
            selectedTab = .receive
            receiveCodeInput = code
        case "busy":
            bannerMessage = routed.message
                ?? l10n("linkBusy", fallback: "Finish or stop what is on the screen, then open the link again.")
        default:
            bannerMessage = l10n("errorBadCode", fallback: "That link does not hold a valid TotalDrop code.")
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
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let extracted = bridge.extractClipboardCode(trimmed),
           extracted.ok,
           let code = extracted.displayCode,
           !code.isEmpty
        {
            return code
        }
        return trimmed
    }

    public func displayFilename(for url: URL) -> String {
        let raw = url.lastPathComponent.precomposedStringWithCanonicalMapping
        if let res = bridge.sanitizeFilename(raw), res.ok {
            return res.sanitized
        }
        return Self.sanitizeUntrustedText(raw)
    }

    /// Reads and path-confinement validates staged files written to `group.app.totaldrop.ios`
    /// by `ShareExtension` using `totaldrop_mobile_parse_share_manifest_json` plus per-entry
    /// on-disk confinement verification under `SharedInbox`.
    public func ingestShareExtensionManifest() {
        let fm = FileManager.default
        guard let container = fm.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) else {
            return
        }
        ingestShareExtensionManifest(in: container, fileManager: fm)
    }

    func ingestShareExtensionManifest(in container: URL, fileManager fm: FileManager = .default) {
        guard !phase.isBusy else {
            bannerMessage = l10n(
                "shareBusy",
                fallback: "A transfer is still running. Wait for it to finish or stop it, then share again."
            )
            return
        }
        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        let manifestURL = inbox.appendingPathComponent("manifest.json", isDirectory: false)
        guard let attrs = try? fm.attributesOfItem(atPath: manifestURL.path),
              let fileType = attrs[.type] as? FileAttributeType
        else {
            return
        }
        let maxManifestBytes: UInt64 = 4 * 1024 * 1024
        guard fileType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size <= maxManifestBytes
        else {
            try? fm.removeItem(at: manifestURL)
            bannerMessage = l10n("errorOther", fallback: "The shared items could not be verified and were ignored.")
            return
        }
        let claimedURL = inbox.appendingPathComponent(".manifest-consuming-\(UUID().uuidString).json", isDirectory: false)
        do {
            try fm.moveItem(at: manifestURL, to: claimedURL)
        } catch {
            return
        }
        defer {
            try? fm.removeItem(at: claimedURL)
        }
        guard let rawJSON = try? String(contentsOf: claimedURL, encoding: .utf8),
              let parsed = bridge.parseShareManifest(
                  manifestJSON: rawJSON,
                  appGroupRoot: container.path
              ),
              parsed.ok
        else {
            bannerMessage = l10n("errorOther", fallback: "The shared items could not be verified and were ignored.")
            return
        }
        let entries = parsed.entries ?? []
        if parsed.rejectedBusy == true && !entries.isEmpty {
            bannerMessage = l10n("errorOther", fallback: "The shared items could not be verified and were ignored.")
            return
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
                bannerMessage = l10n("errorOther", fallback: "The shared items could not be verified and were ignored.")
                return
            }
            let confinedPath = confinedURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard confinedPath.hasPrefix(inboxPrefix),
                let firstRelComponent = confinedPath
                    .dropFirst(inboxPrefix.count)
                    .split(separator: "/", maxSplits: 1)
                    .first,
                !firstRelComponent.hasPrefix(Self.ingestedDirectoryPrefix)
            else {
                bannerMessage = l10n("errorOther", fallback: "The shared items could not be verified and were ignored.")
                return
            }
            validatedURLs.append(confinedURL)
        }
        guard !validatedURLs.isEmpty else {
            if let notice = parsed.notice, !notice.isEmpty {
                bannerMessage = notice
            }
            return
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
            bannerMessage = l10n("errorOther", fallback: "The shared items could not be verified and were ignored.")
            return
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
        selectedURLs = claimedURLs
        ingestedShareDirectory = ingestDir
        // The busy guard above admits only .idle/.finished/.failed; reset the terminal
        // phase so the new selection is not hidden behind the previous result card.
        phase = .idle
        if let notice = parsed.notice, !notice.isEmpty {
            bannerMessage = notice
        } else {
            bannerMessage = nil
        }
        selectedTab = .send
    }

    nonisolated static let ingestedDirectoryPrefix = ".ingested-"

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
        let paths = selectedURLs.map(\.path)
        let langs = Locale.preferredLanguages.isEmpty ? ["en"] : Locale.preferredLanguages
        let handle = bridge.startSendFiles(
            paths: paths,
            config: currentTransferConfig,
            preferredLanguages: langs,
            numericLocale: Locale.current.identifier
        )
        guard handle != 0 else {
            phase = .failed(
                headline: l10n("errorOther", fallback: "Could not start sending."),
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
        let langs = Locale.preferredLanguages.isEmpty ? ["en"] : Locale.preferredLanguages
        let handle = bridge.startSendText(
            text: text,
            config: currentTransferConfig,
            preferredLanguages: langs,
            numericLocale: Locale.current.identifier
        )
        guard handle != 0 else {
            phase = .failed(
                headline: l10n("errorOther", fallback: "Could not start sending text."),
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
        let langs = Locale.preferredLanguages.isEmpty ? ["en"] : Locale.preferredLanguages
        let handle = bridge.startReceive(
            codeOrLink: code,
            config: currentTransferConfig,
            preferredLanguages: langs,
            numericLocale: Locale.current.identifier
        )
        guard handle != 0 else {
            phase = .failed(
                headline: l10n("errorBadCode", fallback: "That code is not valid."),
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
            phase = .transferring(
                isSending: false,
                percent: 0,
                summaryText: "",
                words: activeVerificationWords
            )
        } else if status == -5 {
            bannerMessage = l10n("errorOther", fallback: "Selected destination folder is not writable.")
        } else {
            phase = .failed(
                headline: l10n("errorOther", fallback: "Could not accept the incoming transfer."),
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
        bgLifecycle.cancelPendingRequests(taskSucceeded: true)
        teardownActiveSession()
        phase = .idle
    }

    public func stopTransfer(expiredBySystem: Bool = false) {
        if activeSessionHandle != 0 {
            _ = bridge.stopSession(handle: activeSessionHandle)
        }
        // On system expiration the lifecycle completes the expiring task by token.
        bgLifecycle.cancelPendingRequests(
            taskSucceeded: !expiredBySystem,
            completeActiveTask: !expiredBySystem
        )
        teardownActiveSession()
        if expiredBySystem {
            phase = .failed(
                headline: "Transfer paused in the background.",
                cause: "iOS reclaimed background execution time before completion.",
                technicalDetail: "BGContinuedProcessingTask expirationHandler invoked"
            )
        } else {
            phase = .idle
        }
    }

    private func beginSession(handle: UInt64, isSending: Bool) {
        teardownActiveSession()
        activeSessionHandle = handle
        activeSessionIsSending = isSending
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
            _,
            _,
            _,
            _
        ):
            phase = .waitingForPeer(
                code: displayCode,
                universalLink: universalLink,
                spokenCode: voiceoverSpokenCode,
                shareMessage: shareMessage
            )
        case .waiting:
            break
        case .connected(let words, _):
            activeVerificationWords = words
            phase = .transferring(
                isSending: activeSessionIsSending,
                percent: 0,
                summaryText: "",
                words: words
            )
        case .offerReady(
            let files,
            _,
            let totalBytes,
            let formattedSize,
            let isText,
            _,
            _,
            let topLevelNames,
            _,
            _,
            let hasHiddenControls,
            let words,
            _
        ):
            activeVerificationWords = words
            activeOfferIsText = isText
            offerDecisionSubmitted = false
            phase = .incomingOffer(
                files: files,
                totalBytes: totalBytes,
                formattedSize: formattedSize,
                isText: isText,
                words: words,
                topLevelNames: topLevelNames,
                hasHiddenControls: hasHiddenControls
            )
        case .progress(_, _, let percentValue, _, _, _, let fractionText):
            phase = .transferring(
                isSending: activeSessionIsSending,
                percent: percentValue,
                summaryText: fractionText,
                words: activeVerificationWords
            )
        case .done(
            let filesOk,
            let filesFailed,
            _,
            let formattedBytes,
            let isText,
            let savedTo,
            let placed,
            let receivedText,
            let sanitizedText,
            let textShortened,
            _
        ):
            let missingVerifiedText = isText && !activeSessionIsSending && (sanitizedText == nil || receivedText == nil)
            if (filesFailed > 0 && filesOk == 0) || missingVerifiedText {
                bgLifecycle.cancelPendingRequests(taskSucceeded: false)
                phase = .failed(
                    headline: l10n("errorVerifyFailed", fallback: "Verification failed — nothing was saved."),
                    cause: "Integrity verification failed for \(filesFailed) item(s). Unverified data was discarded.",
                    technicalDetail: "files_ok=\(filesOk), files_failed=\(filesFailed)"
                )
                teardownActiveSession()
                return
            }

            bgLifecycle.cancelPendingRequests(taskSucceeded: filesFailed == 0)
            let summary: String
            if filesFailed > 0 {
                if let savedTo, !savedTo.isEmpty {
                    summary = "Partially completed: \(filesOk) file(s) verified, \(filesFailed) failed verification (\(formattedBytes)) in \(savedTo)."
                } else {
                    summary = "Partially completed: \(filesOk) file(s) verified, \(filesFailed) failed verification (\(formattedBytes))."
                }
            } else if isText {
                summary = activeSessionIsSending
                    ? "Text sent and verified (\(formattedBytes))."
                    : "Text received and verified (\(formattedBytes))."
            } else if let savedTo, !savedTo.isEmpty {
                summary = "Received \(filesOk) file(s) (\(formattedBytes)) in \(savedTo)."
            } else {
                summary = "Sent \(filesOk) file(s) (\(formattedBytes)) and verified."
            }
            phase = .finished(
                message: summary,
                receivedText: sanitizedText,
                fullReceivedText: receivedText,
                textShortened: textShortened,
                filesFailed: filesFailed,
                placedFiles: placed
            )
            teardownActiveSession()
        case .declined(_, let headline):
            bgLifecycle.cancelPendingRequests()
            phase = .failed(headline: headline, cause: nil, technicalDetail: "Offer declined by peer")
            teardownActiveSession()
        case .failed(let headline, let cause, let technicalDetail):
            bgLifecycle.cancelPendingRequests(taskSucceeded: false)
            phase = .failed(headline: headline, cause: cause, technicalDetail: technicalDetail)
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
                Label("Send", systemImage: "arrow.up.circle")
            }
            .tag(IOSTab.send)

            NavigationStack {
                ReceiveView(model: model)
            }
            .tabItem {
                Label("Receive", systemImage: "arrow.down.circle")
            }
            .tag(IOSTab.receive)

            NavigationStack {
                IOSSettingsView(model: model)
            }
            .tabItem {
                Label("Settings", systemImage: "gearshape")
            }
            .tag(IOSTab.settings)
        }
        .safeAreaInset(edge: .top) {
            if let banner = model.bannerMessage {
                AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                    Text(banner)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Dismiss") {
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

    var body: some View {
        Form {
            Section("Rendezvous Server") {
                TextField("wss://rendezvous.totaldrop.app", text: $model.rendezvousServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Section("Relay Server") {
                TextField("wss://relay.totaldrop.app/v0/relay", text: $model.relayServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Section("Privacy") {
                Toggle("Hide my address from the other device", isOn: $model.privacyMode)
                Text("Everything goes through the relay so the other device never sees your IP address. Files stay end-to-end encrypted.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let version = model.versionInfo {
                Section("About") {
                    LabeledContent("Version", value: "\(version.appVersion) (\(version.bundleVersion))")
                    LabeledContent("Core", value: version.coreVersion)
                }
            }
        }
        .navigationTitle("Settings")
    }
}

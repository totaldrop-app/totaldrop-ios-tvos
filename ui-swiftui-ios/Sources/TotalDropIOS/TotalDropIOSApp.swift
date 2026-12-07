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

/// Transfer lifecycle state on iOS and iPadOS, synchronized with `totaldrop-apple-mobile-bridge`.
public enum IOSTransferPhase: Equatable, Sendable {
    case idle
    case waitingForPeer(code: String, universalLink: String, spokenCode: String)
    case connecting(code: String)
    case incomingOffer(files: Int, totalBytes: UInt64, words: [String], topLevelNames: [String])
    case transferring(isSending: Bool, percent: Int, summaryText: String, words: [String])
    case finished(message: String)
    case failed(headline: String, cause: String?, technicalDetail: String)

    public var isBusy: Bool {
        switch self {
        case .idle, .finished, .failed:
            return false
        case .waitingForPeer, .connecting, .incomingOffer, .transferring:
            return true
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

/// Coordinates `BGContinuedProcessingTask` (iOS 26+) and `BGProcessingTask` fallback
/// so active transfers started by the user continue across app switches and screen lock.
@MainActor
public final class BackgroundTransferLifecycle {
    public static let taskIdentifier = "app.totaldrop.ios.transfer"

    private static var registered = false
    private static var currentHandler: (@MainActor () -> Void)?
    nonisolated static let activeTaskSlot = ActiveBGTaskSlot()

    public init() {}

    nonisolated static func handleTaskLaunch(
        _ task: any BackgroundTaskCompletable,
        installExpirationHandler: (@escaping @Sendable () -> Void) -> Void
    ) {
        // Store the task synchronously on the launch queue before installing the
        // expiration handler so immediate expiration never sees `nil`, and capture
        // only the `Sendable` UUID token across actor boundaries.
        let token = Self.activeTaskSlot.store(task)
        installExpirationHandler {
            Task { @MainActor in
                guard Self.activeTaskSlot.isCurrent(token: token) else { return }
                Self.currentHandler?()
                Self.activeTaskSlot.complete(token: token, success: false)
            }
        }
    }

    public func register(onSystemExpiration: @escaping @MainActor () -> Void) {
        Self.currentHandler = onSystemExpiration
        #if os(iOS)
        guard !Self.registered else { return }
        Self.registered = true
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.taskIdentifier,
            using: nil
        ) { task in
            Self.handleTaskLaunch(task) { onExpire in
                task.expirationHandler = onExpire
            }
        }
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
        Self.finishActiveTask(success: success)
    }

    private static func finishActiveTask(success: Bool) {
        Self.activeTaskSlot.completeCurrent(success: success)
    }

    public func cancelPendingRequests(taskSucceeded: Bool = true) {
        #if os(iOS)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        #endif
        Self.finishActiveTask(success: taskSucceeded)
    }
}

/// Main `@Observable` state model for iOS and iPadOS.
@Observable
@MainActor
public final class IOSAppModel {
    public static let appGroupID = "group.app.totaldrop.ios"

    public var selectedTab: IOSTab = .send
    public var selectedURLs: [URL] = []
    public var strongerCode: Bool = false
    public var receiveCodeInput: String = ""
    public var phase: IOSTransferPhase = .idle
    public var bannerMessage: String?

    public var rendezvousServer: String = "wss://rendezvous.totaldrop.app"
    public var privacyMode: Bool = false
    public var layoutDirection: LayoutDirection = .leftToRight

    private let bgLifecycle = BackgroundTransferLifecycle()

    public init() {
        let lang = Locale.current.language.languageCode?.identifier ?? "en"
        if ["ar", "fa", "he", "ur"].contains(lang) {
            self.layoutDirection = .rightToLeft
        }
        bgLifecycle.register { [weak self] in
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

    /// Parses an incoming Universal Link (`https://totaldrop.app/r#<code>`) or `totaldrop://r/<code>`.
    public func handleUniversalLink(_ url: URL) {
        if url.scheme?.lowercased() == "totaldrop",
           url.host?.lowercased() == "share-extension"
        {
            ingestShareExtensionManifest()
            return
        }
        guard let code = Self.parseLinkCode(url) else {
            bannerMessage = "That link does not hold a valid TotalDrop code."
            return
        }
        guard !phase.isBusy else {
            bannerMessage = "Finish or stop what is on the screen, then open the link again."
            return
        }
        selectedTab = .receive
        receiveCodeInput = code
        connectToSender()
    }

    public static func parseLinkCode(_ url: URL) -> String? {
        let raw = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.utf8.count <= 1024 else { return nil }

        let tail: String
        if let s = raw.droppingPrefix("https://totaldrop.app/r#")
            ?? raw.droppingPrefix("http://totaldrop.app/r#")
            ?? raw.droppingPrefix("totaldrop://r/")
            ?? raw.droppingPrefix("totaldrop:")
        {
            tail = s.removingPercentEncoding ?? s
        } else {
            return nil
        }

        let tokens = tail
            .lowercased()
            .split(whereSeparator: { $0 == "-" || $0.isWhitespace })
            .map(String.init)
        guard (3...4).contains(tokens.count),
              let first = tokens.first,
              let nameplate = UInt32(first),
              nameplate > 0
        else {
            return nil
        }
        let words = tokens.dropFirst()
        guard words.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isLetter) }) else {
            return nil
        }
        return ([String(nameplate)] + words).joined(separator: "-")
    }

    public static func spokenVoiceOverCode(_ code: String) -> String {
        code.split(separator: "-").joined(separator: ", ")
    }

    /// Reads staged files written to `group.app.totaldrop.ios` by `ShareExtension`,
    /// enforcing size limits, App Group confinement, Bidi/control sanitization, and atomic deletion.
    public func ingestShareExtensionManifest() {
        guard !phase.isBusy else {
            bannerMessage = "A transfer is still running. Wait for it to finish or stop it, then share again."
            return
        }
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) else {
            return
        }
        switch Self.consumeShareExtensionManifest(in: container) {
        case .missing:
            return
        case .rejected:
            bannerMessage = "The shared items could not be verified and were ignored."
            return
        case .valid(let stagedURLs, let sanitizedNotice):
            selectedURLs = stagedURLs
            if let notice = sanitizedNotice {
                bannerMessage = notice
            }
            selectedTab = .send
        }
    }

    public func startSend() {
        guard !phase.isBusy, !selectedURLs.isEmpty else { return }
        let code = strongerCode ? "7-harbor-rocket-meadow" : "7-harbor-rocket"
        phase = .waitingForPeer(
            code: code,
            universalLink: "https://totaldrop.app/r#\(code)",
            spokenCode: Self.spokenVoiceOverCode(code)
        )
        bgLifecycle.submitContinuedTransferRequest(isSending: true)
    }

    public func connectToSender() {
        let code = receiveCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !phase.isBusy else { return }
        phase = .connecting(code: code)
        bgLifecycle.submitContinuedTransferRequest(isSending: false)
    }

    public func stopTransfer(expiredBySystem: Bool = false) {
        bgLifecycle.cancelPendingRequests(taskSucceeded: !expiredBySystem)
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
}

private extension String {
    func droppingPrefix(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        return String(dropFirst(prefix.count))
    }
}

@main
public struct TotalDropIOSApp: App {
    @State private var model = IOSAppModel()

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
            Section("Privacy") {
                Toggle("Hide my address from the other device", isOn: $model.privacyMode)
                Text("Everything goes through the relay so the other device never sees your IP address. Files stay end-to-end encrypted.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .navigationTitle("Settings")
    }
}

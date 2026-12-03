// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import BackgroundTasks
import Foundation
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Primary navigation sections in the Universal iOS and iPadOS SwiftUI interface.
public enum IOSTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case send
    case receive
    case settings

    public var id: String { rawValue }
}

/// Payload mode on the Send screen (files/folders or inline text).
public enum IOSSendMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case files
    case text

    public var id: String { rawValue }
}

/// Transfer lifecycle state on iOS and iPadOS, driven live by `totaldrop-apple-mobile-ffi`.
public enum IOSTransferPhase: Equatable, Sendable {
    case idle
    case waitingForPeer(code: String, universalLink: String, spokenCode: String, shareMessage: String)
    case connecting(code: String)
    case incomingOffer(
        files: Int,
        totalBytes: UInt64,
        formattedSize: String,
        headline: String,
        summaryLine: String,
        moreNamesLine: String?,
        isText: Bool,
        words: [String],
        topLevelNames: [String],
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
        message: String,
        isText: Bool,
        receivedText: String?,
        displayText: String?,
        textShortened: Bool,
        textHadHiddenControls: Bool
    )
    case failed(headline: String, cause: String?, technicalDetail: String)

    public var isBusy: Bool {
        switch self {
        case .idle, .finished, .failed:
            return false
        case .waitingForPeer, .connecting, .incomingOffer, .transferring:
            return true
        }
    }

    public var activitySlug: String {
        switch self {
        case .idle, .finished, .failed:
            return "idle"
        case .waitingForPeer:
            return "active_send"
        case .connecting:
            return "active_receive"
        case .incomingOffer:
            return "awaiting_user_decision"
        case .transferring(let isSending, _, _, _, _):
            return isSending ? "active_send" : "active_receive"
        }
    }

    public var koseMarkState: KoseMarkState {
        switch self {
        case .idle, .failed:
            return .resting
        case .waitingForPeer, .connecting, .incomingOffer, .transferring:
            return .active
        case .finished:
            return .done
        }
    }
}

/// Coordinates active transfer ownership across iPadOS multi-window scenes
/// (`UIApplicationSupportsMultipleScenes = true`) so a second window never
/// silently starts a conflicting transfer or clobbers the active background task.
@MainActor
public final class ActiveTransferCoordinator {
    public static let shared = ActiveTransferCoordinator()
    public private(set) var activeWindowID: UUID?

    public init() {}

    public func tryClaim(windowID: UUID) -> Bool {
        if let current = activeWindowID, current != windowID {
            return false
        }
        activeWindowID = windowID
        return true
    }

    public func release(windowID: UUID) {
        if activeWindowID == windowID {
            activeWindowID = nil
        }
    }

    public func isBusyInAnotherWindow(windowID: UUID) -> Bool {
        guard let current = activeWindowID else { return false }
        return current != windowID
    }
}

#if os(iOS)
private final class UncheckedBGTaskBox: @unchecked Sendable {
    let task: BGTask

    init(_ task: BGTask) {
        self.task = task
    }
}
#endif

/// Coordinates `BGContinuedProcessingTask` (iOS 26+) and `BGProcessingTask` fallback
/// so active transfers started by the user continue across app switches and screen lock.
@MainActor
public final class BackgroundTransferLifecycle {
    public static let taskIdentifier = "app.totaldrop.ios.transfer"
    private static var registeredIdentifiers: Set<String> = []

    private var activeStopCallback: (@MainActor () -> Void)?

    public init() {}

    private func invokeSystemExpiration() {
        activeStopCallback?()
    }

    public func register(onSystemExpiration: @escaping @MainActor () -> Void) {
        self.activeStopCallback = onSystemExpiration
        #if os(iOS)
        guard !Self.registeredIdentifiers.contains(Self.taskIdentifier) else {
            return
        }
        Self.registeredIdentifiers.insert(Self.taskIdentifier)
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.taskIdentifier,
            using: nil
        ) { [weak self] task in
            let box = UncheckedBGTaskBox(task)
            let owner = self
            box.task.expirationHandler = {
                box.task.setTaskCompleted(success: false)
                Task { @MainActor in
                    owner?.invokeSystemExpiration()
                }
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

    public func cancelPendingRequests() {
        #if os(iOS)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        #endif
    }
}

/// Main `@Observable` state model for Universal iOS and iPadOS backed by live Rust FFI.
@Observable
@MainActor
public final class IOSAppModel {
    public static let appGroupID = "group.app.totaldrop.ios"
    public static let defaultRendezvousServer = "wss://rendezvous.totaldrop.app"
    public static let defaultRelayServer = "wss://relay.totaldrop.app"
    public static let defaultStunServer = "stun.cloudflare.com:3478"
    /// Maximum inline text payload size matching `totaldrop_core::MAX_TEXT` (`1 << 20`, 1 MiB).
    public static let maxInlineTextBytes: Int = 1 << 20

    public let windowID: UUID
    public var selectedTab: IOSTab = .send
    public var sendMode: IOSSendMode = .files
    public var selectedURLs: [URL] = []
    public var sendTextDraft: String = ""
    public var strongerCode: Bool = false
    public var receiveCodeInput: String = ""
    public var phase: IOSTransferPhase = .idle
    public var bannerMessage: String?
    public var filePickerRequestToken: Int = 0

    public var rendezvousServer: String = IOSAppModel.defaultRendezvousServer
    public var relayServer: String = IOSAppModel.defaultRelayServer
    public var stunServer: String = IOSAppModel.defaultStunServer
    public var privacyMode: Bool = false
    public var layoutDirection: LayoutDirection = .leftToRight
    public var uiBundle: RustMobileUIBundle
    public var versionInfo: RustMobileVersionInfo?

    private let bridge: any MobileBridgeProtocol
    private let coordinator: ActiveTransferCoordinator
    private let bgLifecycle = BackgroundTransferLifecycle()
    private let preferredLanguages: [String]
    private let numericLocale: String?
    private var stagedTemporaryDirs: [URL: URL] = [:]
    private var activeSessionHandle: UInt64 = 0
    private var activeSessionIsSending: Bool = false
    private var activeVerificationWords: [String] = []
    private var activeOfferIsText: Bool = false
    private var pollTask: Task<Void, Never>?

    public init(
        bridge: any MobileBridgeProtocol = LiveRustMobileBridge(),
        preferredLanguages: [String] = Locale.preferredLanguages,
        numericLocale: String? = Locale.current.identifier,
        registerBackgroundTasks: Bool = false,
        coordinator: ActiveTransferCoordinator? = nil,
        windowID: UUID = UUID()
    ) {
        self.windowID = windowID
        self.bridge = bridge
        self.coordinator = coordinator ?? .shared
        let langs = preferredLanguages.isEmpty ? ["en"] : preferredLanguages
        self.preferredLanguages = langs
        self.numericLocale = numericLocale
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

    public func l10n(_ key: String, fallback: String) -> String {
        uiBundle.text(key, fallback: fallback)
    }

    public func l10n(_ key: String, replacements: [String: String], fallback: String) -> String {
        var resolved = uiBundle.text(key, fallback: fallback)
        for (placeholder, value) in replacements {
            resolved = resolved.replacingOccurrences(of: "{\(placeholder)}", with: value)
        }
        return resolved
    }

    /// Isolates an English code, verification phrase, or untrusted filename with Unicode
    /// FSI (`U+2068`) and PDI (`U+2069`) when embedded inside localized prose (`docs/tasarim.md`).
    nonisolated public static func isolateLTR(_ text: String) -> String {
        "\u{2068}\(text)\u{2069}"
    }

    public var isAnyTransferBusy: Bool {
        phase.isBusy || coordinator.isBusyInAnotherWindow(windowID: windowID)
    }

    public var isSendTextTooLong: Bool {
        sendTextDraft.utf8.count > Self.maxInlineTextBytes
    }

    public var canStartSend: Bool {
        guard !isAnyTransferBusy else { return false }
        switch sendMode {
        case .files:
            return !selectedURLs.isEmpty
        case .text:
            return !sendTextDraft.isEmpty && !isSendTextTooLong
        }
    }

    public var canConnectReceive: Bool {
        !isAnyTransferBusy && !receiveCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isRendezvousServerValid: Bool {
        rendezvousServer.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("wss://")
    }

    public var isRelayServerValid: Bool {
        let trimmed = relayServer.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("wss://")
    }

    public func resetDefaultServers() {
        rendezvousServer = Self.defaultRendezvousServer
        relayServer = Self.defaultRelayServer
        stunServer = Self.defaultStunServer
    }

    public var sendTextInspection: RustMobileSanitizedText? {
        guard !sendTextDraft.isEmpty else { return nil }
        return bridge.sanitizeText(sendTextDraft)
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

    /// Parses an incoming Universal Link (`https://totaldrop.app/r#<code>`) or `totaldrop://r/<code>`
    /// through the live Rust protocol validator.
    public func handleUniversalLink(_ url: URL) {
        if url.host == "share-extension" {
            ingestShareExtensionManifest()
            return
        }
        let activity = coordinator.isBusyInAnotherWindow(windowID: windowID)
            ? "active_send"
            : phase.activitySlug
        let routed = bridge.handleURL(
            rawURL: url.absoluteString,
            activity: activity,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
        guard let routed, routed.ok else {
            bannerMessage = l10n("errorInvalidCode", fallback: "That code is not valid.")
            return
        }
        switch routed.outcome {
        case "connect_receive":
            guard let code = routed.displayCode, !code.isEmpty else {
                bannerMessage = l10n("errorInvalidCode", fallback: "That code is not valid.")
                return
            }
            selectedTab = .receive
            receiveCodeInput = code
            connectToSender()
        case "busy":
            bannerMessage = routed.message
                ?? l10n("linkBusy", fallback: "Finish or stop what is on the screen, then open the link again.")
        default:
            bannerMessage = l10n("errorInvalidCode", fallback: "That code is not valid.")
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
        return raw
    }

    /// Adds picked or iPadOS drag-and-drop file/folder URLs with NFC normalization,
    /// path-component safety checks, and case-insensitive collision deduplication.
    @discardableResult
    public func addSelectedFileURLs(_ urls: [URL], trackAsTemporary: Bool = false) -> (added: Int, skipped: Int) {
        guard !isAnyTransferBusy else {
            bannerMessage = l10n(
                "shareBusy",
                fallback: "A transfer is still running. Wait for it to finish or stop it, then share again."
            )
            return (0, urls.count)
        }

        var seenKeys = Set(
            selectedURLs.map { $0.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased() }
        )
        var added = 0
        var skipped = 0

        for url in urls {
            guard url.isFileURL else {
                skipped += 1
                continue
            }
            let normalized = url.lastPathComponent.precomposedStringWithCanonicalMapping
            let key = normalized.lowercased()
            guard !normalized.isEmpty,
                  normalized != ".",
                  normalized != "..",
                  !seenKeys.contains(key)
            else {
                skipped += 1
                continue
            }
            seenKeys.insert(key)
            selectedURLs.append(url)
            if trackAsTemporary {
                let stagingRoot = FileManager.default.temporaryDirectory
                    .appendingPathComponent("TotalDropDropStaging", isDirectory: true)
                    .standardizedFileURL
                    .path
                let parentDir = url.deletingLastPathComponent().standardizedFileURL
                if parentDir.path.hasPrefix(stagingRoot + "/") {
                    stagedTemporaryDirs[url] = parentDir
                }
            }
            added += 1
        }

        if added > 0 {
            selectedTab = .send
            sendMode = .files
        }
        if skipped > 0 {
            let fallback = skipped == 1
                ? "One shared item could not be read and was left out."
                : "\(skipped) shared items could not be read and were left out."
            if uiBundle.locale == "en" {
                bannerMessage = fallback
            } else {
                bannerMessage = l10n(
                    "shareSkipped",
                    replacements: ["count": "\(skipped)"],
                    fallback: fallback
                )
            }
        }
        return (added, skipped)
    }

    public func removeSelectedFile(_ url: URL) {
        selectedURLs.removeAll { $0 == url }
        if let tempDir = stagedTemporaryDirs.removeValue(forKey: url) {
            try? FileManager.default.removeItem(at: url)
            let stillReferenced = stagedTemporaryDirs.values.contains(tempDir)
            if !stillReferenced {
                try? FileManager.default.removeItem(at: tempDir)
            }
        }
    }

    public func clearSelectedFiles() {
        selectedURLs.removeAll()
        for tempDir in Set(stagedTemporaryDirs.values) {
            try? FileManager.default.removeItem(at: tempDir)
        }
        stagedTemporaryDirs.removeAll()
    }

    /// Handles iPadOS cross-app Drag & Drop payloads (files/folders from Files/Photos or text from Safari/Notes).
    @discardableResult
    public func handleDroppedItems(_ items: [DroppedTransferItem]) -> Bool {
        guard !items.isEmpty else { return false }
        guard !isAnyTransferBusy else {
            bannerMessage = l10n(
                "shareBusy",
                fallback: "A transfer is still running. Wait for it to finish or stop it, then share again."
            )
            return false
        }

        var fileURLs: [URL] = []
        var textChunks: [String] = []
        for item in items {
            switch item {
            case .file(let url):
                fileURLs.append(url)
            case .text(let value):
                if !value.isEmpty {
                    textChunks.append(value)
                }
            }
        }

        if !fileURLs.isEmpty {
            let result = addSelectedFileURLs(fileURLs, trackAsTemporary: true)
            return result.added > 0
        }
        if !textChunks.isEmpty {
            return ingestDroppedText(textChunks.joined(separator: "\n"))
        }
        return false
    }

    /// Stages dragged text into inline Text Send mode with Rust size/control-character checks.
    @discardableResult
    public func ingestDroppedText(_ rawText: String) -> Bool {
        guard !rawText.isEmpty else { return false }
        guard !isAnyTransferBusy else {
            bannerMessage = l10n(
                "shareBusy",
                fallback: "A transfer is still running. Wait for it to finish or stop it, then share again."
            )
            return false
        }
        selectedTab = .send
        sendMode = .text
        sendTextDraft = rawText
        if isSendTextTooLong {
            let maxLabel = bridge.formatProgress(
                doneBytes: UInt64(Self.maxInlineTextBytes),
                totalBytes: UInt64(Self.maxInlineTextBytes),
                preferredLanguages: preferredLanguages,
                numericLocale: numericLocale
            )?.totalBytesText ?? "1 MB"
            bannerMessage = l10n(
                "sendTextTooLong",
                replacements: ["size": maxLabel],
                fallback: "A text can be at most \(maxLabel). Send a longer one as a file."
            )
        }
        return true
    }

    /// Populates the Send Text editor from the clipboard without overwriting text already typed.
    public func loadClipboardIntoSendText(_ clipboardText: String?) {
        guard !isAnyTransferBusy else {
            bannerMessage = l10n(
                "shareBusy",
                fallback: "A transfer is still running. Wait for it to finish or stop it, then share again."
            )
            return
        }
        guard let text = clipboardText, !text.isEmpty else {
            bannerMessage = l10n("sendClipboardEmpty", fallback: "The clipboard holds no text.")
            return
        }
        if !sendTextDraft.isEmpty {
            bannerMessage = l10n(
                "sendClipboardKept",
                fallback: "The text already typed is kept; the clipboard was not used."
            )
            return
        }
        selectedTab = .send
        sendMode = .text
        sendTextDraft = text
    }

    /// Keyboard shortcut (`Cmd+O`) entry point to open the file picker in the active window.
    public func requestOpenFilePicker() {
        guard !isAnyTransferBusy else { return }
        selectedTab = .send
        sendMode = .files
        filePickerRequestToken += 1
    }

    /// Keyboard shortcut (`Shift+Cmd+T`) entry point to toggle Files vs Text send mode.
    public func toggleSendMode() {
        guard !isAnyTransferBusy else { return }
        selectedTab = .send
        sendMode = (sendMode == .files) ? .text : .files
    }

    /// Keyboard shortcut (`Cmd+Return`) entry point for the primary action of the active tab.
    public func triggerPrimaryKeyboardAction() {
        guard !isAnyTransferBusy else { return }
        switch selectedTab {
        case .send:
            switch sendMode {
            case .files:
                startSend()
            case .text:
                startSendText(sendTextDraft)
            }
        case .receive:
            connectToSender()
        case .settings:
            break
        }
    }

    /// Reads and path-confinement validates staged files written to `group.app.totaldrop.ios`
    /// by `ShareExtension` using `totaldrop_mobile_parse_share_manifest_json`.
    public func ingestShareExtensionManifest() {
        guard !isAnyTransferBusy else {
            bannerMessage = l10n(
                "shareBusy",
                fallback: "A transfer is still running. Wait for it to finish or stop it, then share again."
            )
            return
        }
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) else {
            return
        }
        let manifestURL = container.appendingPathComponent("SharedInbox/manifest.json")
        guard let rawJSON = try? String(contentsOf: manifestURL, encoding: .utf8),
              let parsed = bridge.parseShareManifest(
                  manifestJSON: rawJSON,
                  appGroupRoot: container.path
              ),
              parsed.ok
        else {
            return
        }
        let entries = parsed.entries ?? []
        selectedURLs = entries.map { URL(fileURLWithPath: $0.stagedPath) }
        if let notice = parsed.notice, !notice.isEmpty {
            bannerMessage = notice
        }
        selectedTab = .send
        sendMode = .files
    }

    public func startSend() {
        guard !phase.isBusy, !selectedURLs.isEmpty else { return }
        guard coordinator.tryClaim(windowID: windowID) else {
            bannerMessage = l10n(
                "shareBusy",
                fallback: "A transfer is still running. Wait for it to finish or stop it, then share again."
            )
            return
        }
        let paths = selectedURLs.map(\.path)
        let handle = bridge.startSendFiles(
            paths: paths,
            config: currentTransferConfig,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
        guard handle != 0 else {
            coordinator.release(windowID: windowID)
            phase = .failed(
                headline: l10n("errorOther", fallback: "Something went wrong."),
                cause: nil,
                technicalDetail: "totaldrop_mobile_session_start_send_files returned 0"
            )
            return
        }
        beginSession(handle: handle, isSending: true)
        bgLifecycle.submitContinuedTransferRequest(isSending: true)
    }

    public func startSendText(_ text: String) {
        guard !phase.isBusy, !text.isEmpty else { return }
        if text.utf8.count > Self.maxInlineTextBytes {
            let maxLabel = bridge.formatProgress(
                doneBytes: UInt64(Self.maxInlineTextBytes),
                totalBytes: UInt64(Self.maxInlineTextBytes),
                preferredLanguages: preferredLanguages,
                numericLocale: numericLocale
            )?.totalBytesText ?? "1 MB"
            bannerMessage = l10n(
                "sendTextTooLong",
                replacements: ["size": maxLabel],
                fallback: "A text can be at most \(maxLabel). Send a longer one as a file."
            )
            return
        }
        guard coordinator.tryClaim(windowID: windowID) else {
            bannerMessage = l10n(
                "shareBusy",
                fallback: "A transfer is still running. Wait for it to finish or stop it, then share again."
            )
            return
        }
        let handle = bridge.startSendText(
            text: text,
            config: currentTransferConfig,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
        guard handle != 0 else {
            coordinator.release(windowID: windowID)
            phase = .failed(
                headline: l10n("errorOther", fallback: "Something went wrong."),
                cause: nil,
                technicalDetail: "totaldrop_mobile_session_start_send_text returned 0"
            )
            return
        }
        beginSession(handle: handle, isSending: true)
        bgLifecycle.submitContinuedTransferRequest(isSending: true)
    }

    public func connectToSender() {
        let code = receiveCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !phase.isBusy else { return }
        guard coordinator.tryClaim(windowID: windowID) else {
            bannerMessage = l10n(
                "linkBusy",
                fallback: "Finish or stop what is on the screen, then open the link again."
            )
            return
        }
        let handle = bridge.startReceive(
            codeOrLink: code,
            config: currentTransferConfig,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        )
        guard handle != 0 else {
            coordinator.release(windowID: windowID)
            phase = .failed(
                headline: l10n("errorInvalidCode", fallback: "That code is not valid."),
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
        guard activeSessionHandle != 0 else { return }
        let destPath: String?
        if activeOfferIsText {
            destPath = nil
        } else {
            let dir = destination ?? defaultReceiveDirectory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            destPath = dir.path
        }
        let status = bridge.acceptOffer(handle: activeSessionHandle, destDir: destPath)
        if status != 0 {
            phase = .failed(
                headline: l10n("errorOther", fallback: "Something went wrong."),
                cause: nil,
                technicalDetail: "totaldrop_mobile_session_accept_offer returned \(status)"
            )
            teardownActiveSession()
        }
    }

    public func declineOffer() {
        if activeSessionHandle != 0 {
            _ = bridge.declineOffer(handle: activeSessionHandle)
        }
        bgLifecycle.cancelPendingRequests()
        teardownActiveSession()
        phase = .idle
    }

    public func stopTransfer(expiredBySystem: Bool = false) {
        if activeSessionHandle != 0 {
            _ = bridge.stopSession(handle: activeSessionHandle)
        }
        bgLifecycle.cancelPendingRequests()
        teardownActiveSession()
        if expiredBySystem {
            phase = .failed(
                headline: l10n("errorStopped", fallback: "Stopped on this device."),
                cause: l10n(
                    "causeTimedOut",
                    fallback: "The connection stopped responding. One of the devices may have lost its network or gone to sleep."
                ),
                technicalDetail: "BGContinuedProcessingTask expirationHandler invoked"
            )
        } else {
            phase = .idle
        }
    }

    private func beginSession(handle: UInt64, isSending: Bool) {
        teardownActiveSession(releaseCoordinator: false)
        activeSessionHandle = handle
        activeSessionIsSending = isSending
        activeVerificationWords = []
        activeOfferIsText = false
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
                percentText: "0%",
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
            activeVerificationWords = words
            activeOfferIsText = isText
            phase = .incomingOffer(
                files: files,
                totalBytes: totalBytes,
                formattedSize: formattedSize,
                headline: headline,
                summaryLine: summaryLine,
                moreNamesLine: moreNamesLine,
                isText: isText,
                words: words,
                topLevelNames: topLevelNames,
                hasHiddenControls: hasHiddenControls
            )
        case .progress(_, _, let percentValue, let percentText, _, _, let fractionText):
            phase = .transferring(
                isSending: activeSessionIsSending,
                percent: percentValue,
                percentText: percentText,
                summaryText: fractionText,
                words: activeVerificationWords
            )
        case .done(
            let filesOk,
            _,
            _,
            let formattedBytes,
            let isText,
            let savedTo,
            _,
            let receivedText,
            let sanitizedText,
            let textShortened,
            let textHadHiddenControls
        ):
            bgLifecycle.cancelPendingRequests()
            let summary: String
            if isText {
                summary = activeSessionIsSending
                    ? l10n("sendTextDone", fallback: "The text arrived intact.")
                    : l10n("receiveTextDone", fallback: "Text received and verified")
            } else if let savedTo, !savedTo.isEmpty {
                summary = l10n(
                    "receiveSaveTo",
                    replacements: ["folder": Self.isolateLTR(savedTo)],
                    fallback: "Saved to \(savedTo)"
                )
            } else {
                summary = "\(filesOk) · \(formattedBytes)"
            }
            phase = .finished(
                message: summary,
                isText: isText,
                receivedText: receivedText,
                displayText: sanitizedText,
                textShortened: textShortened,
                textHadHiddenControls: textHadHiddenControls
            )
            teardownActiveSession()
        case .declined(_, let headline):
            bgLifecycle.cancelPendingRequests()
            phase = .failed(headline: headline, cause: nil, technicalDetail: "Offer declined by peer")
            teardownActiveSession()
        case .failed(let headline, let cause, let technicalDetail):
            bgLifecycle.cancelPendingRequests()
            phase = .failed(headline: headline, cause: cause, technicalDetail: technicalDetail)
            teardownActiveSession()
        }
    }

    private func teardownActiveSession(releaseCoordinator: Bool = true) {
        pollTask?.cancel()
        pollTask = nil
        if activeSessionHandle != 0 {
            let handle = activeSessionHandle
            activeSessionHandle = 0
            _ = bridge.destroySession(handle: handle)
        }
        if releaseCoordinator {
            coordinator.release(windowID: windowID)
        }
    }
}

private struct FocusedIOSAppModelKey: FocusedValueKey {
    typealias Value = IOSAppModel
}

extension FocusedValues {
    var iosAppModel: IOSAppModel? {
        get { self[FocusedIOSAppModelKey.self] }
        set { self[FocusedIOSAppModelKey.self] = newValue }
    }
}

/// Hardware keyboard commands surfaced in the iPadOS Command-hold shortcut HUD.
struct TotalDropCommands: Commands {
    @FocusedValue(\.iosAppModel) private var model

    var body: some Commands {
        CommandMenu("Transfer") {
            Button(model?.l10n("homeSendTitle", fallback: "Send") ?? "Send") {
                model?.selectedTab = .send
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(model == nil)

            Button(model?.l10n("homeReceiveTitle", fallback: "Receive") ?? "Receive") {
                model?.selectedTab = .receive
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(model == nil)

            Button(model?.l10n("settings", fallback: "Settings") ?? "Settings") {
                model?.selectedTab = .settings
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(model == nil)

            Divider()

            Button(model?.l10n("sendAddFiles", fallback: "Add files") ?? "Add files") {
                model?.requestOpenFilePicker()
            }
            .keyboardShortcut("o", modifiers: .command)
            .disabled(model == nil || model?.isAnyTransferBusy == true)

            Button(model?.l10n("sendText", fallback: "Send text") ?? "Send text") {
                model?.toggleSendMode()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(model == nil || model?.isAnyTransferBusy == true)

            Button(model?.l10n("receivePaste", fallback: "Paste") ?? "Paste") {
                #if canImport(UIKit)
                if let model, let pasted = UIPasteboard.general.string {
                    model.selectedTab = .receive
                    model.receiveCodeInput = model.extractClipboardCode(pasted)
                }
                #endif
            }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(model == nil || model?.isAnyTransferBusy == true)

            Button(model?.l10n("sendCreateCode", fallback: "Create code") ?? "Create code") {
                model?.triggerPrimaryKeyboardAction()
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(model == nil || model?.isAnyTransferBusy == true)

            Divider()

            Button(model?.l10n("stop", fallback: "Stop") ?? "Stop", role: .destructive) {
                model?.stopTransfer()
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(model?.phase.isBusy != true)
        }
    }
}

#if TOTALDROP_APP_ENTRY
@main
#endif
public struct TotalDropIOSApp: App {
    public init() {}

    public var body: some Scene {
        WindowGroup {
            IOSWindowSceneView()
        }
        .commands {
            TotalDropCommands()
        }
    }
}

/// Independent scene host for each iPadOS Multi-Window / Stage Manager window.
struct IOSWindowSceneView: View {
    @State private var model: IOSAppModel

    init() {
        _model = State(initialValue: IOSAppModel(registerBackgroundTasks: true))
    }

    var body: some View {
        IOSRootTabView(model: model)
            .environment(\.layoutDirection, model.layoutDirection)
            .focusedSceneValue(\.iosAppModel, model)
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

struct IOSRootTabView: View {
    @Bindable var model: IOSAppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        TabView(selection: $model.selectedTab) {
            Tab(
                model.l10n("homeSendTitle", fallback: "Send"),
                systemImage: "arrow.up.circle",
                value: IOSTab.send
            ) {
                NavigationStack {
                    SendView(model: model)
                }
            }

            Tab(
                model.l10n("homeReceiveTitle", fallback: "Receive"),
                systemImage: "arrow.down.circle",
                value: IOSTab.receive
            ) {
                NavigationStack {
                    ReceiveView(model: model)
                }
            }

            Tab(
                model.l10n("settings", fallback: "Settings"),
                systemImage: "gearshape",
                value: IOSTab.settings
            ) {
                NavigationStack {
                    IOSSettingsView(model: model)
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .safeAreaInset(edge: .top) {
            if let banner = model.bannerMessage {
                AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                    Text(banner)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(model.l10n("done", fallback: "Done")) {
                        model.bannerMessage = nil
                    }
                    .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 56 : 44)
                    .totalDropPointerHover()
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

    var body: some View {
        Form {
            Section {
                TextField(IOSAppModel.defaultRendezvousServer, text: $model.rendezvousServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .environment(\.layoutDirection, .leftToRight)
                if !model.isRendezvousServerValid {
                    Text(model.l10n("settingsServerInvalid", fallback: "Must start with wss://"))
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                TextField(IOSAppModel.defaultRelayServer, text: $model.relayServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .environment(\.layoutDirection, .leftToRight)
                if !model.isRelayServerValid {
                    Text(model.l10n("settingsServerInvalid", fallback: "Must start with wss://"))
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                Button(model.l10n("settingsServerReset", fallback: "Use the default")) {
                    model.resetDefaultServers()
                }
                .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 56 : 44)
                .totalDropPointerHover()
            } header: {
                Text(model.l10n("settingsServer", fallback: "Rendezvous server"))
            } footer: {
                Text(
                    model.l10n(
                        "settingsServerHelp",
                        fallback: "Helps two devices with the same code find each other. It never sees your files or keys."
                    )
                )
            }

            Section(model.l10n("settingsPrivacy", fallback: "Privacy")) {
                Toggle(
                    model.l10n("privacyMode", fallback: "Hide my address from the other device"),
                    isOn: $model.privacyMode
                )
                Text(
                    model.l10n(
                        "privacyModeHint",
                        fallback: "Privacy mode: everything goes through the relay, so the other device never learns your IP address. Slower, and the other device must use the same relay (the default one does)."
                    )
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Text(
                    model.l10n(
                        "settingsPrivacyBody",
                        fallback: "Files go directly between the devices when they can, otherwise through the relay; they are encrypted end to end either way."
                    )
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section(model.l10n("settingsAbout", fallback: "About")) {
                HStack(spacing: 12) {
                    KoseMarkView(state: .resting, size: 32)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("TotalDrop")
                            .font(.headline)
                        Text(model.l10n("appTagline", fallback: "Any file, to anyone, anywhere."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)

                Text(
                    model.l10n(
                        "settingsAboutBody",
                        fallback: "TotalDrop is free and open source, funded by donations. Licensed GPL-3.0-or-later."
                    )
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                Text(
                    model.l10n(
                        "settingsWordsEnglish",
                        fallback: "Codes and verification words are in English in every language, so two devices set to different languages show the same words."
                    )
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if model.uiBundle.isDraft {
                    Text(
                        model.l10n(
                            "draftTranslation",
                            fallback: "This translation is being reviewed. Help improve it on GitHub."
                        )
                    )
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if let version = model.versionInfo {
                    Text(
                        model.l10n(
                            "settingsVersion",
                            replacements: ["version": "\(version.appVersion) (\(version.bundleVersion))"],
                            fallback: "Version \(version.appVersion) (\(version.bundleVersion))"
                        )
                    )
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    LabeledContent("Core", value: version.coreVersion)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(model.l10n("settings", fallback: "Settings"))
    }
}

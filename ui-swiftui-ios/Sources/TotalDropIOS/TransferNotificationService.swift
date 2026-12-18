// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
#if canImport(UserNotifications)
import UserNotifications
#endif

/// High-level transfer lifecycle outcome eligible for a background-only local notification.
public enum TransferNotificationEvent: Equatable, Sendable {
    case completed(isSending: Bool, isText: Bool, headline: String, safeSummary: String)
    case interrupted(headline: String, cause: String?)
}

/// Sanitized local notification payload guaranteed free of received plaintext and
/// technical English error strings.
public struct TransferNotificationPayload: Equatable, Sendable {
    public let identifier: String
    public let title: String
    public let body: String

    public init(identifier: String, title: String, body: String) {
        self.identifier = identifier
        self.title = title
        self.body = body
    }
}

/// Pure planner enforcing TotalDrop's privacy and anti-spam notification rules:
/// - Never notifies while the app is active in the foreground.
/// - Never emits per-progress-tick spam.
/// - Never includes received inline text or raw technical diagnostics.
public enum TransferNotificationPlanner {
    public static func plan(
        event: TransferNotificationEvent,
        isAppInForeground: Bool,
        appTitle: String = "TotalDrop"
    ) -> TransferNotificationPayload? {
        guard !isAppInForeground else {
            return nil
        }
        switch event {
        case .completed(_, _, let headline, let safeSummary):
            let cleanTitle = headline.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanBody = safeSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            return TransferNotificationPayload(
                identifier: "app.totaldrop.ios.notice.done.\(UUID().uuidString)",
                title: cleanTitle.isEmpty ? appTitle : cleanTitle,
                body: cleanBody.isEmpty ? appTitle : cleanBody
            )
        case .interrupted(let headline, let cause):
            let cleanTitle = headline.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanBody = (cause ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return TransferNotificationPayload(
                identifier: "app.totaldrop.ios.notice.interrupted.\(UUID().uuidString)",
                title: cleanTitle.isEmpty ? appTitle : cleanTitle,
                body: cleanBody.isEmpty ? (cleanTitle.isEmpty ? appTitle : cleanTitle) : cleanBody
            )
        }
    }
}

/// Injectable local notification boundary for live iOS delivery and deterministic tests.
@MainActor
public protocol TransferNotificationDelivering: AnyObject {
    func requestAuthorizationIfNeeded()
    func deliver(_ payload: TransferNotificationPayload)
}

/// Production `UNUserNotificationCenter` implementation for iPhone.
@MainActor
public final class LiveUserNotificationService: TransferNotificationDelivering {
    private var didRequestAuth = false

    public init() {}

    /// `UNUserNotificationCenter.current()` asserts and raises an uncatchable
    /// `NSInternalInconsistencyException` (`bundleProxyForCurrentProcess is nil`)
    /// when executed outside an `.app` or `.appex` bundle (for example, inside
    /// Xcode's SwiftPM `xctest` agent host on iOS Simulator).
    private static var canAccessSystemNotificationCenter: Bool {
        let ext = Bundle.main.bundleURL.pathExtension
        guard ext == "app" || ext == "appex" else {
            return false
        }
        return !(Bundle.main.bundleIdentifier ?? "").isEmpty
    }

    public func requestAuthorizationIfNeeded() {
        guard !didRequestAuth else { return }
        didRequestAuth = true
        #if canImport(UserNotifications)
        guard Self.canAccessSystemNotificationCenter else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        #endif
    }

    public func deliver(_ payload: TransferNotificationPayload) {
        #if canImport(UserNotifications)
        guard Self.canAccessSystemNotificationCenter else { return }
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: payload.identifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
        #else
        _ = payload
        #endif
    }
}

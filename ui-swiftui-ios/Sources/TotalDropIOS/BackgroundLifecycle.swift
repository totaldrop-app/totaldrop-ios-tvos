// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
#if canImport(BackgroundTasks)
import BackgroundTasks
#endif
#if canImport(UIKit)
import UIKit
#endif

#if os(iOS)
private final class UncheckedBGTaskBox: @unchecked Sendable {
    let task: BGTask

    init(_ task: BGTask) {
        self.task = task
    }
}
#endif

/// Coordinates all three iOS background transfer & wake-lock layers (`totaldrop#340`):
/// 1. Short-window `UIApplication.beginBackgroundTask` grace while switching apps;
/// 2. Screen wake-lock (`UIApplication.isIdleTimerDisabled`) strictly scoped to active transfers;
/// 3. `BGTaskScheduler` registration (`app.totaldrop.ios.transfer`, iOS 18 `BGProcessingTask`
///    and iOS 26+ `BGContinuedProcessingTask` ready) + Rust-verified App Group checkpointing.
@MainActor
public final class BackgroundTransferLifecycle {
    public static let taskIdentifier = "app.totaldrop.ios.transfer"
    public static let checkpointDirectoryName = "Checkpoints"
    public static let checkpointFileName = "checkpoint.json"
    private static let maxCheckpointBytes: UInt64 = 4 * 1024 * 1024
    private static var registeredIdentifiers: Set<String> = []
    private static var currentHandler: (@MainActor () -> Void)?
    #if os(iOS)
    private static var activeTask: UncheckedBGTaskBox?
    #endif

    private var activeStopCallback: (@MainActor () -> Void)?
    public private(set) var isTransferActive: Bool = false
    #if os(iOS)
    private var shortBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif

    public init() {}

    private func invokeSystemExpiration() {
        endShortBackgroundTask()
        setKeepScreenAwake(false)
        activeStopCallback?()
    }

    public func register(onSystemExpiration: @escaping @MainActor () -> Void) {
        self.activeStopCallback = onSystemExpiration
        Self.currentHandler = { [weak self] in
            self?.invokeSystemExpiration()
        }
        #if os(iOS)
        guard !Self.registeredIdentifiers.contains(Self.taskIdentifier) else {
            return
        }
        Self.registeredIdentifiers.insert(Self.taskIdentifier)
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.taskIdentifier,
            using: nil
        ) { task in
            let box = UncheckedBGTaskBox(task)
            Task { @MainActor in
                Self.activeTask = box
            }
            box.task.expirationHandler = {
                Task { @MainActor in
                    Self.currentHandler?()
                    Self.finishActiveTask(success: false)
                }
            }
        }
        #endif
    }

    /// Acquires short-window background execution time, keeps the screen awake,
    /// and schedules the `BGTaskScheduler` continuation request for an active transfer.
    public func submitContinuedTransferRequest(isSending: Bool) {
        isTransferActive = true
        setKeepScreenAwake(true)
        beginShortBackgroundTask()
        #if os(iOS)
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
        #endif
        _ = isSending
    }

    /// Completes any retained `BGTask` with the given status once teardown or transfer ends.
    public func finishActiveTask(success: Bool = true) {
        Self.finishActiveTask(success: success)
    }

    private static func finishActiveTask(success: Bool) {
        #if os(iOS)
        if let box = activeTask {
            activeTask = nil
            box.task.setTaskCompleted(success: success)
        }
        #else
        _ = success
        #endif
    }

    /// Releases the screen wake-lock, ends any active short background task, completes
    /// any retained `BGTask`, and cancels pending `BGTaskScheduler` requests.
    public func cancelPendingRequests() {
        isTransferActive = false
        setKeepScreenAwake(false)
        endShortBackgroundTask()
        #if os(iOS)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        Self.finishActiveTask(success: true)
        #endif
    }

    /// Atomically persists a Rust-built `BackgroundTransferCheckpoint` JSON file
    /// inside `containerRoot/Checkpoints/checkpoint.json` (strictly isolated from `SharedInbox`).
    @discardableResult
    public func persistCheckpoint(
        isSending: Bool,
        doneBytes: UInt64,
        totalBytes: UInt64,
        expiredBySystem: Bool,
        preferredLanguages: [String],
        numericLocale: String?,
        bridge: any MobileBridgeProtocol,
        containerRoot: URL
    ) -> URL? {
        let direction = isSending ? "sending" : "receiving"
        guard let json = bridge.buildCheckpointJSON(
            direction: direction,
            doneBytes: doneBytes,
            totalBytes: totalBytes,
            expiredBySystem: expiredBySystem,
            preferredLanguages: preferredLanguages,
            numericLocale: numericLocale
        ),
            !json.isEmpty
        else {
            return nil
        }
        let checkpointsDir = containerRoot.appendingPathComponent(Self.checkpointDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: checkpointsDir, withIntermediateDirectories: true)
        let dest = checkpointsDir.appendingPathComponent(Self.checkpointFileName)
        do {
            try Data(json.utf8).write(to: dest, options: [.atomic])
            return dest
        } catch {
            return nil
        }
    }

    /// Loads, Rust-validates, and removes any persisted `Checkpoints/checkpoint.json`
    /// from `containerRoot`.
    public func consumePersistedCheckpoint(
        bridge: any MobileBridgeProtocol,
        containerRoot: URL
    ) -> RustMobileCheckpoint? {
        let fm = FileManager.default
        let path = containerRoot
            .appendingPathComponent(Self.checkpointDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.checkpointFileName)
        guard let attrs = try? fm.attributesOfItem(atPath: path.path),
              let fileType = attrs[.type] as? FileAttributeType
        else {
            return nil
        }
        guard fileType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size <= Self.maxCheckpointBytes
        else {
            try? fm.removeItem(at: path)
            return nil
        }
        guard let rawJSON = try? String(contentsOf: path, encoding: .utf8) else {
            try? fm.removeItem(at: path)
            return nil
        }
        try? fm.removeItem(at: path)
        guard let parsed = bridge.parseCheckpoint(checkpointJSON: rawJSON), parsed.ok else {
            return nil
        }
        return parsed
    }

    private func beginShortBackgroundTask() {
        #if os(iOS)
        guard shortBackgroundTaskID == .invalid else { return }
        let id = UIApplication.shared.beginBackgroundTask(withName: Self.taskIdentifier) { [weak self] in
            Task { @MainActor in
                self?.invokeSystemExpiration()
            }
        }
        shortBackgroundTaskID = id
        #endif
    }

    private func endShortBackgroundTask() {
        #if os(iOS)
        guard shortBackgroundTaskID != .invalid else { return }
        let id = shortBackgroundTaskID
        shortBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
        #endif
    }

    private func setKeepScreenAwake(_ enabled: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = enabled
        #else
        _ = enabled
        #endif
    }
}

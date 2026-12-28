// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit

private final class ShareLoadProgressToken: @unchecked Sendable {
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

/// Principal `UIViewController` for the iOS Share Extension (`app.totaldrop.ios.share`).
/// Extracts security-scoped attachments from `NSExtensionContext`, stages them into
/// `group.app.totaldrop.ios/SharedInbox/manifest.json`, and hands off to `TotalDropIOS`
/// via `totaldrop://share-extension`.
@MainActor
public final class ShareViewController: UIViewController {
    private var hostingController: UIHostingController<ShareExtensionView>?
    private var stagingTask: Task<Void, Never>?
    private var stagedNames: [String] = []
    private var skippedCount: Int = 0
    private var isLoading: Bool = true
    private var statusMessage: String?
    private var awaitingManualOpen: Bool = false
    private var currentBatchID: String?
    private let copy = ShareExtensionCopy()

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        installHostView()
        beginExtractingAttachments()
    }

    private func installHostView() {
        let rootView = makeRootView()
        let host = UIHostingController(rootView: rootView)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
        hostingController = host
    }

    private func makeRootView() -> ShareExtensionView {
        ShareExtensionView(
            stagedItemNames: stagedNames,
            skippedCount: skippedCount,
            isLoading: isLoading,
            statusMessage: statusMessage,
            copy: copy,
            onConfirm: { [weak self] in
                self?.confirmHandoff()
            },
            onCancel: { [weak self] in
                self?.cancelShare()
            }
        )
    }

    private func refreshView() {
        hostingController?.rootView = makeRootView()
    }

    private func appGroupContainerRoot() -> URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ShareExtensionManifestStaging.appGroupID
        )
    }

    private func beginExtractingAttachments() {
        guard let containerRoot = appGroupContainerRoot() else {
            isLoading = false
            statusMessage = copy.stagingFailedMessage
            refreshView()
            return
        }

        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TotalDropShareScratch-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)

        stagingTask = Task { @MainActor [weak self] in
            defer { try? FileManager.default.removeItem(at: scratchDir) }
            guard let self else { return }

            let inputItems = (self.extensionContext?.inputItems as? [NSExtensionItem]) ?? []
            let providers = inputItems.flatMap { $0.attachments ?? [] }
            guard !providers.isEmpty else {
                self.isLoading = false
                self.skippedCount = 0
                self.refreshView()
                return
            }

            let cappedProviders = providers.prefix(Self.maxSharedFiles)
            var collectedURLs: [URL] = []
            var reservedNames = Set<String>()
            var collectedText: String?
            var failedLoads = max(0, providers.count - cappedProviders.count)
            let fileCandidateTypes: [UTType] = [.fileURL, .image, .movie, .pdf]

            for provider in cappedProviders {
                if Task.isCancelled { return }
                let conformsToFile = fileCandidateTypes.contains {
                    provider.hasItemConformingToTypeIdentifier($0.identifier)
                }
                // Match concrete file/media types first; never fall through from a
                // failed file provider into text/URL extraction (prevents leaking
                // internal file:/// paths into shared-text.txt).
                if conformsToFile {
                    if let fileURL = await Self.copyFileAttachment(
                        from: provider,
                        into: scratchDir,
                        candidateTypes: fileCandidateTypes,
                        existingNames: reservedNames
                    ) {
                        reservedNames.insert(fileURL.lastPathComponent.lowercased())
                        collectedURLs.append(fileURL)
                    } else {
                        failedLoads += 1
                    }
                } else if collectedText == nil,
                          let sharedText = await Self.extractTextAttachment(from: provider)
                {
                    collectedText = sharedText
                } else if let fallbackURL = await Self.copyFileAttachment(
                    from: provider,
                    into: scratchDir,
                    candidateTypes: [.data, .item],
                    existingNames: reservedNames
                ) {
                    reservedNames.insert(fallbackURL.lastPathComponent.lowercased())
                    collectedURLs.append(fallbackURL)
                } else {
                    failedLoads += 1
                }
            }

            if Task.isCancelled {
                return
            }

            // Include accepted shared text in the same stageFiles batch so mixed
            // file + text shares never drop text or overwrite the first manifest.
            var urlsToStage = collectedURLs
            if let text = collectedText, !text.isEmpty {
                let textData = Data(text.utf8)
                let freeBytes = Self.availableDiskBytes(at: scratchDir) ?? 0
                if textData.count <= Self.maxSharedTextBytes,
                   freeBytes > Self.spareDiskBytes,
                   Int64(textData.count) <= freeBytes - Self.spareDiskBytes
                {
                    let existingNames = Set(urlsToStage.map { $0.lastPathComponent.lowercased() })
                    var textName = "shared-text.txt"
                    var suffix = 2
                    while existingNames.contains(textName.lowercased()) {
                        textName = "shared-text-\(suffix).txt"
                        suffix += 1
                    }
                    let textFileURL = scratchDir.appendingPathComponent(textName)
                    do {
                        try textData.write(to: textFileURL, options: [.atomic])
                        urlsToStage.append(textFileURL)
                    } catch {
                        failedLoads += 1
                    }
                } else {
                    failedLoads += 1
                }
            }

            let staged: ShareStagingResult
            if !urlsToStage.isEmpty {
                let finalURLs = urlsToStage
                staged = await Task.detached(priority: .userInitiated) {
                    ShareExtensionManifestStaging.stageFiles(
                        finalURLs,
                        containerRoot: containerRoot,
                        moveSources: true
                    )
                }.value
            } else {
                staged = ShareStagingResult(names: [], skipped: 0, totalBytes: 0, manifestURL: nil)
            }

            if Task.isCancelled {
                ShareExtensionManifestStaging.cleanupBatch(
                    batchID: staged.batchID,
                    containerRoot: containerRoot
                )
                return
            }

            if staged.manifestURL != nil, !staged.names.isEmpty {
                self.currentBatchID = staged.batchID
                self.stagedNames = staged.names
                self.statusMessage = nil
            } else {
                if let batchID = staged.batchID {
                    ShareExtensionManifestStaging.cleanupBatch(
                        batchID: batchID,
                        containerRoot: containerRoot
                    )
                }
                self.currentBatchID = nil
                self.stagedNames = []
                self.statusMessage = self.copy.stagingFailedMessage
            }
            self.skippedCount = staged.skipped + failedLoads
            self.isLoading = false
            self.refreshView()
        }
    }

    private func confirmHandoff() {
        guard currentBatchID != nil,
              let url = URL(string: ShareExtensionManifestStaging.handoffURLString),
              let context = extensionContext
        else {
            statusMessage = copy.openAppManuallyMessage
            awaitingManualOpen = currentBatchID != nil
            refreshView()
            return
        }
        context.open(url) { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                if success {
                    self.currentBatchID = nil
                    self.awaitingManualOpen = false
                    self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
                } else {
                    self.awaitingManualOpen = true
                    self.statusMessage = self.copy.openAppManuallyMessage
                    self.refreshView()
                }
            }
        }
    }

    private func cancelShare() {
        stagingTask?.cancel()
        if awaitingManualOpen {
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            return
        }
        if let containerRoot = appGroupContainerRoot() {
            ShareExtensionManifestStaging.cleanupBatch(
                batchID: currentBatchID,
                containerRoot: containerRoot
            )
            currentBatchID = nil
        }
        let error = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        extensionContext?.cancelRequest(withError: error)
    }

    private nonisolated static let maxSharedFiles = 250
    private nonisolated static let maxSharedTextBytes = 1 * 1024 * 1024
    private nonisolated static let spareDiskBytes: Int64 = 256 * 1024 * 1024

    private nonisolated static func availableDiskBytes(at url: URL) -> Int64? {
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

    private nonisolated static func copyValidatedFile(
        from sourceURL: URL,
        into scratchDir: URL,
        existingNames: Set<String>
    ) -> URL? {
        let fm = FileManager.default
        // Reject symlinks and non-regular files.
        guard let attrs = try? fm.attributesOfItem(atPath: sourceURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular
        else {
            return nil
        }
        guard let sizeNum = attrs[.size] as? NSNumber else {
            return nil
        }
        let fileSize = sizeNum.int64Value
        if fileSize < 0 {
            return nil
        }
        let rawName = sourceURL.lastPathComponent
        let filename = ShareExtensionManifestStaging.isSafeSingleFilename(rawName)
            ? rawName.precomposedStringWithCanonicalMapping
            : "shared.bin"
        // Skip duplicate filenames before copying to avoid double scratch disk usage.
        if existingNames.contains(filename.lowercased()) {
            return nil
        }
        guard let freeBytes = Self.availableDiskBytes(at: scratchDir),
              freeBytes > Self.spareDiskBytes,
              fileSize <= freeBytes - Self.spareDiskBytes
        else {
            return nil
        }
        let slot = scratchDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destURL = slot.appendingPathComponent(filename)
        do {
            try fm.createDirectory(at: slot, withIntermediateDirectories: true)
            try fm.copyItem(at: sourceURL, to: destURL)
            return destURL
        } catch {
            try? fm.removeItem(at: slot)
            return nil
        }
    }

    // Keep NSItemProvider on @MainActor to avoid Swift 6 non-Sendable transfer errors;
    // the background completion closure invokes only nonisolated copyValidatedFile().
    private static func copyFileAttachment(
        from provider: NSItemProvider,
        into scratchDir: URL,
        candidateTypes: [UTType],
        existingNames: Set<String>
    ) async -> URL? {
        guard let matchedType = candidateTypes.first(where: {
            provider.hasItemConformingToTypeIdentifier($0.identifier)
        }) else {
            return nil
        }
        let typeId = matchedType.identifier
        let progressToken = ShareLoadProgressToken()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let progress = provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                    guard let sourceURL = url else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let copied = Self.copyValidatedFile(
                        from: sourceURL,
                        into: scratchDir,
                        existingNames: existingNames
                    )
                    continuation.resume(returning: copied)
                }
                progressToken.store(progress)
            }
        } onCancel: {
            progressToken.cancel()
        }
    }

    // NSItemProvider.loadItem returns Void (no Progress handle), so guard with Task.isCancelled.
    private static func extractTextAttachment(from provider: NSItemProvider) async -> String? {
        if Task.isCancelled { return nil }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            return await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                    if let text = item as? String, !text.isEmpty {
                        continuation.resume(returning: text)
                    } else if let data = item as? Data,
                              let text = String(data: data, encoding: .utf8),
                              !text.isEmpty
                    {
                        continuation.resume(returning: text)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
        if Task.isCancelled { return nil }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            return await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    if let url = item as? URL, !url.isFileURL {
                        continuation.resume(returning: url.absoluteString)
                    } else if let data = item as? Data,
                              let raw = String(data: data, encoding: .utf8)?
                                  .trimmingCharacters(in: .whitespacesAndNewlines),
                              let url = URL(string: raw),
                              !url.isFileURL
                    {
                        continuation.resume(returning: url.absoluteString)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
        return nil
    }
}
#endif

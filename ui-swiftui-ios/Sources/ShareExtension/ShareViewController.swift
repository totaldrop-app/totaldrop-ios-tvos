// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit

/// Principal `UIViewController` for the iOS Share Extension (`app.totaldrop.ios.share`).
/// Extracts security-scoped attachments from `NSExtensionContext`, stages them into
/// `group.app.totaldrop.ios/SharedInbox/share-<UUID>/`, and commits `manifest.json`
/// only when the user taps Create code before handing off via `totaldrop://share-extension`.
@MainActor
public final class ShareViewController: UIViewController {
    private var hostingController: UIHostingController<ShareExtensionView>?
    private var stagingTask: Task<Void, Never>?
    private var leaseTask: Task<Void, Never>?
    private var stagedNames: [String] = []
    private var skippedCount: Int = 0
    private var isLoading: Bool = true
    private var statusMessage: String?
    private var awaitingManualOpen: Bool = false
    private var currentBatchID: String?
    private var pendingManifestData: Data?
    private var manifestCommitted: Bool = false
    private var isOpeningApp: Bool = false
    private var didFinishExtension: Bool = false
    private let copy = ShareExtensionCopy()

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        installHostView()
        beginExtractingAttachments()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            stopPreviewLease()
        }
    }

    private func startPreviewLease(batchID: String, containerRoot: URL) {
        stopPreviewLease()
        leaseTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                guard !Task.isCancelled,
                      let self,
                      !self.manifestCommitted,
                      !self.didFinishExtension,
                      self.currentBatchID == batchID
                else {
                    return
                }
                ShareExtensionManifestStaging.refreshPreviewLease(
                    batchID: batchID,
                    containerRoot: containerRoot
                )
            }
        }
    }

    private func stopPreviewLease() {
        leaseTask?.cancel()
        leaseTask = nil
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
            awaitingManualOpen: awaitingManualOpen,
            copy: copy,
            onConfirm: { [weak self] in
                self?.confirmHandoff()
            },
            onCancel: { [weak self] in
                self?.cancelShare()
            },
            onDiscard: { [weak self] in
                self?.discardShare()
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

            for provider in cappedProviders {
                if Task.isCancelled { return }
                // Load `URL.self` first so `NSItemProvider(contentsOf:)` file shares preserve
                // their real filename and full contents instead of returning a `.fileURL` stub.
                // Then check concrete media types (without `.fileURL`), stop if the provider
                // conforms to `.fileURL` (so folders never leak their path as text/data), then
                // try disk-backed plain text (so large text never blows extension RAM), then
                // bounded text/URL extraction, and finally generic `.data`/`.item`.
                let wantsText = (collectedText == nil)
                let currentReservedNames = reservedNames
                let resolved = await ShareExtensionManifestStaging.resolveAttachment(
                    conformsToFileURL: provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                    copyFileURL: {
                        await ShareExtensionManifestStaging.copyFileURLAttachment(
                            from: provider,
                            into: scratchDir,
                            existingNames: currentReservedNames,
                            spareDiskBytes: Self.spareDiskBytes
                        )
                    },
                    copyMedia: {
                        await Self.copyFileAttachment(
                            from: provider,
                            into: scratchDir,
                            candidateTypes: [.pdf, .image, .movie],
                            existingNames: currentReservedNames
                        )
                    },
                    copyPlainText: {
                        await ShareExtensionManifestStaging.copyPlainTextFileAttachment(
                            from: provider,
                            into: scratchDir,
                            existingNames: currentReservedNames,
                            spareDiskBytes: Self.spareDiskBytes
                        )
                    },
                    extractText: {
                        guard wantsText else { return nil }
                        return await Self.extractTextAttachment(from: provider)
                    },
                    copyGenericData: {
                        await Self.copyFileAttachment(
                            from: provider,
                            into: scratchDir,
                            candidateTypes: [.data, .item],
                            existingNames: currentReservedNames
                        )
                    }
                )
                switch resolved {
                case .file(let fileURL):
                    reservedNames.insert(fileURL.lastPathComponent.lowercased())
                    collectedURLs.append(fileURL)
                case .text(let sharedText):
                    collectedText = sharedText
                case .rejected:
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
                let textByteCount = text.utf8.count
                if textByteCount <= Self.maxSharedTextBytes,
                   ShareExtensionManifestStaging.hasSufficientDiskSpace(
                       fileSize: Int64(textByteCount),
                       at: scratchDir,
                       spareDiskBytes: Self.spareDiskBytes
                   )
                {
                    let textData = Data(text.utf8)
                    var textName = "shared-text.txt"
                    var suffix = 2
                    while reservedNames.contains(textName.lowercased()) {
                        textName = "shared-text-\(suffix).txt"
                        suffix += 1
                    }
                    let textFileURL = scratchDir.appendingPathComponent(textName)
                    do {
                        try textData.write(to: textFileURL, options: [.atomic])
                        reservedNames.insert(textName.lowercased())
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
                // Two-phase staging: `writeManifest: false` guarantees cancellation while
                // the detached worker moves/copies files can never replace an unread manifest.
                staged = await Task.detached(priority: .userInitiated) {
                    ShareExtensionManifestStaging.stageFiles(
                        finalURLs,
                        containerRoot: containerRoot,
                        moveSources: true,
                        writeManifest: false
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

            if let batchID = staged.batchID,
               let manifestData = staged.manifestData,
               !staged.names.isEmpty
            {
                self.currentBatchID = batchID
                self.pendingManifestData = manifestData
                self.manifestCommitted = false
                self.stagedNames = staged.names
                self.statusMessage = nil
                self.startPreviewLease(batchID: batchID, containerRoot: containerRoot)
            } else {
                self.stopPreviewLease()
                if let batchID = staged.batchID {
                    ShareExtensionManifestStaging.cleanupBatch(
                        batchID: batchID,
                        containerRoot: containerRoot
                    )
                }
                self.currentBatchID = nil
                self.pendingManifestData = nil
                self.manifestCommitted = false
                self.stagedNames = []
                self.statusMessage = self.copy.stagingFailedMessage
            }
            self.skippedCount = staged.skipped + failedLoads
            self.isLoading = false
            self.refreshView()
        }
    }

    private func confirmHandoff() {
        guard !isOpeningApp, !didFinishExtension else { return }
        guard let batchID = currentBatchID,
              let manifestData = pendingManifestData
        else {
            if awaitingManualOpen {
                didFinishExtension = true
                extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            } else {
                statusMessage = copy.stagingFailedMessage
                refreshView()
            }
            return
        }
        guard let containerRoot = appGroupContainerRoot() else {
            statusMessage = copy.stagingFailedMessage
            refreshView()
            return
        }
        if !manifestCommitted {
            stopPreviewLease()
            guard ShareExtensionManifestStaging.commitManifest(
                data: manifestData,
                batchID: batchID,
                containerRoot: containerRoot
            ) != nil else {
                ShareExtensionManifestStaging.cleanupBatch(
                    batchID: batchID,
                    containerRoot: containerRoot
                )
                currentBatchID = nil
                pendingManifestData = nil
                stagedNames = []
                statusMessage = copy.stagingFailedMessage
                refreshView()
                return
            }
            manifestCommitted = true
        }
        guard let url = URL(string: ShareExtensionManifestStaging.handoffURLString),
              let context = extensionContext
        else {
            awaitingManualOpen = true
            statusMessage = copy.openAppManuallyMessage
            refreshView()
            return
        }
        isOpeningApp = true
        context.open(url) { [weak self] success in
            Task { @MainActor in
                guard let self, !self.didFinishExtension else { return }
                self.isOpeningApp = false
                if success {
                    self.didFinishExtension = true
                    self.currentBatchID = nil
                    self.pendingManifestData = nil
                    self.manifestCommitted = false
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
        guard !isOpeningApp, !didFinishExtension else { return }
        stagingTask?.cancel()
        if awaitingManualOpen {
            didFinishExtension = true
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            return
        }
        discardShare()
    }

    private func discardShare() {
        guard !isOpeningApp, !didFinishExtension else { return }
        didFinishExtension = true
        stagingTask?.cancel()
        stopPreviewLease()
        if let containerRoot = appGroupContainerRoot() {
            ShareExtensionManifestStaging.cleanupBatch(
                batchID: currentBatchID,
                containerRoot: containerRoot
            )
        }
        currentBatchID = nil
        pendingManifestData = nil
        manifestCommitted = false
        awaitingManualOpen = false
        let error = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        extensionContext?.cancelRequest(withError: error)
    }

    private nonisolated static let maxSharedFiles = 250
    private nonisolated static let maxSharedTextBytes = 1 * 1024 * 1024
    private nonisolated static let spareDiskBytes: Int64 = 256 * 1024 * 1024

    private nonisolated static func copyValidatedFile(
        from sourceURL: URL,
        into scratchDir: URL,
        existingNames: Set<String>
    ) -> URL? {
        let fm = FileManager.default
        // Reject symlinks and non-regular files.
        guard let attrs = try? fm.attributesOfItem(atPath: sourceURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let sizeNum = attrs[.size] as? NSNumber
        else {
            return nil
        }
        let fileSize = sizeNum.int64Value
        let rawName = sourceURL.lastPathComponent
        let filename = ShareExtensionManifestStaging.isSafeSingleFilename(rawName)
            ? rawName.precomposedStringWithCanonicalMapping
            : "shared.bin"
        // Skip duplicate filenames before copying to avoid double scratch disk usage.
        if existingNames.contains(filename.lowercased()) {
            return nil
        }
        guard ShareExtensionManifestStaging.hasSufficientDiskSpace(
            fileSize: fileSize,
            at: scratchDir,
            spareDiskBytes: Self.spareDiskBytes
        ) else {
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
    // Plain text normally resolves through disk-backed copyPlainTextFileAttachment first.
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

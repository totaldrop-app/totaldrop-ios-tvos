// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit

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

            var collectedURLs: [URL] = []
            var collectedText: String?
            var failedLoads = 0

            for provider in providers {
                if Task.isCancelled { return }
                // Match concrete file/media types first, then .plainText/.url before generic .data/.item
                // so text and URL shares are never captured as opaque binary files.
                if let fileURL = await Self.copyFileAttachment(
                    from: provider,
                    into: scratchDir,
                    candidateTypes: [.fileURL, .image, .movie, .pdf]
                ) {
                    collectedURLs.append(fileURL)
                } else if collectedText == nil,
                          let sharedText = await Self.extractTextAttachment(from: provider)
                {
                    collectedText = sharedText
                } else if let fallbackURL = await Self.copyFileAttachment(
                    from: provider,
                    into: scratchDir,
                    candidateTypes: [.data, .item]
                ) {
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
                let existingNames = Set(urlsToStage.map { $0.lastPathComponent.lowercased() })
                var textName = "shared-text.txt"
                var suffix = 2
                while existingNames.contains(textName.lowercased()) {
                    textName = "shared-text-\(suffix).txt"
                    suffix += 1
                }
                let textFileURL = scratchDir.appendingPathComponent(textName)
                do {
                    try Data(text.utf8).write(to: textFileURL, options: [.atomic])
                    urlsToStage.append(textFileURL)
                } catch {
                    failedLoads += 1
                }
            }

            let staged: ShareStagingResult
            if !urlsToStage.isEmpty {
                staged = ShareExtensionManifestStaging.stageFiles(
                    urlsToStage,
                    containerRoot: containerRoot
                )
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

    private static func copyFileAttachment(
        from provider: NSItemProvider,
        into scratchDir: URL,
        candidateTypes: [UTType]
    ) async -> URL? {
        guard let matchedType = candidateTypes.first(where: {
            provider.hasItemConformingToTypeIdentifier($0.identifier)
        }) else {
            return nil
        }
        let typeId = matchedType.identifier
        return await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                guard let sourceURL = url else {
                    continuation.resume(returning: nil)
                    return
                }
                let fm = FileManager.default
                // Reject symlinks and non-regular files.
                guard let attrs = try? fm.attributesOfItem(atPath: sourceURL.path),
                      (attrs[.type] as? FileAttributeType) == .typeRegular
                else {
                    continuation.resume(returning: nil)
                    return
                }
                let rawName = sourceURL.lastPathComponent
                let filename = ShareExtensionManifestStaging.isSafeSingleFilename(rawName)
                    ? rawName.precomposedStringWithCanonicalMapping
                    : "shared.bin"
                let slot = scratchDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
                let destURL = slot.appendingPathComponent(filename)
                do {
                    try fm.createDirectory(at: slot, withIntermediateDirectories: true)
                    try fm.copyItem(at: sourceURL, to: destURL)
                    continuation.resume(returning: destURL)
                } catch {
                    try? fm.removeItem(at: slot)
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func extractTextAttachment(from provider: NSItemProvider) async -> String? {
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
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            return await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    if let url = item as? URL {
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

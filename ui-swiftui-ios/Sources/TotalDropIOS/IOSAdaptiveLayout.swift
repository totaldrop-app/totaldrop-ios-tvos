// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreTransferable
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Responsive window size class for Universal iPhone and iPadOS multitasking layouts
/// (full screen, Stage Manager, 2/3 & 1/2 Split View, 1/3 Split View, and Slide Over).
public enum IOSWindowSizeClass: String, Equatable, Sendable {
    /// iPhone portrait, iPad Slide Over (~320 pt), or iPad 1/3 Split View (<560 pt).
    case compact
    /// iPad 1/2 Split View, iPad mini portrait, or medium Stage Manager window (560..<760 pt).
    case medium
    /// iPad full screen, 2/3 Split View, or wide Stage Manager window (>=760 pt, regular horizontal).
    case expanded
}

/// Deterministic adaptive geometry metrics resolved from live window width,
/// horizontal size class, and Dynamic Type accessibility scale.
public struct IOSLayoutMetrics: Equatable, Sendable {
    public let sizeClass: IOSWindowSizeClass
    public let containerWidth: CGFloat
    public let usesTwoPaneWorkspace: Bool
    public let usesSidebarNavigation: Bool
    public let readableMaxWidth: CGFloat
    public let horizontalPadding: CGFloat
    public let paneSpacing: CGFloat
    public let minTapHeight: CGFloat

    public static func resolve(
        containerWidth: CGFloat,
        isRegularHorizontal: Bool,
        dynamicTypeSize: DynamicTypeSize
    ) -> IOSLayoutMetrics {
        let clampedWidth = max(containerWidth, 0)
        let sizeClass: IOSWindowSizeClass
        if !isRegularHorizontal || clampedWidth < 560 {
            sizeClass = .compact
        } else if clampedWidth < 760 {
            sizeClass = .medium
        } else {
            sizeClass = .expanded
        }

        // Collapse two-pane layout at accessibility Dynamic Type scales (`accessibility1`...`accessibility5`)
        // so large text always retains full readable column width without truncation.
        let usesTwoPane = (sizeClass == .expanded) && !dynamicTypeSize.isAccessibilitySize
        let usesSidebar = isRegularHorizontal && clampedWidth >= 600

        let readableMaxWidth: CGFloat
        let horizontalPadding: CGFloat
        switch sizeClass {
        case .compact:
            readableMaxWidth = .infinity
            horizontalPadding = 16
        case .medium:
            readableMaxWidth = 640
            horizontalPadding = 24
        case .expanded:
            readableMaxWidth = usesTwoPane ? 1040 : 720
            horizontalPadding = 32
        }

        let minTapHeight: CGFloat = dynamicTypeSize >= .accessibility3
            ? 68
            : (dynamicTypeSize.isAccessibilitySize ? 56 : 44)

        return IOSLayoutMetrics(
            sizeClass: sizeClass,
            containerWidth: clampedWidth,
            usesTwoPaneWorkspace: usesTwoPane,
            usesSidebarNavigation: usesSidebar,
            readableMaxWidth: readableMaxWidth,
            horizontalPadding: horizontalPadding,
            paneSpacing: 24,
            minTapHeight: minTapHeight
        )
    }
}

/// Measures the live scene width (updating seamlessly during iPadOS Split View,
/// Slide Over, and Stage Manager resizes) and centers scrollable content to a
/// comfortable readable width.
struct AdaptiveScrollWorkspace<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ViewBuilder let content: (IOSLayoutMetrics) -> Content

    var body: some View {
        GeometryReader { proxy in
            let metrics = IOSLayoutMetrics.resolve(
                containerWidth: proxy.size.width,
                isRegularHorizontal: horizontalSizeClass == .regular,
                dynamicTypeSize: dynamicTypeSize
            )
            ScrollView {
                content(metrics)
                    .frame(maxWidth: metrics.readableMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, metrics.horizontalPadding)
                    .padding(.vertical, 20)
            }
        }
    }
}

/// Switches between side-by-side two-pane layout on wide iPadOS windows and a
/// single-column stack on iPhone, Slide Over, narrow Split View, or accessibility sizes.
struct AdaptiveWorkspaceColumns<Primary: View, Secondary: View>: View {
    let metrics: IOSLayoutMetrics
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let secondary: () -> Secondary

    var body: some View {
        if metrics.usesTwoPaneWorkspace {
            HStack(alignment: .top, spacing: metrics.paneSpacing) {
                primary()
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                secondary()
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        } else {
            VStack(alignment: .leading, spacing: 20) {
                primary()
                secondary()
            }
        }
    }
}

/// Displays English transfer codes and 4-word verification phrases strictly left-to-right
/// inside right-to-left locales (`ar`, `fa`, `he`, `ur`) per `docs/design.md`.
struct LtrIsolatedText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .environment(\.layoutDirection, .leftToRight)
    }
}

/// Cross-app Drag & Drop item accepted by TotalDrop on iPadOS (Files, Photos, Safari, Notes).
///
/// Incoming files are copied immediately into an isolated sandbox staging folder
/// (`TotalDropDropStaging/<uuid>/<safeName>`) with path-traversal guards so the Rust
/// transfer session can safely read them after the UIKit drag session closes.
public enum DroppedTransferItem: Transferable, Equatable, Sendable {
    case file(URL)
    case text(String)

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let accessed = received.file.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    received.file.stopAccessingSecurityScopedResource()
                }
            }
            let fm = FileManager()
            // Reject symlinks before staging into the sandbox container.
            if let sourceAttrs = try? fm.attributesOfItem(atPath: received.file.path),
               (sourceAttrs[.type] as? FileAttributeType) == .typeSymbolicLink
            {
                throw CocoaError(.fileReadNoPermission)
            }

            let safeName = received.file.lastPathComponent.precomposedStringWithCanonicalMapping
            guard !safeName.isEmpty,
                  safeName != ".",
                  safeName != "..",
                  !safeName.contains("/"),
                  !safeName.contains("\\"),
                  !safeName.contains("\0")
            else {
                throw CocoaError(.fileReadInvalidFileName)
            }

            let stagingDir = fm.temporaryDirectory
                .appendingPathComponent("TotalDropDropStaging", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            let destination = stagingDir.appendingPathComponent(safeName)
            do {
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.copyItem(at: received.file, to: destination)
                return DroppedTransferItem.file(destination)
            } catch {
                try? fm.removeItem(at: stagingDir)
                throw error
            }
        }
        ProxyRepresentation(importing: { (text: String) in
            DroppedTransferItem.text(text)
        })
    }
}

extension View {
    /// Applies native iPadOS trackpad/mouse pointer hover lift on iOS/iPadOS.
    @ViewBuilder
    func totalDropPointerHover() -> some View {
        #if os(iOS)
        self.hoverEffect(.automatic)
        #else
        self
        #endif
    }
}

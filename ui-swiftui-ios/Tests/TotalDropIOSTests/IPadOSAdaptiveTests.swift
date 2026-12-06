// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import TotalDropIOS

@Suite("TotalDrop iPadOS Multitasking, Input, L10n & Kose Mark")
struct IPadOSAdaptiveTests {
    private let bridge = LiveRustMobileBridge()

    @Test("Resolves compact, medium, and expanded iPadOS multitasking breakpoints")
    func adaptiveWindowBreakpoints() {
        let iphone = IOSLayoutMetrics.resolve(
            containerWidth: 390,
            isRegularHorizontal: false,
            dynamicTypeSize: .large
        )
        #expect(iphone.sizeClass == .compact)
        #expect(!iphone.usesTwoPaneWorkspace)
        #expect(!iphone.usesSidebarNavigation)
        #expect(iphone.minTapHeight == 44)

        let slideOver = IOSLayoutMetrics.resolve(
            containerWidth: 320,
            isRegularHorizontal: false,
            dynamicTypeSize: .large
        )
        #expect(slideOver.sizeClass == .compact)
        #expect(!slideOver.usesTwoPaneWorkspace)

        let halfSplitView = IOSLayoutMetrics.resolve(
            containerWidth: 640,
            isRegularHorizontal: true,
            dynamicTypeSize: .large
        )
        #expect(halfSplitView.sizeClass == .medium)
        #expect(!halfSplitView.usesTwoPaneWorkspace)
        #expect(halfSplitView.usesSidebarNavigation)
        #expect(halfSplitView.readableMaxWidth == 640)

        let ipadFullScreen = IOSLayoutMetrics.resolve(
            containerWidth: 1024,
            isRegularHorizontal: true,
            dynamicTypeSize: .large
        )
        #expect(ipadFullScreen.sizeClass == .expanded)
        #expect(ipadFullScreen.usesTwoPaneWorkspace)
        #expect(ipadFullScreen.usesSidebarNavigation)
        #expect(ipadFullScreen.readableMaxWidth == 1040)

        let ipadPro13 = IOSLayoutMetrics.resolve(
            containerWidth: 1366,
            isRegularHorizontal: true,
            dynamicTypeSize: .large
        )
        #expect(ipadPro13.sizeClass == .expanded)
        #expect(ipadPro13.usesTwoPaneWorkspace)
    }

    @Test("Collapses iPadOS two-pane layout to single column under accessibility Dynamic Type")
    func accessibilityDynamicTypeCollapse() {
        let ax1 = IOSLayoutMetrics.resolve(
            containerWidth: 1366,
            isRegularHorizontal: true,
            dynamicTypeSize: .accessibility1
        )
        #expect(ax1.sizeClass == .expanded)
        #expect(!ax1.usesTwoPaneWorkspace)
        #expect(ax1.readableMaxWidth == 720)
        #expect(ax1.minTapHeight == 56)

        let ax5 = IOSLayoutMetrics.resolve(
            containerWidth: 1366,
            isRegularHorizontal: true,
            dynamicTypeSize: .accessibility5
        )
        #expect(!ax5.usesTwoPaneWorkspace)
        #expect(ax5.minTapHeight == 68)
    }

    @Test("Coordinates active transfer busy guard across multiple iPadOS windows")
    @MainActor
    func multiWindowBusyCoordination() throws {
        let coordinator = ActiveTransferCoordinator()
        let windowA = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            coordinator: coordinator
        )
        let windowB = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            coordinator: coordinator
        )

        #expect(coordinator.tryClaim(windowID: windowA.windowID))
        #expect(!windowA.isAnyTransferBusy)
        #expect(windowB.isAnyTransferBusy)

        let dropped = windowB.handleDroppedItems([.text("blocked while window A is active")])
        #expect(!dropped)
        #expect(windowB.bannerMessage != nil)
        #expect(windowB.sendTextDraft.isEmpty)

        windowB.bannerMessage = nil
        let link = try #require(URL(string: "https://totaldrop.app/r#7-harbor-rocket"))
        windowB.handleUniversalLink(link)
        #expect(windowB.bannerMessage != nil)
        #expect(windowB.receiveCodeInput.isEmpty)

        coordinator.release(windowID: windowA.windowID)
        #expect(!windowB.isAnyTransferBusy)
        #expect(windowB.handleDroppedItems([.text("allowed after release")]))
        #expect(windowB.sendMode == .text)
        #expect(windowB.sendTextDraft == "allowed after release")

        // Closing/dismissing an active iPadOS scene must release coordinator ownership
        // immediately so remaining windows never deadlock.
        #expect(coordinator.tryClaim(windowID: windowA.windowID))
        #expect(windowB.isAnyTransferBusy)
        windowA.handleSceneDismissal()
        #expect(coordinator.activeWindowID == nil)
        #expect(!windowB.isAnyTransferBusy)
    }

    @Test("Stages cross-app Drag & Drop files, deduplicates collisions, and cleans up temp folders")
    @MainActor
    func dragAndDropFileStagingAndCleanup() throws {
        let coordinator = ActiveTransferCoordinator()
        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            coordinator: coordinator
        )

        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TotalDropDropStaging", isDirectory: true)
        let tempDirA = stagingRoot.appendingPathComponent("Test-\(UUID().uuidString)", isDirectory: true)
        let tempDirB = stagingRoot.appendingPathComponent("Test-\(UUID().uuidString)", isDirectory: true)
        let tempDirDup = stagingRoot.appendingPathComponent("Test-\(UUID().uuidString)", isDirectory: true)
        let tempDirBusy = stagingRoot.appendingPathComponent("Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDirB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDirDup, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDirBusy, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDirA)
            try? FileManager.default.removeItem(at: tempDirB)
            try? FileManager.default.removeItem(at: tempDirDup)
            try? FileManager.default.removeItem(at: tempDirBusy)
        }

        let file1 = tempDirA.appendingPathComponent("Report.pdf")
        let collision = tempDirDup.appendingPathComponent("report.pdf")
        let bidiFile = tempDirB.appendingPathComponent("photo\u{202E}gpj.app")
        let busyFile = tempDirBusy.appendingPathComponent("blocked.txt")
        try Data("pdf".utf8).write(to: file1)
        try Data("dup".utf8).write(to: collision)
        try Data("img".utf8).write(to: bidiFile)
        try Data("busy".utf8).write(to: busyFile)

        let accepted = model.handleDroppedItems([
            .file(file1),
            .file(collision),
            .file(bidiFile),
        ])
        #expect(accepted)
        #expect(model.selectedTab == .send)
        #expect(model.sendMode == .files)
        #expect(model.selectedURLs.count == 2)
        #expect(model.displayFilename(for: bidiFile) == "photo<U+202E>gpj.app")
        #expect(model.bannerMessage != nil)
        // Rejected duplicate drop staging directory must be cleaned immediately.
        #expect(!FileManager.default.fileExists(atPath: tempDirDup.path))

        // Rejected busy drop staging directory must also be cleaned immediately.
        let otherWindow = UUID()
        #expect(coordinator.tryClaim(windowID: otherWindow))
        #expect(!model.handleDroppedItems([.file(busyFile)]))
        #expect(!FileManager.default.fileExists(atPath: tempDirBusy.path))
        coordinator.release(windowID: otherWindow)

        model.clearSelectedFiles()
        #expect(model.selectedURLs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tempDirA.path))
        #expect(!FileManager.default.fileExists(atPath: tempDirB.path))
    }

    @Test("Validates inline Text Send limits, hidden Bidi warnings, clipboard guard, and keyboard shortcuts")
    @MainActor
    func inlineTextSendClipboardAndKeyboardActions() {
        let coordinator = ActiveTransferCoordinator()
        let model = IOSAppModel(
            bridge: bridge,
            preferredLanguages: ["en-US"],
            numericLocale: "en_US",
            registerBackgroundTasks: false,
            coordinator: coordinator
        )

        model.toggleSendMode()
        #expect(model.sendMode == .text)

        model.loadClipboardIntoSendText(nil)
        #expect(model.bannerMessage == model.l10n("sendClipboardEmpty", fallback: "The clipboard holds no text."))

        model.loadClipboardIntoSendText("hello\u{202E}world")
        #expect(model.sendTextDraft == "hello\u{202E}world")
        #expect(model.sendTextInspection?.hadHiddenControls == true)
        #expect(model.canStartSend)

        // Existing typed text must not be overwritten by Send Clipboard.
        model.loadClipboardIntoSendText("replacement")
        #expect(model.sendTextDraft == "hello\u{202E}world")
        #expect(
            model.bannerMessage
                == model.l10n(
                    "sendClipboardKept",
                    fallback: "The text already typed is kept; the clipboard was not used."
                )
        )

        // Text exceeding 1 MiB (`totaldrop_core::MAX_TEXT`) must be rejected cleanly.
        model.sendTextDraft = String(repeating: "a", count: IOSAppModel.maxInlineTextBytes + 1)
        #expect(model.isSendTextTooLong)
        #expect(!model.canStartSend)

        let tokenBefore = model.filePickerRequestToken
        model.requestOpenFilePicker()
        #expect(model.sendMode == .files)
        #expect(model.filePickerRequestToken == tokenBefore + 1)

        model.rendezvousServer = "http://insecure.example"
        #expect(!model.isRendezvousServerValid)
        // Rust validator rejects malformed or Bidi-spoofed wss:// URLs too.
        model.rendezvousServer = "wss://rendezvous.example/\u{202E}bad"
        #expect(!model.isRendezvousServerValid)
        model.relayServer = "wss://relay.example/\u{202E}bad"
        #expect(!model.isRelayServerValid)
        model.resetDefaultServers()
        #expect(model.relayServer == "wss://relay.totaldrop.app/v0/relay")
        #expect(model.isRendezvousServerValid)
        #expect(model.isRelayServerValid)
    }

    @Test("Resolves 35-language l10n keys and enforces LTR isolation across RTL locales")
    @MainActor
    func localizationAndRtlIsolation() {
        let requiredKeys = [
            "homeSendTitle",
            "homeReceiveTitle",
            "settings",
            "sendTitle",
            "sendText",
            "sendDropHere",
            "receiveTitle",
            "verificationTitle",
            "copyText",
            "errorInvalidCode",
        ]

        for locale in ["en-US", "tr-TR", "ar-SA", "he-IL", "fa-IR", "ur-PK", "ja-JP"] {
            let model = IOSAppModel(
                bridge: bridge,
                preferredLanguages: [locale],
                numericLocale: locale.replacingOccurrences(of: "-", with: "_"),
                registerBackgroundTasks: false,
                coordinator: ActiveTransferCoordinator()
            )
            let expectRtl = ["ar-SA", "he-IL", "fa-IR", "ur-PK"].contains(locale)
            #expect(model.layoutDirection == (expectRtl ? .rightToLeft : .leftToRight))
            for key in requiredKeys {
                let value = model.uiBundle.strings[key] ?? ""
                #expect(!value.isEmpty, "Missing key \(key) for locale \(locale)")
            }
        }

        let isolated = IOSAppModel.isolateLTR("7-harbor-rocket")
        #expect(isolated == "\u{2068}7-harbor-rocket\u{2069}")
    }

    @Test("Evaluates canonical Kose mark geometry and 3.2 s quarter-turn motion respecting Reduce Motion")
    func koseMarkGeometryAndMotion() {
        let bounds = KoseMarkShape().path(in: CGRect(x: 0, y: 0, width: 112, height: 112)).boundingRect
        #expect(abs(bounds.minX - 13.0) < 0.01)
        #expect(abs(bounds.minY - 15.0) < 0.01)
        #expect(abs(bounds.width - 84.0) < 0.01)
        #expect(abs(bounds.height - 84.0) < 0.01)

        // Resting and Reduce Motion always stay at 0 degrees.
        #expect(KoseMarkMotion.rotationDegrees(at: 0.4, isActive: false, reduceMotion: false) == 0.0)
        #expect(KoseMarkMotion.rotationDegrees(at: 0.4, isActive: true, reduceMotion: true) == 0.0)

        // Active 3.2 s cycle: 0.6 s turn + 0.2 s pause per 90-degree quarter.
        #expect(KoseMarkMotion.rotationDegrees(at: 0.0, isActive: true, reduceMotion: false) == 0.0)
        let midTurn = KoseMarkMotion.rotationDegrees(at: 0.3, isActive: true, reduceMotion: false)
        #expect(midTurn > 35.0 && midTurn < 55.0)
        #expect(abs(KoseMarkMotion.rotationDegrees(at: 0.6, isActive: true, reduceMotion: false) - 90.0) < 0.01)
        #expect(abs(KoseMarkMotion.rotationDegrees(at: 0.75, isActive: true, reduceMotion: false) - 90.0) < 0.01)
        #expect(abs(KoseMarkMotion.rotationDegrees(at: 1.4, isActive: true, reduceMotion: false) - 180.0) < 0.01)
        #expect(abs(KoseMarkMotion.rotationDegrees(at: 2.2, isActive: true, reduceMotion: false) - 270.0) < 0.01)
        #expect(abs(KoseMarkMotion.rotationDegrees(at: 3.2, isActive: true, reduceMotion: false)) < 0.01)
    }
}

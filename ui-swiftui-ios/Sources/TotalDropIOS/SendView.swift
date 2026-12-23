// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreImage.CIFilterBuiltins
import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Staged file representation for photos and videos selected via `PhotosPicker`
/// so large videos stream via temporary files instead of loading into memory.
public struct StagedPhotoMedia: Transferable, Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .data) { received in
            let stagedDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("TotalDropStagedMedia", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)
            let rawName = received.file.lastPathComponent
            let safeName = IOSAppModel.isSafeSingleFilename(rawName)
                ? rawName.precomposedStringWithCanonicalMapping
                : "media.bin"
            let destURL = stagedDir.appendingPathComponent(safeName)
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.copyItem(at: received.file, to: destURL)
            return Self(url: destURL)
        }
    }
}

/// Native iPhone SwiftUI Send screen with full 35-language localization,
/// VoiceOver hints, Dynamic Type up to `.accessibility5`, file/photo/text sending,
/// and reduced-motion-aware Beam Drop mark animation.
public struct SendView: View {
    @Bindable var model: IOSAppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var showingFilePicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var pendingPhotoImports = 0
    @State private var copiedCode = false
    @State private var showingStopConfirm = false

    public init(model: IOSAppModel) {
        self.model = model
    }

    private var minTapHeight: CGFloat {
        dynamicTypeSize >= .accessibility3 ? 68 : (dynamicTypeSize.isAccessibilitySize ? 56 : 44)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch model.phase {
                case .preparing(let isText):
                    preparingCard(isText: isText)
                case .waitingForPeer(let code, let link, let spokenCode, let shareMessage, _):
                    waitingCodeCard(
                        code: code,
                        universalLink: link,
                        spokenCode: spokenCode,
                        shareMessage: shareMessage
                    )
                case .transferring(let isSending, let percent, let percentText, let summary, let words)
                    where isSending:
                    progressCard(
                        percent: percent,
                        percentText: percentText,
                        summary: summary,
                        words: words
                    )
                case .finished(let isSending, _, let headline, let message, _, _, _, _, let filesFailed, _)
                    where isSending:
                    doneCard(headline: headline, message: message, filesFailed: filesFailed)
                case .failed(let headline, let cause, let detail):
                    errorCard(headline: headline, cause: cause, detail: detail)
                default:
                    selectionSection
                }
            }
            .padding()
        }
        .navigationTitle(model.sendMode == .text ? model.l10n("sendText") : model.l10n("sendTitle"))
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: [.item, .folder],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                model.addSelectedURLs(urls)
            case .failure:
                model.bannerMessage = model.l10n("sendAddFailed")
            }
        }
        .onChange(of: selectedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            let itemsToLoad = newItems
            selectedPhotoItems = []
            pendingPhotoImports += itemsToLoad.count
            Task { @MainActor in
                defer {
                    pendingPhotoImports = max(0, pendingPhotoImports - itemsToLoad.count)
                }
                var staged: [URL] = []
                var anyFailed = false
                for item in itemsToLoad {
                    if let media = try? await item.loadTransferable(type: StagedPhotoMedia.self) {
                        staged.append(media.url)
                    } else {
                        anyFailed = true
                    }
                }
                if !staged.isEmpty {
                    model.addSelectedURLs(staged, isStagedTemporary: true)
                }
                if anyFailed {
                    model.bannerMessage = model.l10n("sendAddFailed")
                }
            }
        }
        .confirmationDialog(
            model.l10n("cancelTransferTitle"),
            isPresented: $showingStopConfirm,
            titleVisibility: .visible
        ) {
            Button(model.l10n("stop"), role: .destructive) {
                model.stopTransfer()
            }
            Button(model.l10n("keepGoing"), role: .cancel) {}
        } message: {
            Text(model.l10n("cancelTransferBody"))
        }
    }

    private var selectionSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker(model.l10n("homeSendTitle"), selection: $model.sendMode) {
                Text(model.l10n("sendTitle")).tag(IOSSendMode.files)
                Text(model.l10n("sendText")).tag(IOSSendMode.text)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel(model.l10n("homeSendTitle"))

            if model.sendMode == .files {
                fileSelectionContent
            } else {
                textSelectionContent
            }

            Toggle(
                isOn: Binding(
                    get: { model.strongerCode },
                    set: { newValue in
                        _ = model.saveSettings(strongerCode: newValue)
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.l10n("sendStrongCode"))
                        .font(.body)
                    Text(model.l10n("sendStrongCodeHint"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minHeight: minTapHeight)

            Text(model.l10n("homeFooter"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var fileSelectionContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.selectedURLs.isEmpty {
                VStack(spacing: 12) {
                    BeamDropMarkView(size: 48)
                    Text(model.l10n("sendEmpty"))
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    Text(model.l10n("sendEmptyHint"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(24)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
            } else {
                if let summary = model.selectedFilesSummary() {
                    Text(summary)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(model.selectedURLs, id: \.self) { url in
                    let safeName = model.displayFilename(for: url)
                    AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                        Text(safeName)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button(role: .destructive) {
                            model.removeSelectedURL(url)
                        } label: {
                            Label(model.l10n("sendRemove"), systemImage: "trash")
                        }
                        .frame(minHeight: minTapHeight)
                        .accessibilityLabel("\(model.l10n("sendRemove")) \(safeName)")
                    }
                    .padding(12)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }

            let pickTitle = model.l10n("pickTitle")
            let tapHeight = minTapHeight
            AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                Button {
                    showingFilePicker = true
                } label: {
                    Label(model.l10n("sendAddFiles"), systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity, minHeight: tapHeight)
                }
                .buttonStyle(.bordered)

                PhotosPicker(
                    selection: $selectedPhotoItems,
                    matching: .any(of: [.images, .videos])
                ) {
                    Label(pickTitle, systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity, minHeight: tapHeight)
                }
                .buttonStyle(.bordered)
            }

            Button {
                copiedCode = false
                model.startSend()
            } label: {
                Text(model.l10n("sendCreateCode"))
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.selectedURLs.isEmpty || pendingPhotoImports > 0)
        }
    }

    private var textSelectionContent: some View {
        let inspection = model.inspectSendText(model.sendTextInput)
        let isTooLong = inspection?.tooLong ?? false

        return VStack(alignment: .leading, spacing: 14) {
            Text(model.l10n("sendTextHint"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $model.sendTextInput)
                .font(.body)
                .frame(minHeight: 140)
                .padding(8)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel(model.l10n("sendText"))

            if let inspection {
                HStack {
                    Text("\(inspection.formattedSize) / \(inspection.formattedLimit)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(isTooLong ? .red : .secondary)
                    Spacer(minLength: 8)
                }

                if let tooLongMessage = inspection.tooLongMessage {
                    Label(tooLongMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if inspection.hasHiddenControls {
                    Label(model.l10n("sendTextHidden"), systemImage: "exclamationmark.shield.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if inspection.shortened {
                    Text(model.l10n("sendTextShortened"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Button {
                pasteClipboardForTextSend()
            } label: {
                Label(model.l10n("sendClipboard"), systemImage: "doc.on.clipboard")
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
            }
            .buttonStyle(.bordered)

            Button {
                copiedCode = false
                model.startSendText(model.sendTextInput)
            } label: {
                Text(model.l10n("sendCreateCode"))
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.sendTextInput.isEmpty || isTooLong || model.sendTextInput.utf8.contains(0))
        }
    }

    private func pasteClipboardForTextSend() {
        #if canImport(UIKit)
        guard let pasted = UIPasteboard.general.string, !pasted.isEmpty else {
            model.bannerMessage = model.l10n("sendClipboardEmpty")
            return
        }
        if !model.sendTextInput.isEmpty {
            model.bannerMessage = model.l10n("sendClipboardKept")
            return
        }
        model.sendTextInput = pasted
        #endif
    }

    private func waitingCodeCard(
        code: String,
        universalLink: String,
        spokenCode: String,
        shareMessage: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                BeamDropMarkView(size: 36, isPulsing: true)
                Text(model.l10n("sendWaiting"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(model.l10n("sendYourCode"))
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Text(code)
                .font(.system(.title, design: .monospaced).weight(.bold))
                .environment(\.layoutDirection, .leftToRight)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(model.l10n("sendYourCode")): \(spokenCode)")

            Text(model.l10n("sendCodeHint"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            #if canImport(UIKit)
            if let qr = Self.generateQRImage(payload: universalLink) {
                Image(uiImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? 240 : 180)
                    .padding(12)
                    .background(.white, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityLabel("\(model.l10n("sendYourCode")): \(spokenCode)")
                Text(model.l10n("sendQrHint"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            #endif

            AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = code
                    #endif
                    copiedCode = true
                } label: {
                    Label(
                        copiedCode ? model.l10n("sendCopied") : model.l10n("sendCopy"),
                        systemImage: copiedCode ? "checkmark" : "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
                }
                .buttonStyle(.bordered)

                if let url = URL(string: universalLink) {
                    ShareLink(
                        item: url,
                        message: Text(shareMessage)
                    ) {
                        Label(model.l10n("sendShare"), systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity, minHeight: minTapHeight)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Text(model.l10n("sameNetworkNote"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(role: .destructive) {
                model.stopTransfer()
            } label: {
                Text(model.l10n("cancel"))
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
            }
            .buttonStyle(.bordered)
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func preparingCard(isText: Bool) -> some View {
        let _ = isText
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                BeamDropMarkView(size: 40, isPulsing: true)
                Text(model.l10n("sendPreparing"))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(role: .destructive) {
                model.stopTransfer()
            } label: {
                Text(model.l10n("cancel"))
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
            }
            .buttonStyle(.bordered)
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func progressCard(
        percent: Int,
        percentText: String,
        summary: String,
        words: [String]
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                BeamDropMarkView(size: 40, isPulsing: true)
                Text(percent == 0 ? model.l10n("sendWaitingAccept") : model.l10n("sendSending"))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !words.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.l10n("verificationTitle"))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(words.joined(separator: " · "))
                        .font(.headline.monospaced())
                        .environment(\.layoutDirection, .leftToRight)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("\(model.l10n("verificationTitle")): \(words.joined(separator: ", "))")
                    Text(model.l10n("verificationHint"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }

            ProgressView(value: Double(percent), total: 100.0) {
                Text("\(model.l10n("sendSending")) (\(percentText))")
            } currentValueLabel: {
                Text(summary)
                    .font(.footnote.monospacedDigit())
            }

            Button(role: .destructive) {
                showingStopConfirm = true
            } label: {
                Text(model.l10n("stop"))
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
            }
            .buttonStyle(.bordered)
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func doneCard(headline: String, message: String, filesFailed: Int) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                if filesFailed == 0 {
                    BeamDropMarkView(size: 44, isDone: true)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                Text(headline)
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                model.clearSelectedURLs()
                model.sendTextInput = ""
                model.phase = .idle
            } label: {
                Text(model.l10n("done"))
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func errorCard(headline: String, cause: String?, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(headline, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            if let cause {
                Text(cause)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup(model.l10n("moreInfo")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.l10n("technicalDetail"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(detail)
                        .font(.caption.monospaced())
                        .environment(\.layoutDirection, .leftToRight)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button {
                model.phase = .idle
            } label: {
                Text(model.l10n("tryAgain"))
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    #if canImport(UIKit)
    static func generateQRImage(payload: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 7, y: 7))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
    #endif
}

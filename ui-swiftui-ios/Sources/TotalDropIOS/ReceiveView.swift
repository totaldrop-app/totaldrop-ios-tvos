// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import PhotosUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Native iPhone SwiftUI Receive screen with full 35-language localization,
/// BIP-39 word suggestions, camera & photo QR scanning, VoiceOver labels,
/// Dynamic Type up to `.accessibility5`, and reduced-motion-aware Köşe mark.
public struct ReceiveView: View {
    @Bindable var model: IOSAppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var showingQRScanner = false
    @State private var selectedQRPhotoItem: PhotosPickerItem?
    @State private var copiedReceivedText = false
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
                case .connecting(let code):
                    connectingSection(code: code)
                case .incomingOffer(
                    _,
                    _,
                    _,
                    let isText,
                    let headline,
                    let summaryLine,
                    let words,
                    let names,
                    let moreNamesLine,
                    let hasHiddenControls
                ):
                    offerSection(
                        isText: isText,
                        headline: headline,
                        summaryLine: summaryLine,
                        words: words,
                        names: names,
                        moreNamesLine: moreNamesLine,
                        hasHiddenControls: hasHiddenControls
                    )
                case .transferring(let isSending, let percent, let percentText, let summary, let words)
                    where !isSending:
                    receivingProgressSection(
                        percent: percent,
                        percentText: percentText,
                        summary: summary,
                        words: words
                    )
                case .finished(
                    let isSending,
                    let isText,
                    let headline,
                    let message,
                    let rawText,
                    let sanitizedText,
                    let textShortened,
                    let textHadHiddenControls,
                    let filesFailed,
                    let savedPaths
                ) where !isSending:
                    finishedSection(
                        isText: isText,
                        headline: headline,
                        message: message,
                        rawText: rawText,
                        sanitizedText: sanitizedText,
                        textShortened: textShortened,
                        textHadHiddenControls: textHadHiddenControls,
                        filesFailed: filesFailed,
                        savedPaths: savedPaths
                    )
                case .failed(let headline, let cause, let detail):
                    failedSection(headline: headline, cause: cause, detail: detail)
                default:
                    codeInputSection
                }
            }
            .padding()
        }
        .navigationTitle(model.l10n("receiveTitle"))
        .sheet(isPresented: $showingQRScanner) {
            QRCodeScannerSheet(
                title: model.l10n("receiveTitle"),
                cancelTitle: model.l10n("cancel"),
                hintText: model.l10n("sendQrHint"),
                unavailableText: model.l10n("receiveCodeHelp"),
                onScanned: { payload in
                    showingQRScanner = false
                    _ = model.applyScannedQRPayload(payload)
                },
                onDismiss: {
                    showingQRScanner = false
                }
            )
        }
        .onChange(of: selectedQRPhotoItem) { _, newItem in
            guard let newItem else { return }
            selectedQRPhotoItem = nil
            Task { @MainActor in
                guard let data = try? await newItem.loadTransferable(type: Data.self),
                      let payload = QRImageDecoder.decodeQRCode(from: data)
                else {
                    model.bannerMessage = model.l10n("receiveQrNotFound")
                    return
                }
                _ = model.applyScannedQRPayload(payload)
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

    private var codeInputSection: some View {
        let suggestionResult = model.codeSuggestions(for: model.receiveCodeInput, maxResults: 6)
        let suggestions = suggestionResult?.suggestions ?? []
        let completedPrefix = suggestionResult?.completedPrefix ?? ""

        return VStack(alignment: .leading, spacing: 16) {
            Text(model.l10n("receiveCodeHelp"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField(model.l10n("receiveCodeHint"), text: $model.receiveCodeInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.body, design: .monospaced))
                .environment(\.layoutDirection, .leftToRight)
                .padding(12)
                .frame(minHeight: minTapHeight)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel(model.l10n("receiveCodeLabel"))
                .accessibilityHint(model.l10n("receiveCodeHelp"))

            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.l10n("codeSuggestions"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(suggestions, id: \.self) { word in
                                Button {
                                    model.receiveCodeInput = "\(completedPrefix)\(word)"
                                } label: {
                                    Text(word)
                                        .font(.callout.monospaced())
                                        .environment(\.layoutDirection, .leftToRight)
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: minTapHeight)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }

            AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                Button {
                    #if canImport(UIKit)
                    if let pasted = UIPasteboard.general.string {
                        model.receiveCodeInput = model.extractClipboardCode(pasted)
                    }
                    #endif
                } label: {
                    Label(model.l10n("receivePaste"), systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity, minHeight: minTapHeight)
                }
                .buttonStyle(.bordered)

                Button {
                    copiedReceivedText = false
                    model.connectToSender()
                } label: {
                    Text(model.l10n("receiveConnect"))
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: minTapHeight)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.receiveCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            let fromImageLabel = model.l10n("receiveFromImage")
            let tapHeight = minTapHeight
            AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                Button {
                    showingQRScanner = true
                } label: {
                    Label(model.l10n("sendQrHint"), systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity, minHeight: tapHeight)
                }
                .buttonStyle(.bordered)

                PhotosPicker(
                    selection: $selectedQRPhotoItem,
                    matching: .images
                ) {
                    Label(fromImageLabel, systemImage: "photo.badge.magnifyingglass")
                        .frame(maxWidth: .infinity, minHeight: tapHeight)
                }
                .buttonStyle(.bordered)
            }

            Text(model.l10n("sameNetworkNote"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func connectingSection(code: String) -> some View {
        let spoken = IOSAppModel.spokenVoiceOverCode(code)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                BeamDropMarkView(size: 40, isPulsing: true)
                Text(model.l10n("receiveConnecting"))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(code)
                .font(.system(.title3, design: .monospaced))
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityLabel("\(model.l10n("receiveCodeLabel")): \(spoken)")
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

    private func offerSection(
        isText: Bool,
        headline: String,
        summaryLine: String,
        words: [String],
        names: [String],
        moreNamesLine: String?,
        hasHiddenControls: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(headline.isEmpty ? (isText ? model.l10n("receiveOfferText") : model.l10n("receiveOffer")) : headline)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)

            if !summaryLine.isEmpty {
                Text(summaryLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if hasHiddenControls {
                Label(
                    model.l10n("receiveTextHidden"),
                    systemImage: "exclamationmark.shield.fill"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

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

            ForEach(Array(names.prefix(10).enumerated()), id: \.offset) { _, name in
                Text("• \(name)")
                    .font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let moreNamesLine, !moreNamesLine.isEmpty {
                Text(moreNamesLine)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                Button(role: .destructive) {
                    model.declineOffer()
                } label: {
                    Text(model.l10n("receiveDecline"))
                        .frame(maxWidth: .infinity, minHeight: minTapHeight)
                }
                .buttonStyle(.bordered)

                Button {
                    model.acceptOffer()
                } label: {
                    Text(model.l10n("receiveAccept"))
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: minTapHeight)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func receivingProgressSection(
        percent: Int,
        percentText: String,
        summary: String,
        words: [String]
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                BeamDropMarkView(size: 40, isPulsing: true)
                Text(model.l10n("receiveReceiving"))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !words.isEmpty {
                Text(words.joined(separator: " · "))
                    .font(.subheadline.monospaced())
                    .environment(\.layoutDirection, .leftToRight)
                    .accessibilityLabel("\(model.l10n("verificationTitle")): \(words.joined(separator: ", "))")
            }
            ProgressView(value: Double(percent), total: 100.0) {
                Text("\(model.l10n("receiveReceiving")) (\(percentText))")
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

    private func finishedSection(
        isText: Bool,
        headline: String,
        message: String,
        rawText: String?,
        sanitizedText: String?,
        textShortened: Bool,
        textHadHiddenControls: Bool,
        filesFailed: Int,
        savedPaths: [String]
    ) -> some View {
        let savedURLs = savedPaths
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        return VStack(alignment: .leading, spacing: 14) {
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

            if filesFailed > 0 {
                Text(
                    model.formatMessage(
                        "sendSomeFailed",
                        args: ["count": .count(UInt64(filesFailed))]
                    )
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            if !message.isEmpty {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isText, let display = sanitizedText, !display.isEmpty {
                if textHadHiddenControls {
                    Label(model.l10n("receiveTextHidden"), systemImage: "exclamationmark.shield.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if textShortened {
                    Text(model.l10n("receiveTextShortened"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(display)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))

                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = rawText ?? display
                    #endif
                    copiedReceivedText = true
                } label: {
                    Label(
                        copiedReceivedText ? model.l10n("textCopied") : model.l10n("copyText"),
                        systemImage: copiedReceivedText ? "checkmark" : "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity, minHeight: minTapHeight)
                }
                .buttonStyle(.bordered)
            }

            if !isText && !savedURLs.isEmpty {
                ShareLink(items: savedURLs) {
                    Label(model.l10n("sendShare"), systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity, minHeight: minTapHeight)
                }
                .buttonStyle(.bordered)
            }

            Button {
                copiedReceivedText = false
                model.receiveCodeInput = ""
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

    private func failedSection(headline: String, cause: String?, detail: String) -> some View {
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
}

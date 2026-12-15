// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Universal iPhone and iPadOS SwiftUI Send screen with adaptive two-pane multitasking,
/// cross-app Drag & Drop, inline Text Send, hardware keyboard support, Kose brand motion,
/// VoiceOver cues, and Dynamic Type scaling up to `.accessibility5`.
public struct SendView: View {
    @Bindable var model: IOSAppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingFilePicker = false
    @State private var isDropTargeted = false
    @State private var copiedCodeFeedback = false

    public init(model: IOSAppModel) {
        self.model = model
    }

    public var body: some View {
        AdaptiveScrollWorkspace { metrics in
            if metrics.usesTwoPaneWorkspace {
                AdaptiveWorkspaceColumns(metrics: metrics) {
                    selectionPane(metrics: metrics)
                } secondary: {
                    statusOrActionPane(metrics: metrics, inTwoPane: true)
                }
            } else {
                compactBody(metrics: metrics)
            }
        }
        .navigationTitle(
            model.sendMode == .text
                ? model.l10n("sendText", fallback: "Send text")
                : model.l10n("sendTitle", fallback: "Send files")
        )
        .dropDestination(for: DroppedTransferItem.self) { items, _ in
            model.handleDroppedItems(items)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .onChange(of: model.filePickerRequestToken) { _, _ in
            if !model.isAnyTransferBusy {
                showingFilePicker = true
            }
        }
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: [.item, .folder],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                _ = model.addSelectedFileURLs(urls)
            }
        }
    }

    @ViewBuilder
    private func compactBody(metrics: IOSLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            switch model.phase {
            case .waitingForPeer(let code, let link, let spokenCode, let shareMessage):
                waitingCodeCard(
                    code: code,
                    universalLink: link,
                    spokenCode: spokenCode,
                    shareMessage: shareMessage,
                    metrics: metrics
                )
            case .transferring(let isSending, let percent, let percentText, let summary, let words) where isSending:
                progressCard(
                    percent: percent,
                    percentText: percentText,
                    summary: summary,
                    words: words,
                    metrics: metrics
                )
            case .finished(let message, _, _, _, _, _):
                doneCard(message: message, metrics: metrics)
            case .failed(let headline, let cause, let detail):
                errorCard(headline: headline, cause: cause, detail: detail, metrics: metrics)
            default:
                selectionPane(metrics: metrics)
                idleActionCard(metrics: metrics)
            }
        }
    }

    @ViewBuilder
    private func statusOrActionPane(metrics: IOSLayoutMetrics, inTwoPane: Bool) -> some View {
        switch model.phase {
        case .waitingForPeer(let code, let link, let spokenCode, let shareMessage):
            waitingCodeCard(
                code: code,
                universalLink: link,
                spokenCode: spokenCode,
                shareMessage: shareMessage,
                metrics: metrics
            )
        case .transferring(let isSending, let percent, let percentText, let summary, let words) where isSending:
            progressCard(
                percent: percent,
                percentText: percentText,
                summary: summary,
                words: words,
                metrics: metrics
            )
        case .finished(let message, _, _, _, _, _):
            doneCard(message: message, metrics: metrics)
        case .failed(let headline, let cause, let detail):
            errorCard(headline: headline, cause: cause, detail: detail, metrics: metrics)
        default:
            idleActionCard(metrics: metrics, showNetworkHint: inTwoPane)
        }
    }

    private func selectionPane(metrics: IOSLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker(
                model.l10n("homeSendTitle", fallback: "Send"),
                selection: $model.sendMode
            ) {
                Text(model.l10n("sendTitle", fallback: "Send files")).tag(IOSSendMode.files)
                Text(model.l10n("sendText", fallback: "Send text")).tag(IOSSendMode.text)
            }
            .pickerStyle(.segmented)
            .disabled(model.isAnyTransferBusy)

            if model.sendMode == .files {
                fileSelectionContent(metrics: metrics)
            } else {
                textSelectionContent(metrics: metrics)
            }
        }
        .opacity(model.phase.isBusy && metrics.usesTwoPaneWorkspace ? 0.65 : 1.0)
        .disabled(model.phase.isBusy && metrics.usesTwoPaneWorkspace)
    }

    private func fileSelectionContent(metrics: IOSLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 12) {
                Image(systemName: isDropTargeted ? "tray.and.arrow.down.fill" : "arrow.up.doc")
                    .font(.largeTitle)
                    .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)

                Text(
                    isDropTargeted
                        ? model.l10n("sendDropHere", fallback: "Drop files here")
                        : (model.selectedURLs.isEmpty
                            ? model.l10n("sendEmpty", fallback: "Nothing selected yet")
                            : model.l10n("sendDropHere", fallback: "Drop files here"))
                )
                .font(.headline)
                .multilineTextAlignment(.center)

                Text(
                    model.selectedURLs.isEmpty
                        ? model.l10n(
                            "sendEmptyHint",
                            fallback: "Add the files you want to send. The receiver gets exactly these, nothing else."
                        )
                        : model.l10n("sendDropHint", fallback: "You can also drag files onto this window.")
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: metrics.usesTwoPaneWorkspace ? 160 : 128)
            .padding(20)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(.thinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .strokeBorder(
                                isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.25),
                                style: StrokeStyle(lineWidth: isDropTargeted ? 2.5 : 1, dash: [7, 5])
                            )
                    )
            )

            if !model.selectedURLs.isEmpty {
                VStack(spacing: 10) {
                    ForEach(model.selectedURLs, id: \.self) { url in
                        let safeName = model.displayFilename(for: url)
                        AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                            Text(safeName)
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button(role: .destructive) {
                                model.removeSelectedFile(url)
                            } label: {
                                Label(
                                    model.l10n("sendRemove", fallback: "Remove"),
                                    systemImage: "trash"
                                )
                            }
                            .frame(minHeight: metrics.minTapHeight)
                            .totalDropPointerHover()
                            .accessibilityLabel("\(model.l10n("sendRemove", fallback: "Remove")) \(safeName)")
                        }
                        .padding(12)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }

            Button {
                showingFilePicker = true
            } label: {
                Label(
                    model.l10n("sendAddFiles", fallback: "Add files"),
                    systemImage: "plus.circle.fill"
                )
                .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
            }
            .buttonStyle(.bordered)
            .disabled(model.isAnyTransferBusy)
            .totalDropPointerHover()
        }
    }

    private func textSelectionContent(metrics: IOSLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $model.sendTextDraft)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: metrics.usesTwoPaneWorkspace ? 220 : 160)
                    .padding(10)
                    .accessibilityLabel(model.l10n("sendText", fallback: "Send text"))

                if model.sendTextDraft.isEmpty {
                    Text(model.l10n("sendTextHint", fallback: "Type or paste the text to send"))
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 18)
                        .allowsHitTesting(false)
                }
            }
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))

            if let inspection = model.sendTextInspection, inspection.hadHiddenControls {
                Label(
                    model.l10n(
                        "sendTextHidden",
                        fallback: "The text holds hidden characters, such as direction marks. They are sent with it."
                    ),
                    systemImage: "exclamationmark.shield.fill"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            if model.isSendTextTooLong {
                Label(
                    model.l10n(
                        "sendTextTooLong",
                        replacements: ["size": "1 MB"],
                        fallback: "A text can be at most 1 MB. Send a longer one as a file."
                    ),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.footnote)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                #if canImport(UIKit)
                model.loadClipboardIntoSendText(UIPasteboard.general.string)
                #else
                model.loadClipboardIntoSendText(nil)
                #endif
            } label: {
                Label(
                    model.l10n("sendClipboard", fallback: "Send clipboard"),
                    systemImage: "doc.on.clipboard"
                )
                .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
            }
            .buttonStyle(.bordered)
            .disabled(model.isAnyTransferBusy)
            .totalDropPointerHover()
        }
    }

    private func idleActionCard(metrics: IOSLayoutMetrics, showNetworkHint: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                KoseMarkView(state: .resting, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("TotalDrop")
                        .font(.headline)
                    Text(model.l10n("homeFooter", fallback: "End-to-end encrypted. No account, no email, no phone number."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Toggle(isOn: $model.strongerCode) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.l10n("sendStrongCode", fallback: "Stronger code"))
                        .font(.body)
                    Text(
                        model.l10n(
                            "sendStrongCodeHint",
                            fallback: "Three words instead of two: much harder to guess"
                        )
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minHeight: metrics.minTapHeight)
            .disabled(model.isAnyTransferBusy)

            Button {
                switch model.sendMode {
                case .files:
                    model.startSend()
                case .text:
                    model.startSendText(model.sendTextDraft)
                }
            } label: {
                Text(model.l10n("sendCreateCode", fallback: "Create code"))
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canStartSend)
            .totalDropPointerHover()

            if showNetworkHint {
                Text(
                    model.l10n(
                        "sameNetworkNote",
                        fallback: "Works across the internet. When the devices cannot reach each other directly, the encrypted transfer goes through the relay, which cannot read it."
                    )
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func waitingCodeCard(
        code: String,
        universalLink: String,
        spokenCode: String,
        shareMessage: String,
        metrics: IOSLayoutMetrics
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                KoseMarkView(state: .active, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.l10n("sendYourCode", fallback: "Your code"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(model.l10n("sendWaiting", fallback: "Waiting for the receiver…"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            LtrIsolatedText(code)
                .font(.system(.title, design: .monospaced).weight(.bold))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(model.l10n("sendYourCode", fallback: "Your code")): \(spokenCode)")

            Text(
                model.l10n(
                    "sendCodeHint",
                    fallback: "On the other device, open TotalDrop, tap Receive and enter this code."
                )
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            #if canImport(UIKit)
            if let qr = Self.generateQRImage(payload: universalLink) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? 240 : 184)
                        .padding(12)
                        .background(.white, in: RoundedRectangle(cornerRadius: 14))
                        .accessibilityLabel("QR: \(spokenCode)")

                    Text(
                        model.l10n(
                            "sendQrHint",
                            fallback: "Or scan this code with the other device's camera."
                        )
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            #endif

            AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = code
                    #endif
                    copiedCodeFeedback = true
                } label: {
                    Label(
                        copiedCodeFeedback
                            ? model.l10n("sendCopied", fallback: "Code copied")
                            : model.l10n("sendCopy", fallback: "Copy"),
                        systemImage: copiedCodeFeedback ? "checkmark" : "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
                }
                .buttonStyle(.bordered)
                .totalDropPointerHover()

                if let url = URL(string: universalLink) {
                    ShareLink(
                        item: url,
                        message: Text(shareMessage.isEmpty ? "TotalDrop: \(code)" : shareMessage)
                    ) {
                        Label(
                            model.l10n("sendShare", fallback: "Share"),
                            systemImage: "square.and.arrow.up"
                        )
                        .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
                    }
                    .buttonStyle(.borderedProminent)
                    .totalDropPointerHover()
                }
            }

            Button(role: .destructive) {
                copiedCodeFeedback = false
                model.stopTransfer()
            } label: {
                Text(model.l10n("cancel", fallback: "Cancel"))
                    .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
            }
            .buttonStyle(.bordered)
            .totalDropPointerHover()
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func progressCard(
        percent: Int,
        percentText: String,
        summary: String,
        words: [String],
        metrics: IOSLayoutMetrics
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                KoseMarkView(state: .active, size: 32)
                Text("\(model.l10n("sendSending", fallback: "Sending")) · \(percentText)")
                    .font(.headline.monospacedDigit())
            }

            if !words.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.l10n("verificationTitle", fallback: "Verification words"))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    LtrIsolatedText(words.joined(separator: " · "))
                        .font(.headline.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(
                            "\(model.l10n("verificationTitle", fallback: "Verification words")): \(words.joined(separator: ", "))"
                        )
                    Text(
                        model.l10n(
                            "verificationHint",
                            fallback: "The other person sees the same four words. If they differ, stop."
                        )
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }

            ProgressView(value: Double(percent), total: 100.0) {
                Text(model.l10n("sendSending", fallback: "Sending"))
            } currentValueLabel: {
                Text(summary.isEmpty ? percentText : "\(percentText) · \(summary)")
                    .font(.footnote.monospacedDigit())
            }

            Button(role: .destructive) {
                model.stopTransfer()
            } label: {
                Text(model.l10n("stop", fallback: "Stop"))
                    .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
            }
            .buttonStyle(.bordered)
            .totalDropPointerHover()
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func doneCard(message: String, metrics: IOSLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                KoseMarkView(state: .done, size: 36)
                Text(model.l10n("sendDone", fallback: "Sent and verified"))
                    .font(.title3.weight(.semibold))
            }
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                copiedCodeFeedback = false
                model.clearSelectedFiles()
                model.sendTextDraft = ""
                model.phase = .idle
            } label: {
                Text(model.l10n("done", fallback: "Done"))
                    .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
            }
            .buttonStyle(.borderedProminent)
            .totalDropPointerHover()
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func errorCard(
        headline: String,
        cause: String?,
        detail: String,
        metrics: IOSLayoutMetrics
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(headline, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.red)
            if let cause {
                Text(cause)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup(model.l10n("moreInfo", fallback: "Details")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        model.l10n(
                            "technicalDetail",
                            fallback: "Technical message in English, to include when you report a problem:"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    LtrIsolatedText(detail)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 4)
            }
            Button {
                model.phase = .idle
            } label: {
                Text(model.l10n("tryAgain", fallback: "Try again"))
                    .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
            }
            .buttonStyle(.borderedProminent)
            .totalDropPointerHover()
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

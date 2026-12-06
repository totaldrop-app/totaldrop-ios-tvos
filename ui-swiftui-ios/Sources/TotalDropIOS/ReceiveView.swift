// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Universal iPhone and iPadOS SwiftUI Receive screen with adaptive two-pane multitasking,
/// LTR code and verification word isolation, sanitized inline text preview with exact raw Copy,
/// Kose brand motion, VoiceOver cues, and Dynamic Type scaling up to `.accessibility5`.
public struct ReceiveView: View {
    @Bindable var model: IOSAppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var copiedReceivedText = false

    public init(model: IOSAppModel) {
        self.model = model
    }

    public var body: some View {
        AdaptiveScrollWorkspace { metrics in
            if metrics.usesTwoPaneWorkspace {
                AdaptiveWorkspaceColumns(metrics: metrics) {
                    codeInputSection(metrics: metrics)
                        .opacity(model.phase.isBusy ? 0.65 : 1.0)
                        .disabled(model.phase.isBusy)
                } secondary: {
                    receiveDetailPane(metrics: metrics)
                }
            } else {
                compactBody(metrics: metrics)
            }
        }
        .navigationTitle(model.l10n("receiveTitle", fallback: "Receive files"))
    }

    @ViewBuilder
    private func compactBody(metrics: IOSLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            switch model.phase {
            case .connecting(let code):
                connectingSection(code: code, metrics: metrics)
            case .incomingOffer(
                let files,
                let totalBytes,
                let formattedSize,
                let headline,
                let summaryLine,
                let moreNamesLine,
                let isText,
                let words,
                let names,
                let hasHiddenControls
            ):
                offerSection(
                    files: files,
                    totalBytes: totalBytes,
                    formattedSize: formattedSize,
                    headline: headline,
                    summaryLine: summaryLine,
                    moreNamesLine: moreNamesLine,
                    isText: isText,
                    words: words,
                    names: names,
                    hasHiddenControls: hasHiddenControls,
                    metrics: metrics
                )
            case .transferring(let isSending, let percent, let percentText, let summary, let words) where !isSending:
                receivingProgressSection(
                    percent: percent,
                    percentText: percentText,
                    summary: summary,
                    words: words,
                    metrics: metrics
                )
            case .finished(
                let message,
                let isText,
                let receivedText,
                let displayText,
                let textShortened,
                let textHadHiddenControls
            ):
                finishedSection(
                    message: message,
                    isText: isText,
                    receivedText: receivedText,
                    displayText: displayText,
                    textShortened: textShortened,
                    textHadHiddenControls: textHadHiddenControls,
                    metrics: metrics
                )
            case .failed(let headline, let cause, let detail):
                failedSection(headline: headline, cause: cause, detail: detail, metrics: metrics)
            default:
                codeInputSection(metrics: metrics)
            }
        }
    }

    @ViewBuilder
    private func receiveDetailPane(metrics: IOSLayoutMetrics) -> some View {
        switch model.phase {
        case .connecting(let code):
            connectingSection(code: code, metrics: metrics)
        case .incomingOffer(
            let files,
            let totalBytes,
            let formattedSize,
            let headline,
            let summaryLine,
            let moreNamesLine,
            let isText,
            let words,
            let names,
            let hasHiddenControls
        ):
            offerSection(
                files: files,
                totalBytes: totalBytes,
                formattedSize: formattedSize,
                headline: headline,
                summaryLine: summaryLine,
                moreNamesLine: moreNamesLine,
                isText: isText,
                words: words,
                names: names,
                hasHiddenControls: hasHiddenControls,
                metrics: metrics
            )
        case .transferring(let isSending, let percent, let percentText, let summary, let words) where !isSending:
            receivingProgressSection(
                percent: percent,
                percentText: percentText,
                summary: summary,
                words: words,
                metrics: metrics
            )
        case .finished(
            let message,
            let isText,
            let receivedText,
            let displayText,
            let textShortened,
            let textHadHiddenControls
        ):
            finishedSection(
                message: message,
                isText: isText,
                receivedText: receivedText,
                displayText: displayText,
                textShortened: textShortened,
                textHadHiddenControls: textHadHiddenControls,
                metrics: metrics
            )
        case .failed(let headline, let cause, let detail):
            failedSection(headline: headline, cause: cause, detail: detail, metrics: metrics)
        default:
            idleGuidanceCard
        }
    }

    private var idleGuidanceCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                KoseMarkView(state: .resting, size: 32)
                Text(model.l10n("homeReceiveTitle", fallback: "Receive"))
                    .font(.headline)
            }
            Text(
                model.l10n(
                    "sameNetworkNote",
                    fallback: "Works across the internet. When the devices cannot reach each other directly, the encrypted transfer goes through the relay, which cannot read it."
                )
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Text(
                model.l10n(
                    "settingsWordsEnglish",
                    fallback: "Codes and verification words are in English in every language, so two devices set to different languages show the same words."
                )
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func codeInputSection(metrics: IOSLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.l10n("receiveCodeHelp", fallback: "Ask the sender for their code."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField(
                model.l10n("receiveCodeHint", fallback: "7-harbor-rocket"),
                text: $model.receiveCodeInput
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit {
                model.connectToSender()
            }
            .font(.system(.body, design: .monospaced))
            .padding(12)
            .frame(minHeight: metrics.minTapHeight)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityLabel(model.l10n("receiveCodeLabel", fallback: "Code"))
            .accessibilityHint(
                model.l10n(
                    "receiveCodeInvalid",
                    fallback: "It starts with a number, then two or three words."
                )
            )

            AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                Button {
                    #if canImport(UIKit)
                    if let pasted = UIPasteboard.general.string {
                        model.receiveCodeInput = model.extractClipboardCode(pasted)
                    }
                    #endif
                } label: {
                    Label(
                        model.l10n("receivePaste", fallback: "Paste"),
                        systemImage: "doc.on.clipboard"
                    )
                    .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
                }
                .buttonStyle(.bordered)
                .totalDropPointerHover()

                Button {
                    copiedReceivedText = false
                    model.connectToSender()
                } label: {
                    Text(model.l10n("receiveConnect", fallback: "Connect"))
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canConnectReceive)
                .totalDropPointerHover()
            }
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func connectingSection(code: String, metrics: IOSLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                KoseMarkView(state: .active, size: 32)
                ProgressView(model.l10n("receiveConnecting", fallback: "Connecting securely…"))
            }
            LtrIsolatedText(code)
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .accessibilityLabel(IOSAppModel.spokenVoiceOverCode(code))
            Button(role: .destructive) {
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

    private func offerSection(
        files: Int,
        totalBytes: UInt64,
        formattedSize: String,
        headline: String,
        summaryLine: String,
        moreNamesLine: String?,
        isText: Bool,
        words: [String],
        names: [String],
        hasHiddenControls: Bool,
        metrics: IOSLayoutMetrics
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                KoseMarkView(state: .active, size: 32)
                Text(
                    headline.isEmpty
                        ? (isText
                            ? model.l10n("receiveOfferText", fallback: "Incoming text")
                            : model.l10n("receiveOffer", fallback: "Incoming files"))
                        : headline
                )
                .font(.title3.weight(.semibold))
            }

            let fallbackSize = formattedSize.isEmpty
                ? ByteCountFormatter.string(fromByteCount: Int64(clamping: totalBytes), countStyle: .file)
                : formattedSize
            Text(summaryLine.isEmpty ? (isText ? fallbackSize : "\(files) · \(fallbackSize)") : summaryLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if hasHiddenControls {
                Label(
                    model.l10n(
                        "receiveTextHidden",
                        fallback: "The text holds hidden characters, shown as U+…."
                    ),
                    systemImage: "exclamationmark.shield.fill"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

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

            ForEach(names.prefix(10), id: \.self) { name in
                Text("• \(IOSAppModel.isolateLTR(name))")
                    .font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let moreNamesLine, !moreNamesLine.isEmpty {
                Text(moreNamesLine)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            AdaptiveAccessibilityStack(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) {
                Button(role: .destructive) {
                    model.declineOffer()
                } label: {
                    Text(model.l10n("receiveDecline", fallback: "Decline"))
                        .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
                }
                .buttonStyle(.bordered)
                .totalDropPointerHover()

                Button {
                    model.acceptOffer()
                } label: {
                    Text(model.l10n("receiveAccept", fallback: "Accept"))
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
                }
                .buttonStyle(.borderedProminent)
                .totalDropPointerHover()
            }
        }
        .padding(18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func receivingProgressSection(
        percent: Int,
        percentText: String,
        summary: String,
        words: [String],
        metrics: IOSLayoutMetrics
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                KoseMarkView(state: .active, size: 32)
                Text("\(model.l10n("receiveReceiving", fallback: "Receiving")) · \(percentText)")
                    .font(.headline.monospacedDigit())
            }

            if !words.isEmpty {
                LtrIsolatedText(words.joined(separator: " · "))
                    .font(.subheadline.monospaced())
                    .accessibilityLabel(
                        "\(model.l10n("verificationTitle", fallback: "Verification words")): \(words.joined(separator: ", "))"
                    )
            }

            ProgressView(value: Double(percent), total: 100.0) {
                Text(model.l10n("receiveReceiving", fallback: "Receiving"))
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

    private func finishedSection(
        message: String,
        isText: Bool,
        receivedText: String?,
        displayText: String?,
        textShortened: Bool,
        textHadHiddenControls: Bool,
        metrics: IOSLayoutMetrics
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                KoseMarkView(state: .done, size: 36)
                Text(
                    isText
                        ? model.l10n("receiveTextDone", fallback: "Text received and verified")
                        : model.l10n("receiveDone", fallback: "Received and verified")
                )
                .font(.title3.weight(.semibold))
            }

            Text(message)
                .fixedSize(horizontal: false, vertical: true)

            if textHadHiddenControls {
                Label(
                    model.l10n(
                        "receiveTextHidden",
                        fallback: "The text holds hidden characters, shown as U+…. Copying gives the text exactly as it came."
                    ),
                    systemImage: "exclamationmark.shield.fill"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            if textShortened {
                Text(
                    model.l10n(
                        "receiveTextShortened",
                        fallback: "Only the beginning of the text is shown. Copy text copies all of it."
                    )
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let shown = displayText, !shown.isEmpty {
                Text(shown)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))

                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = receivedText ?? shown
                    #endif
                    copiedReceivedText = true
                } label: {
                    Label(
                        copiedReceivedText
                            ? model.l10n("textCopied", fallback: "Text copied")
                            : model.l10n("copyText", fallback: "Copy text"),
                        systemImage: copiedReceivedText ? "checkmark" : "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity, minHeight: metrics.minTapHeight)
                }
                .buttonStyle(.bordered)
                .totalDropPointerHover()
            }

            Button {
                copiedReceivedText = false
                model.receiveCodeInput = ""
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

    private func failedSection(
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
}

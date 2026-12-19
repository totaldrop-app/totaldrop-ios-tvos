// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Native Apple tvOS 10-foot Receive screen built on the SwiftUI Focus Engine (`@FocusState`)
/// and Siri Remote directional focus cards (`.buttonStyle(.card)`).
public struct TvReceiveView: View {
    @Bindable var model: TvAppModel
    @FocusState private var focusedSlot: TvFocusSlot?
    @State private var showFullText = false

    public init(model: TvAppModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 42) {
            VStack(spacing: 10) {
                Text("TotalDrop")
                    .font(.largeTitle.weight(.bold))
                Text("Receive end-to-end encrypted files on Apple TV")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            switch model.phase {
            case .connecting(let code):
                connectingFocusCard(code: code)
            case .offerReady(
                let files,
                let totalBytes,
                let formattedSize,
                let isText,
                let words,
                let names,
                let hasHiddenControls
            ):
                offerFocusGrid(
                    files: files,
                    totalBytes: totalBytes,
                    formattedSize: formattedSize,
                    isText: isText,
                    words: words,
                    names: names,
                    hasHiddenControls: hasHiddenControls
                )
            case .transferring(let percent, let summary, let words):
                progressFocusCard(percent: percent, summary: summary, words: words)
            case .completed(
                let summary,
                let receivedText,
                let fullReceivedText,
                let textShortened,
                let filesFailed,
                let placedFiles
            ):
                completedFocusCard(
                    summary: summary,
                    receivedText: receivedText,
                    fullReceivedText: fullReceivedText,
                    textShortened: textShortened,
                    filesFailed: filesFailed,
                    placedFiles: placedFiles
                )
            case .failed(let headline, let detail):
                failedFocusCard(headline: headline, detail: detail)
            default:
                entryFocusCard
            }
        }
        .padding(60)
        .onExitCommand {
            showFullText = false
            if model.phase != .idle {
                model.cancelOrReset()
            }
        }
    }

    private var entryFocusCard: some View {
        VStack(spacing: 32) {
            TextField("Enter sender code (e.g. 7-harbor-rocket)", text: $model.codeInput)
                .font(.system(.title2, design: .monospaced))
                .frame(maxWidth: 860)
                .focused($focusedSlot, equals: .codeBanner)
                .onSubmit {
                    model.connectWithCode()
                }

            HStack(spacing: 36) {
                Button {
                    model.connectWithCode()
                } label: {
                    Label("Connect", systemImage: "lock.shield.fill")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, 36)
                        .padding(.vertical, 18)
                }
                .buttonStyle(.card)
                .focused($focusedSlot, equals: .primaryAction)
                .disabled(model.codeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button {
                    model.codeInput = ""
                } label: {
                    Label("Clear", systemImage: "xmark.circle")
                        .font(.title3)
                        .padding(.horizontal, 32)
                        .padding(.vertical, 18)
                }
                .buttonStyle(.card)
                .focused($focusedSlot, equals: .cancelAction)
            }
        }
        .defaultFocus($focusedSlot, .codeBanner)
    }

    private func connectingFocusCard(code: String) -> some View {
        VStack(spacing: 28) {
            ProgressView()
            Text("Connecting securely with \(code)…")
                .font(.title3.monospaced())
            Button(role: .destructive) {
                model.cancelOrReset()
            } label: {
                Text("Cancel")
                    .padding(.horizontal, 36)
                    .padding(.vertical, 16)
            }
            .buttonStyle(.card)
            .focused($focusedSlot, equals: .cancelAction)
        }
        .defaultFocus($focusedSlot, .cancelAction)
    }

    private func offerFocusGrid(
        files: Int,
        totalBytes: UInt64,
        formattedSize: String,
        isText: Bool,
        words: [String],
        names: [String],
        hasHiddenControls: Bool
    ) -> some View {
        VStack(spacing: 32) {
            Button {} label: {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Verification words")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(words.joined(separator: "   ·   "))
                        .font(.system(.title2, design: .monospaced).weight(.bold))
                    Text("Match these four words with the sender before accepting.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(28)
                .frame(maxWidth: 960, alignment: .leading)
            }
            .buttonStyle(.card)
            .focused($focusedSlot, equals: .verificationCard)

            VStack(spacing: 8) {
                let sizeLabel = formattedSize.isEmpty
                    ? ByteCountFormatter.string(fromByteCount: Int64(clamping: totalBytes), countStyle: .file)
                    : formattedSize
                Text(isText ? "Incoming text · \(sizeLabel)" : "\(files) file(s) · \(sizeLabel)")
                    .font(.headline)
                if hasHiddenControls {
                    Text("Hidden formatting characters were revealed in filenames.")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                ForEach(Array(names.prefix(5).enumerated()), id: \.offset) { _, item in
                    Text(item)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 40) {
                Button {
                    model.acceptOffer()
                } label: {
                    Label("Accept", systemImage: "checkmark.circle.fill")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, 42)
                        .padding(.vertical, 18)
                }
                .buttonStyle(.card)
                .focused($focusedSlot, equals: .primaryAction)

                Button(role: .destructive) {
                    model.declineOffer()
                } label: {
                    Label("Decline", systemImage: "xmark.circle.fill")
                        .font(.title3)
                        .padding(.horizontal, 42)
                        .padding(.vertical, 18)
                }
                .buttonStyle(.card)
                .focused($focusedSlot, equals: .cancelAction)
            }
        }
        .defaultFocus($focusedSlot, .verificationCard)
    }

    private func progressFocusCard(percent: Int, summary: String, words: [String]) -> some View {
        VStack(spacing: 26) {
            if !words.isEmpty {
                Text(words.joined(separator: " · "))
                    .font(.title3.monospaced())
            }
            ProgressView(value: Double(percent), total: 100.0) {
                Text("Receiving (\(percent)%) — \(summary)")
                    .font(.headline.monospacedDigit())
            }
            .frame(maxWidth: 820)

            Button(role: .destructive) {
                model.cancelOrReset()
            } label: {
                Text("Stop")
                    .padding(.horizontal, 36)
                    .padding(.vertical, 16)
            }
            .buttonStyle(.card)
            .focused($focusedSlot, equals: .cancelAction)
        }
    }

    private func completedFocusCard(
        summary: String,
        receivedText: String?,
        fullReceivedText: String?,
        textShortened: Bool,
        filesFailed: Int,
        placedFiles: [String]
    ) -> some View {
        VStack(spacing: 24) {
            if filesFailed == 0 {
                Label("Received and verified", systemImage: "checkmark.seal.fill")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.green)
            } else {
                Label("Completed with verification warnings", systemImage: "exclamationmark.triangle.fill")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.orange)
            }
            Text(summary)
                .font(.callout)
                .foregroundStyle(.secondary)
            if !placedFiles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(placedFiles.prefix(5).enumerated()), id: \.offset) { _, file in
                        Text("• \(file)")
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 860, alignment: .leading)
                    }
                }
                .frame(maxWidth: 860, alignment: .leading)
            }
            let expanded = showFullText && fullReceivedText != nil
            if textShortened && !expanded {
                Text("Preview shortened to 16,384 characters.")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if expanded, let fullReceivedText {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(Self.displayChunks(of: fullReceivedText).enumerated()), id: \.offset) { _, chunk in
                            Text(chunk)
                                .font(.body.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 860, alignment: .leading)
                }
                .frame(maxWidth: 860, maxHeight: 360)
                .focusable()
            } else if let receivedText, !receivedText.isEmpty {
                ScrollView {
                    Text(receivedText)
                        .font(.body.monospaced())
                        .padding(20)
                        .frame(maxWidth: 860, alignment: .leading)
                }
                .frame(maxWidth: 860, maxHeight: 360)
                .focusable()
            }
            if textShortened, fullReceivedText != nil {
                Button {
                    showFullText.toggle()
                } label: {
                    Text(expanded ? "Show preview" : "Show full text")
                        .padding(.horizontal, 36)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.card)
                .focused($focusedSlot, equals: .verificationCard)
            }
            Button {
                showFullText = false
                model.codeInput = ""
                model.cancelOrReset()
            } label: {
                Text("Done")
                    .padding(.horizontal, 42)
                    .padding(.vertical, 16)
            }
            .buttonStyle(.card)
            .focused($focusedSlot, equals: .primaryAction)
        }
        .defaultFocus($focusedSlot, .primaryAction)
    }

    /// Splits long text into line-aligned chunks so a `LazyVStack` renders only the
    /// visible part of a large note instead of laying out one huge `Text`.
    static func displayChunks(of text: String, targetLength: Int = 4_096) -> [String] {
        var chunks: [String] = []
        var current = ""
        var currentLength = 0
        var currentHasContent = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            // Cut over-long lines with bounded index walks so the work stays linear.
            var pieces: [Substring] = []
            var start = line.startIndex
            while let cut = line.index(start, offsetBy: targetLength, limitedBy: line.endIndex),
                  cut < line.endIndex
            {
                pieces.append(line[start..<cut])
                start = cut
            }
            pieces.append(line[start...])
            for (pieceIndex, piece) in pieces.enumerated() {
                let pieceLength = piece.count
                let separatorLength = (currentHasContent && pieceIndex == 0) ? 1 : 0
                if currentHasContent && currentLength + separatorLength + pieceLength > targetLength {
                    chunks.append(current)
                    current = ""
                    currentLength = 0
                    currentHasContent = false
                } else if separatorLength == 1 {
                    current.append("\n")
                    currentLength += 1
                }
                current.append(contentsOf: piece)
                currentLength += pieceLength
                currentHasContent = true
            }
        }
        if currentHasContent || chunks.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private func failedFocusCard(headline: String, detail: String) -> some View {
        VStack(spacing: 20) {
            Label(headline, systemImage: "exclamationmark.triangle.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.red)
            Text(detail)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Button {
                model.cancelOrReset()
            } label: {
                Text("Try again")
                    .padding(.horizontal, 42)
                    .padding(.vertical, 16)
            }
            .buttonStyle(.card)
            .focused($focusedSlot, equals: .primaryAction)
        }
        .defaultFocus($focusedSlot, .primaryAction)
    }
}

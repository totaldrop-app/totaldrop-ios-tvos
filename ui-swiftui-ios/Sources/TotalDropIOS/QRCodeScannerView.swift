// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreImage
import SwiftUI
#if canImport(AVFoundation) && canImport(UIKit)
import AVFoundation
import UIKit
#endif

/// Pure CoreImage QR decoder for images chosen from the iOS Photos library
/// (`receiveFromImage`). The decoded string is still validated strictly by Rust.
public enum QRImageDecoder {
    public static func decodeQRCode(from imageData: Data) -> String? {
        guard let ciImage = CIImage(data: imageData) else {
            return nil
        }
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        let features = detector?.features(in: ciImage) ?? []
        for feature in features {
            if let qr = feature as? CIQRCodeFeature,
               let payload = qr.messageString,
               !payload.isEmpty
            {
                return payload
            }
        }
        return nil
    }
}

/// Native iOS camera QR code scanner sheet. On devices without a physical camera
/// (such as iOS Simulator), presents a clean localized fallback without crashing.
public struct QRCodeScannerSheet: View {
    public let title: String
    public let cancelTitle: String
    public let hintText: String
    public let unavailableText: String
    public let onScanned: @MainActor (String) -> Void
    public let onDismiss: @MainActor () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if canImport(AVFoundation) && canImport(UIKit) && !targetEnvironment(simulator)
    @State private var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var configurationFailed = false
    #endif

    public init(
        title: String,
        cancelTitle: String,
        hintText: String,
        unavailableText: String,
        onScanned: @escaping @MainActor (String) -> Void,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        self.title = title
        self.cancelTitle = cancelTitle
        self.hintText = hintText
        self.unavailableText = unavailableText
        self.onScanned = onScanned
        self.onDismiss = onDismiss
    }

    private var minTapHeight: CGFloat {
        dynamicTypeSize >= .accessibility3 ? 68 : (dynamicTypeSize.isAccessibilitySize ? 56 : 44)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                #if canImport(AVFoundation) && canImport(UIKit) && !targetEnvironment(simulator)
                if AVCaptureDevice.default(for: .video) != nil && !configurationFailed {
                    switch authorizationStatus {
                    case .authorized:
                        CameraQRScannerRepresentable(
                            onCodeDetected: onScanned,
                            onConfigurationFailed: {
                                configurationFailed = true
                            }
                        )
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .accessibilityLabel(title)
                        Text(hintText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    case .notDetermined:
                        ProgressView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    default:
                        cameraUnavailableView
                    }
                } else {
                    cameraUnavailableView
                }
                #else
                cameraUnavailableView
                #endif
            }
            .padding()
            .navigationTitle(title)
            #if canImport(AVFoundation) && canImport(UIKit) && !targetEnvironment(simulator)
            .task {
                if authorizationStatus == .notDetermined {
                    let granted = await AVCaptureDevice.requestAccess(for: .video)
                    authorizationStatus = granted ? .authorized : .denied
                }
            }
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(cancelTitle, action: onDismiss)
                        .frame(minHeight: minTapHeight)
                }
            }
        }
    }

    private var cameraUnavailableView: some View {
        VStack(spacing: 14) {
            Image(systemName: "qrcode.viewfinder")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(unavailableText)
                .font(.body)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

#if canImport(AVFoundation) && canImport(UIKit) && !targetEnvironment(simulator)
private final class CaptureSessionBox: @unchecked Sendable {
    let session = AVCaptureSession()
}

private struct CameraQRScannerRepresentable: UIViewControllerRepresentable {
    let onCodeDetected: @MainActor (String) -> Void
    let onConfigurationFailed: @MainActor () -> Void

    func makeUIViewController(context: Context) -> CameraQRScannerViewController {
        let controller = CameraQRScannerViewController()
        controller.onCodeDetected = onCodeDetected
        controller.onConfigurationFailed = onConfigurationFailed
        return controller
    }

    func updateUIViewController(_ uiViewController: CameraQRScannerViewController, context: Context) {
        uiViewController.onCodeDetected = onCodeDetected
        uiViewController.onConfigurationFailed = onConfigurationFailed
    }
}

@MainActor
private final class CameraQRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeDetected: (@MainActor (String) -> Void)?
    var onConfigurationFailed: (@MainActor () -> Void)?

    private let sessionBox = CaptureSessionBox()
    private let sessionQueue = DispatchQueue(label: "app.totaldrop.ios.qr-scanner")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didDeliverCode = false
    private var isConfigured = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        configureSession()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard isConfigured else { return }
        didDeliverCode = false
        let box = sessionBox
        sessionQueue.async {
            if !box.session.isRunning {
                box.session.startRunning()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let box = sessionBox
        sessionQueue.async {
            if box.session.isRunning {
                box.session.stopRunning()
            }
        }
    }

    private func configureSession() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              sessionBox.session.canAddInput(input)
        else {
            onConfigurationFailed?()
            return
        }
        sessionBox.session.addInput(input)

        let metadataOutput = AVCaptureMetadataOutput()
        guard sessionBox.session.canAddOutput(metadataOutput) else {
            onConfigurationFailed?()
            return
        }
        sessionBox.session.addOutput(metadataOutput)
        metadataOutput.setMetadataObjectsDelegate(self, queue: sessionQueue)
        metadataOutput.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: sessionBox.session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer
        isConfigured = true
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let payload = readable.stringValue,
              !payload.isEmpty
        else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self, !self.didDeliverCode else { return }
            self.didDeliverCode = true
            let box = self.sessionBox
            self.sessionQueue.async {
                if box.session.isRunning {
                    box.session.stopRunning()
                }
            }
            self.onCodeDetected?(payload)
        }
    }
}
#endif

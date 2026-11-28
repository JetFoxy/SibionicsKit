import AVFoundation
import SwiftUI

/// Live camera view for the sensor's GS1 data-matrix label.
///
/// `onScan` returns whether the payload was accepted. A rejected payload keeps
/// the session running so a stray code in frame cannot end onboarding; the same
/// value is not offered again for a few seconds (R62). Only AVFoundation is
/// used: there is no third-party scanner dependency.
struct SibionicsQRScannerView: UIViewControllerRepresentable {
    let onScan: (String) -> Bool
    var onFailure: ((String) -> Void)?

    func makeUIViewController(context _: Context) -> SibionicsQRScannerViewController {
        let controller = SibionicsQRScannerViewController()
        controller.onScan = onScan
        controller.onFailure = onFailure
        return controller
    }

    func updateUIViewController(_ controller: SibionicsQRScannerViewController, context _: Context) {
        controller.onScan = onScan
        controller.onFailure = onFailure
    }
}

final class SibionicsQRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScan: ((String) -> Bool)?
    var onFailure: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var rejectedValue: String?
    private var rejectedAt: Date = .distantPast
    private let rejectedCooldown: TimeInterval = 4

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureSession()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Starting in `didAppear`, not `willAppear`: the view is only in a
        // window here, and starting earlier left the sheet black.
        startIfPossible()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard session.isRunning else { return }
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
    }

    private func fail(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onFailure?(message)
        }
    }

    private func configureSession() {
        // A host without the key is killed by iOS the moment the camera is
        // requested; fail with a message instead of crashing.
        guard Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil else {
            fail(String(
                localized: "This app is missing the camera permission description it needs to scan. Add NSCameraUsageDescription to the app's Info.plist.",
                comment: "Onboarding error: the host app has no camera usage description"
            ))
            return
        }

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setUpSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard granted else {
                        self?.fail(String(
                            localized: "Camera access was declined. Grant it in Settings to scan the sensor label.",
                            comment: "Onboarding error: the user declined camera access just now"
                        ))
                        return
                    }
                    self?.setUpSession()
                    self?.startIfPossible()
                }
            }
        case .denied:
            fail(String(
                localized: "Camera access is off for this app. Turn it on in Settings › Privacy › Camera to scan the sensor label.",
                comment: "Onboarding error: camera access was denied earlier"
            ))
        case .restricted:
            fail(String(
                localized: "This device does not allow camera access.",
                comment: "Onboarding error: camera access is restricted by policy"
            ))
        @unknown default:
            fail(String(
                localized: "The camera is unavailable.",
                comment: "Onboarding error: unknown camera authorization state"
            ))
        }
    }

    private func startIfPossible() {
        guard !session.isRunning, !session.inputs.isEmpty else { return }
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
    }

    private func setUpSession() {
        guard let device = AVCaptureDevice.default(for: .video) else {
            fail(String(
                localized: "No camera is available on this device.",
                comment: "Onboarding error: the device has no camera"
            ))
            return
        }
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            fail(String(
                localized: "The camera could not be started.",
                comment: "Onboarding error: camera input could not be created"
            ))
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            fail(String(
                localized: "The camera could not be started.",
                comment: "Onboarding error: camera metadata output could not be created"
            ))
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer
    }

    func metadataOutput(
        _: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from _: AVCaptureConnection
    ) {
        guard let code = metadataObjects
            .compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
            .first(where: { $0.type == .qr })?.stringValue
        else { return }

        if code == rejectedValue, Date().timeIntervalSince(rejectedAt) < rejectedCooldown {
            return
        }

        if onScan?(code) == true {
            let session = self.session
            DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
        } else {
            rejectedValue = code
            rejectedAt = Date()
        }
    }
}

import SwiftUI
import AVFoundation
import UIKit

final class PhotoCaptureController: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var capturedImages: [UIImage] = []
    @Published var isTorchOn = false
    @Published var autoCaptureEnabled = false
    @Published var focusModeText = "AUTO"
    @Published var exposureModeText = "AUTO"
    @Published var cameraLensText = "DUAL WIDE"

    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private var autoTimer: Timer?
    private var currentDevice: AVCaptureDevice?

    override init() {
        super.init()
        configureSession()
    }

    deinit {
        stop()
    }

    private func configureSession() {
        session.beginConfiguration()
        session.sessionPreset = .photo

        let device = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        currentDevice = device

        if let dev = device {
            try? dev.lockForConfiguration()
            dev.videoZoomFactor = dev.minAvailableVideoZoomFactor
            dev.unlockForConfiguration()
        }

        if let dev = device, let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) {
            session.addInput(input)
        }
        if session.canAddOutput(output) {
            session.addOutput(output)
        }
        session.commitConfiguration()
    }

    func start() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stop() {
        autoTimer?.invalidate()
        autoTimer = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func takePhoto() {
        let settings = AVCapturePhotoSettings()
        output.capturePhoto(with: settings, delegate: self)
    }

    func toggleAutoCapture(_ enabled: Bool) {
        autoCaptureEnabled = enabled
        autoTimer?.invalidate()
        autoTimer = nil
        if enabled {
            autoTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
                self?.takePhoto()
            }
        }
    }

    func toggleTorch() {
        guard let dev = currentDevice, dev.hasTorch else { return }
        do {
            try dev.lockForConfiguration()
            if isTorchOn {
                dev.torchMode = .off
                isTorchOn = false
            } else {
                try? dev.setTorchModeOn(level: 1.0)
                dev.torchMode = .on
                isTorchOn = true
            }
            dev.unlockForConfiguration()
        } catch {}
    }

    func toggleFocusLock() {
        guard let dev = currentDevice else { return }
        do {
            try dev.lockForConfiguration()
            if dev.focusMode == .continuousAutoFocus {
                if dev.isFocusModeSupported(.locked) {
                    dev.focusMode = .locked
                    focusModeText = "LOCKED"
                }
            } else if dev.isFocusModeSupported(.continuousAutoFocus) {
                dev.focusMode = .continuousAutoFocus
                focusModeText = "AUTO"
            }
            dev.unlockForConfiguration()
        } catch {}
    }

    func toggleExposureLock() {
        guard let dev = currentDevice else { return }
        do {
            try dev.lockForConfiguration()
            if dev.exposureMode == .continuousAutoExposure {
                if dev.isExposureModeSupported(.locked) {
                    dev.exposureMode = .locked
                    exposureModeText = "LOCKED"
                }
            } else if dev.isExposureModeSupported(.continuousAutoExposure) {
                dev.exposureMode = .continuousAutoExposure
                exposureModeText = "AUTO"
            }
            dev.unlockForConfiguration()
        } catch {}
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation(), let img = UIImage(data: data) else { return }
        DispatchQueue.main.async {
            self.capturedImages.append(img)
        }
    }
}

struct CameraPreviewLayerView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = UIScreen.main.bounds
        view.layer.addSublayer(preview)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if let layer = uiView.layer.sublayers?.first as? AVCaptureVideoPreviewLayer {
            layer.frame = uiView.bounds
        }
    }
}

struct PhotoCaptureView: View {
    @StateObject private var controller = PhotoCaptureController()
    @ObservedObject var storage: ScanStorageManager
    var onCancel: () -> Void
    var onSaved: (ScanRecord) -> Void

    @State private var isSaving = false

    var body: some View {
        ZStack {
            Color.black.edgesIgnoringSafeArea(.all)

            VStack(spacing: 12) {
                HStack {
                    Spacer()
                    Text(controller.capturedImages.isEmpty
                         ? "Tap to take a Photo"
                         : "\(controller.capturedImages.count) Photos Captured")
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(.top, 54)

                ZStack(alignment: .leading) {
                    CameraPreviewLayerView(session: controller.session)
                        .cornerRadius(8)
                        .clipped()

                    // Floating camera control panel matching screenshot 5
                    VStack(spacing: 16) {
                        Button(action: { controller.toggleFocusLock() }) {
                            VStack(spacing: 2) {
                                Text("FOCUS").font(.system(size: 10, weight: .semibold)).foregroundColor(.white)
                                Text(controller.focusModeText).font(.system(size: 12, weight: .bold)).foregroundColor(.yellow)
                            }
                        }
                        Button(action: { controller.toggleExposureLock() }) {
                            VStack(spacing: 2) {
                                Text("EXPOSURE").font(.system(size: 10, weight: .semibold)).foregroundColor(.white)
                                Text(controller.exposureModeText).font(.system(size: 12, weight: .bold)).foregroundColor(.yellow)
                            }
                        }
                        VStack(spacing: 2) {
                            Text("CAMERA").font(.system(size: 10, weight: .semibold)).foregroundColor(.white)
                            Text("DUAL\nWIDE").font(.system(size: 12, weight: .bold)).foregroundColor(.yellow).multilineTextAlignment(.center)
                        }
                        Button(action: { controller.toggleTorch() }) {
                            Image(systemName: controller.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.system(size: 20))
                                .foregroundColor(controller.isTorchOn ? .yellow : .white)
                        }
                    }
                    .padding(.vertical, 16)
                    .padding(.horizontal, 10)
                    .background(Color.black.opacity(0.45))
                    .cornerRadius(12)
                    .padding(.leading, 8)
                }

                // Auto Capture toggle
                HStack(spacing: 16) {
                    Text("Auto\nCapture")
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                    Toggle("", isOn: Binding(
                        get: { controller.autoCaptureEnabled },
                        set: { controller.toggleAutoCapture($0) }
                    ))
                    .labelsHidden()
                    .tint(.green)
                }
                .padding(.top, 4)

                // Bottom bar: CANCEL | Shutter | DONE
                HStack {
                    Button(action: {
                        controller.stop()
                        onCancel()
                    }) {
                        Text("CANCEL")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 11)
                            .background(Color(red: 1.0, green: 0.25, blue: 0.28))
                            .cornerRadius(22)
                    }

                    Spacer()

                    Button(action: { controller.takePhoto() }) {
                        ZStack {
                            Circle()
                                .stroke(Color.white, lineWidth: 3.5)
                                .frame(width: 68, height: 68)
                            Circle()
                                .fill(Color.white)
                                .frame(width: 56, height: 56)
                        }
                    }

                    Spacer()

                    Button(action: finishPhotos) {
                        Text("DONE")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 11)
                            .background(controller.capturedImages.isEmpty
                                        ? Color.gray.opacity(0.6)
                                        : Color(red: 0.0, green: 0.48, blue: 1.0))
                            .cornerRadius(22)
                    }
                    .disabled(controller.capturedImages.isEmpty)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 30)
            }

            if isSaving {
                Color.black.opacity(0.55).edgesIgnoringSafeArea(.all)
                ProgressView("Đang lưu bộ ảnh...")
                    .padding(20)
                    .background(Color(UIColor.secondarySystemBackground))
                    .cornerRadius(14)
            }
        }
        .onAppear { controller.start() }
        .onDisappear { controller.stop() }
    }

    private func finishPhotos() {
        guard !controller.capturedImages.isEmpty else { return }
        isSaving = true
        controller.stop()
        storage.savePhotoScan(title: "Untitled Scan", photoImages: controller.capturedImages) { record in
            isSaving = false
            if let rec = record {
                onSaved(rec)
            }
        }
    }
}

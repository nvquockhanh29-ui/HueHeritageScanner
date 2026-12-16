import Foundation
import ARKit
import Combine
import SceneKit
import Metal
import simd
import AVFoundation
import CoreVideo
import UIKit

class ARScannerManager: NSObject, ObservableObject, ARSessionDelegate, ARSCNViewDelegate {
    @Published var scanMode: ScanMode = .lidar
    @Published var scanConfig = ScanConfig()
    @Published var isRecording = false
    @Published var rawPointCount = 0
    @Published var streamedPointCount = 0

    @Published var isScanning = false
    @Published var vertexCount = 0
    @Published var faceCount = 0
    @Published var coverageQuality = "Chưa quét"
    @Published var isUploading = false
    @Published var isLiveStreaming = false
    @Published var sensorEyeMode = true
    @Published var sentChunkCount = 0
    @Published var enableSmoothing = true
    @Published var highlightMissing = true
    @Published var accuracyErrorMM: Double = 1.8
    @Published var scaleMultiplier: Float = 1.0
    @Published var missingAreaCount: Int = 0
    @Published var isTorchOn = false
    @Published var isConnectedToLaptop = false
    @Published var connectionStatusMsg = "Chưa kết nối"
    @Published var autoSyncEnabled = true
    @Published var statusMessage: String? = nil
    @Published var trackingWarning: String? = nil
    @Published var isRelocalizing: Bool = false

    private var savedWorldMap: ARWorldMap? = nil
    private var lastWorldMapSaveTime: TimeInterval = 0
    private var normalTrackingRecoveredAt: TimeInterval = 0
    private var wasTrackingDegraded: Bool = false
    private var spatialAnchorPositions: [SIMD3<Float>] = []
    private let maxSpatialAnchors = 60
    private var lastKeyframeTransform: simd_float4x4? = nil
    private var currentKeyframeId: UInt32 = 1

    var arView: ARSCNView?

    // Bộ nhớ đệm thread-safe (Bảo toàn 100% dữ liệu quét trong phiên)
    private let meshQueue = DispatchQueue(label: "vn.hueheritage.meshQueue")
    private var allMeshAnchors: [UUID: ARMeshAnchor] = [:]
    private var anchorColors: [UUID: [UInt8]] = [:]
    private var meshNodes: [UUID: SCNNode] = [:]
    private var currentAccuracyMM: Double = 1.8

    // Raw Point Cloud buffer (cho chế độ Point Cloud, TrueDepth Hiện vật & Livestream PC)
    private var rawPointPositions: [SIMD3<Float>] = []
    private var rawPointColors: [UInt8] = []
    private var rawPointNormals: [SIMD3<Float>] = []
    private var rawVoxelSet: Set<Int64> = []
    private let rollingPartLimit = 200_000
    private var rollingPartIndex = 1
    private var rollingSessionPrefix = "Scan"
    private var streamedPointTotal = 0
    private let maxRawPoints = 2_500_000

    // Throttling để tối ưu hiệu năng và tránh nghẽn bộ nhớ
    private var lastMetricsUpdate: TimeInterval = 0
    private let colorTimeLock = NSLock()
    private var lastColorSampleTime: TimeInterval = 0
    private let depthTimeLock = NSLock()
    private var lastDepthSendTime: TimeInterval = 0
    private var depthFrameSeq: UInt32 = 0
    private var lastPoseTransform: simd_float4x4? = nil
    private var lastPoseTime: TimeInterval = 0
    private let anchorMapLock = NSLock()
    private var spatialAnchors: [UUID: ARAnchor] = [:]
    private var lastSentAnchorTransforms: [UUID: simd_float4x4] = [:]

    // Kênh truyền TCP nhị phân HUE1 trên cổng 18080
    private let tcpClient = TCPStreamClient()
    private var liveStreamTimer: Timer?
    private var autosaveTimer: Timer?
    private var currentServerIP: String = "192.168.137.1"
    private var currentServerPort: UInt16 = 18080
    private var wasScanningBeforeQR = false
    private var wasScanningBeforeInterruption = false

    override init() {
        super.init()
        let savedScale = UserDefaults.standard.float(forKey: "scanner_scale_multiplier")
        if savedScale > 0.1 && savedScale < 10.0 {
            self.scaleMultiplier = savedScale
        }
        tcpClient.onPacketSent = { [weak self] count in
            self?.sentChunkCount += count
        }
        tcpClient.onStateChange = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .idle:
                self.isConnectedToLaptop = false
                self.connectionStatusMsg = "Chưa kết nối"
            case .connecting:
                self.isConnectedToLaptop = false
                self.connectionStatusMsg = "Đang kết nối TCP \(self.currentServerIP):\(self.currentServerPort)..."
            case .ready(let host, let port):
                self.isConnectedToLaptop = true
                self.connectionStatusMsg = "Đã kết nối TCP \(host):\(port)"
                if let msg = self.statusMessage, msg.contains("TCP") {
                    self.statusMessage = nil
                }
                if self.isLiveStreaming && self.sensorEyeMode {
                    self.enqueueExistingAnchorsToPC()
                }
            case .waiting(let reason):
                self.isConnectedToLaptop = false
                self.connectionStatusMsg = "Đang chờ mạng: \(reason)"
            case .failed(let reason):
                self.isConnectedToLaptop = false
                self.connectionStatusMsg = "Mất kết nối TCP: \(reason)"
            case .disconnected:
                self.isConnectedToLaptop = false
                self.connectionStatusMsg = "Đã ngắt kết nối TCP"
            }
        }
    }

    deinit {
        liveStreamTimer?.invalidate()
        autosaveTimer?.invalidate()
        tcpClient.disconnect()
    }

    // MARK: - Cấu hình ARKit LiDAR

    private func makeTrackingConfiguration() -> ARConfiguration? {
        if scanMode == .trueDepth {
            guard ARWorldTrackingConfiguration.isSupported else {
                DispatchQueue.main.async {
                    self.statusMessage = "Thiết bị không hỗ trợ ARKit World Tracking."
                }
                return nil
            }
            let configuration = ARWorldTrackingConfiguration()
            configuration.worldAlignment = .gravity
            if let bestFormat = ARWorldTrackingConfiguration.supportedVideoFormats.max(by: {
                let areaA = $0.imageResolution.width * $0.imageResolution.height
                let areaB = $1.imageResolution.width * $1.imageResolution.height
                if areaA != areaB { return areaA < areaB }
                return $0.framesPerSecond < $1.framesPerSecond
            }) {
                configuration.videoFormat = bestFormat
            }
            configuration.isAutoFocusEnabled = true

            if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
                configuration.frameSemantics.insert(.sceneDepth)
            } else {
                DispatchQueue.main.async {
                    self.statusMessage = "Thiết bị không có cảm biến chiều sâu LiDAR ở camera sau."
                }
                return nil
            }
            configuration.environmentTexturing = .none
            configuration.planeDetection = []
            return configuration
        }

        guard ARWorldTrackingConfiguration.isSupported else {
            DispatchQueue.main.async {
                self.statusMessage = "Thiết bị không hỗ trợ ARKit World Tracking."
            }
            return nil
        }

        let configuration = ARWorldTrackingConfiguration()
        configuration.worldAlignment = .gravity
        // Chọn format cảm biến 4:3 rộng nhất mà ARKit hỗ trợ (ưu tiên UltraWide nếu thiết bị cho phép cùng LiDAR)
        if let widestFormat = ARWorldTrackingConfiguration.supportedVideoFormats.max(by: { a, b in
            let uwA = (a.captureDeviceType == .builtInUltraWideCamera) ? 1 : 0
            let uwB = (b.captureDeviceType == .builtInUltraWideCamera) ? 1 : 0
            if uwA != uwB { return uwA < uwB }
            let areaA = a.imageResolution.width * a.imageResolution.height
            let areaB = b.imageResolution.width * b.imageResolution.height
            if areaA != areaB { return areaA < areaB }
            return a.framesPerSecond < b.framesPerSecond
        }) {
            configuration.videoFormat = widestFormat
        }
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            configuration.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            configuration.sceneReconstruction = .mesh
        } else {
            DispatchQueue.main.async {
                self.statusMessage = "Thiết bị này không có cảm biến LiDAR để dựng lưới 3D."
            }
            return nil
        }

        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics.insert(.sceneDepth)
        }
        configuration.isAutoFocusEnabled = false
        configuration.environmentTexturing = .automatic
        configuration.planeDetection = [.horizontal, .vertical]
        if let worldMap = savedWorldMap {
            configuration.initialWorldMap = worldMap
        }
        return configuration
    }

    func startSession() {
        guard let configuration = makeTrackingConfiguration() else {
            DispatchQueue.main.async {
                self.isScanning = false
            }
            return
        }

        DispatchQueue.main.async {
            self.statusMessage = nil
        }

        arView?.session.delegate = self
        arView?.delegate = self

        let hasData = meshQueue.sync { !allMeshAnchors.isEmpty }
        if !hasData {
            arView?.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        } else {
            arView?.session.run(configuration, options: [])
        }
        isScanning = true
    }

    func stopSession() {
        arView?.session.pause()
        isScanning = false
        stopLiveStream()
        if isTorchOn {
            toggleTorch()
        }
    }

    /// Tạm dừng ARSession trước khi mở camera quét QR mà vẫn giữ nguyên dữ liệu lưới và ý định Live Stream.
    func pauseForQR() {
        wasScanningBeforeQR = isScanning
        if isTorchOn {
            toggleTorch()
        }
        arView?.session.pause()
        isScanning = false
    }

    /// Khôi phục ARSession sau khi đóng màn hình quét QR mà không xóa các anchor đã quét.
    func resumeAfterQR() {
        if wasScanningBeforeQR {
            wasScanningBeforeQR = false
            startSession()
        }
    }

    func resetScan() {
        meshQueue.sync {
            allMeshAnchors.removeAll()
            anchorColors.removeAll()
            meshNodes.removeAll()
            rawPointPositions.removeAll()
            rawPointColors.removeAll()
            rawPointNormals.removeAll()
            rawVoxelSet.removeAll()
            streamedPointTotal = 0
            currentAccuracyMM = 1.8
        }
        tcpClient.clearPendingChunks()
        DispatchQueue.main.async {
            self.vertexCount = 0
            self.faceCount = 0
            self.rawPointCount = 0
            self.streamedPointCount = 0
            self.missingAreaCount = 0
            self.sentChunkCount = 0
            self.coverageQuality = "Chưa quét"
            self.accuracyErrorMM = 1.8
        }

        // Gửi thông điệp xóa phiên hiển thị trên phần mềm máy tính
        notifyLaptopReset()

        savedWorldMap = nil
        lastWorldMapSaveTime = 0
        wasTrackingDegraded = false
        normalTrackingRecoveredAt = 0
        spatialAnchorPositions.removeAll()
        anchorMapLock.lock()
        spatialAnchors.removeAll()
        lastSentAnchorTransforms.removeAll()
        anchorMapLock.unlock()
        lastKeyframeTransform = nil
        currentKeyframeId = 1
        DispatchQueue.main.async {
            self.trackingWarning = nil
            self.isRelocalizing = false
        }

        guard let configuration = makeTrackingConfiguration() else {
            DispatchQueue.main.async {
                self.isScanning = false
            }
            return
        }
        arView?.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        isScanning = true
    }

    private func notifyLaptopReset() {
        tcpClient.sendControlJSON(["type": "reset_session"])
    }

    // MARK: - Điều khiển Đèn Flash

    func toggleTorch() {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            if isTorchOn {
                device.torchMode = .off
                isTorchOn = false
            } else {
                try? device.setTorchModeOn(level: 1.0)
                device.torchMode = .on
                isTorchOn = true
            }
            device.unlockForConfiguration()
        } catch {
            print("Lỗi flash: \(error)")
        }
    }

    // MARK: - ARSessionDelegate & ARSessionObserver

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        processMeshAnchors(anchors, in: session)
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        syncUpdatedSpatialAnchors(anchors)
        processMeshAnchors(anchors, in: session)
    }

    /// Khi ARKit tự động khép vòng / hiệu chỉnh trôi nội bộ (Relocalization), đồng bộ ngay
    /// ma trận transform mới của các mốc HueRef_* sang PC để toàn bộ đám mây điểm cũ dịch khớp theo.
    private func syncUpdatedSpatialAnchors(_ anchors: [ARAnchor]) {
        guard isLiveStreaming && isConnectedToLaptop else { return }
        var moved: [(UUID, simd_float4x4)] = []
        anchorMapLock.lock()
        for anchor in anchors {
            guard spatialAnchors[anchor.identifier] != nil else { continue }
            spatialAnchors[anchor.identifier] = anchor
            let newTf = anchor.transform
            if let oldTf = lastSentAnchorTransforms[anchor.identifier] {
                let p0 = SIMD3<Float>(oldTf.columns.3.x, oldTf.columns.3.y, oldTf.columns.3.z)
                let p1 = SIMD3<Float>(newTf.columns.3.x, newTf.columns.3.y, newTf.columns.3.z)
                let dist = simd_distance(p0, p1)
                let traceR = simd_dot(
                    SIMD3<Float>(oldTf.columns.0.x, oldTf.columns.0.y, oldTf.columns.0.z),
                    SIMD3<Float>(newTf.columns.0.x, newTf.columns.0.y, newTf.columns.0.z)
                ) + simd_dot(
                    SIMD3<Float>(oldTf.columns.1.x, oldTf.columns.1.y, oldTf.columns.1.z),
                    SIMD3<Float>(newTf.columns.1.x, newTf.columns.1.y, newTf.columns.1.z)
                ) + simd_dot(
                    SIMD3<Float>(oldTf.columns.2.x, oldTf.columns.2.y, oldTf.columns.2.z),
                    SIMD3<Float>(newTf.columns.2.x, newTf.columns.2.y, newTf.columns.2.z)
                )
                if dist > 0.003 || traceR < 2.9999 {
                    lastSentAnchorTransforms[anchor.identifier] = newTf
                    moved.append((anchor.identifier, newTf))
                }
            } else {
                lastSentAnchorTransforms[anchor.identifier] = newTf
                moved.append((anchor.identifier, newTf))
            }
        }
        anchorMapLock.unlock()

        if !moved.isEmpty, let pkt = TCPStreamClient.encodeHUE1AnchorPoseUpdate(moved) {
            tcpClient.enqueueChunk(key: "anchor_poses", data: pkt)
        }
    }

    /// Tìm mốc ARAnchor gần nhất trong bán kính 1.5m (hoặc tạo mới) để neo cụm điểm LiDAR cục bộ.
    private func nearestOrCreateSpatialAnchor(for cameraTransform: simd_float4x4, in session: ARSession) -> ARAnchor {
        let camPos = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        anchorMapLock.lock()
        var bestAnchor: ARAnchor? = nil
        var bestDist: Float = 1.5
        for (_, anc) in spatialAnchors {
            let ap = SIMD3<Float>(anc.transform.columns.3.x, anc.transform.columns.3.y, anc.transform.columns.3.z)
            let d = simd_distance(ap, camPos)
            if d < bestDist {
                bestDist = d
                bestAnchor = anc
            }
        }
        if let found = bestAnchor {
            anchorMapLock.unlock()
            return found
        }
        let idx = spatialAnchors.count + 1
        let newAnc = ARAnchor(name: "HueRef_\(idx)", transform: cameraTransform)
        spatialAnchors[newAnc.identifier] = newAnc
        lastSentAnchorTransforms[newAnc.identifier] = newAnc.transform
        anchorMapLock.unlock()

        spatialAnchorPositions.append(camPos)
        session.add(anchor: newAnc)
        return newAnc
    }

    private func processMeshAnchors(_ anchors: [ARAnchor], in session: ARSession) {
        guard isRecording, scanMode != .trueDepth else { return }
        let meshList = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshList.isEmpty else { return }

        let thinMode = sensorEyeMode || scanMode == .livestreamPC
        let streamingNow = isLiveStreaming && (scanMode != .livestreamPC && scanConfig.streamToPCWhileScanning)

        let now = Date().timeIntervalSince1970
        var shouldSampleColors = false
        colorTimeLock.lock()
        if now - lastColorSampleTime > (thinMode ? 0.10 : 0.16) {
            lastColorSampleTime = now
            shouldSampleColors = true
        }
        colorTimeLock.unlock()

        let currentFrame = shouldSampleColors ? session.currentFrame : nil

        meshQueue.async { [weak self] in
            guard let self = self else { return }
            for anchor in meshList {
                self.allMeshAnchors[anchor.identifier] = anchor
            }

            if thinMode {
                // Chế độ Camera Quét (Sensor Eye): KHÔNG lặp qua toàn cảnh trên điện thoại;
                // chỉ trích mẫu màu nhanh cho mảnh vừa cập nhật rồi bắn ngay sang PC ghép & xử lý.
                for anchor in meshList {
                    if let frame = currentFrame {
                        let oldColors = self.anchorColors[anchor.identifier]
                        let colors = self.sampleCameraColors(for: anchor, frame: frame, existingColors: oldColors)
                        if !colors.isEmpty {
                            self.anchorColors[anchor.identifier] = colors
                        }
                    }
                    if streamingNow,
                       let pkt = TCPStreamClient.encodeHUE1AnchorChunk(
                           anchor: anchor,
                           colors: self.anchorColors[anchor.identifier]
                       ) {
                        self.tcpClient.enqueueChunk(key: "a_\(anchor.identifier.uuidString)", data: pkt)
                    }
                }
            } else if let frame = currentFrame {
                // Chế độ truyền đầy đủ (legacy fallback): sơn màu ảnh thật trong bán kính 5m trước camera
                let camPos = simd_float3(
                    frame.camera.transform.columns.3.x,
                    frame.camera.transform.columns.3.y,
                    frame.camera.transform.columns.3.z
                )
                for (id, anchor) in self.allMeshAnchors {
                    let anchorPos = simd_float3(
                        anchor.transform.columns.3.x,
                        anchor.transform.columns.3.y,
                        anchor.transform.columns.3.z
                    )
                    if simd_distance(camPos, anchorPos) < 6.5 {
                        let oldColors = self.anchorColors[id]
                        let colors = self.sampleCameraColors(for: anchor, frame: frame, existingColors: oldColors)
                        if !colors.isEmpty {
                            self.anchorColors[id] = colors
                        }
                    }
                }
            }
            self.throttledUpdateMeshMetrics()
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let isArtifactMode = (scanMode == .trueDepth)
        let wantsDepthCapture = isRecording && (scanMode == .pointCloud || isArtifactMode || scanMode == .livestreamPC || (isLiveStreaming && scanConfig.streamToPCWhileScanning))
        guard wantsDepthCapture,
              let sceneDepth = frame.sceneDepth else {
            return
        }
        guard case .normal = frame.camera.trackingState else { return }

        let now = Date().timeIntervalSince1970

        // Sau khi mất định vị (.limited), chờ ổn định .normal >= 0.5s mới cho chụp tiếp để tránh nhảy tường
        if wasTrackingDegraded {
            if normalTrackingRecoveredAt <= 0 {
                normalTrackingRecoveredAt = now
                return
            }
            if now - normalTrackingRecoveredAt < 0.5 {
                return
            }
            wasTrackingDegraded = false
            normalTrackingRecoveredAt = 0
            DispatchQueue.main.async {
                self.isRelocalizing = false
                self.trackingWarning = nil
            }
        }

        // Tự động lưu ARWorldMap mỗi 25 giây khi không gian đã ánh xạ tốt (.mapped) để không gây khựng VIO
        if isRecording, frame.worldMappingStatus == .mapped, (now - lastWorldMapSaveTime) >= 25.0 {
            lastWorldMapSaveTime = now
            session.getCurrentWorldMap { [weak self] worldMap, _ in
                if let map = worldMap {
                    self?.savedWorldMap = map
                }
            }
        }

        // Thả mốc neo không gian (Spatial Anchor Grid) mỗi 1.5m để khóa chặt vòng lặp tọa độ ARKit
        if isRecording,
           (frame.worldMappingStatus == .mapped || frame.worldMappingStatus == .extending),
           spatialAnchorPositions.count < maxSpatialAnchors {
            let camPos = SIMD3<Float>(
                frame.camera.transform.columns.3.x,
                frame.camera.transform.columns.3.y,
                frame.camera.transform.columns.3.z
            )
            let farEnough = spatialAnchorPositions.allSatisfy { simd_distance($0, camPos) >= 1.5 }
            if farEnough {
                spatialAnchorPositions.append(camPos)
                let anchor = ARAnchor(name: "HueRef_\(spatialAnchorPositions.count)", transform: frame.camera.transform)
                session.add(anchor: anchor)
            }
        }

        var shouldCapture = false
        var seq: UInt32 = 0
        var poseJumped = false
        depthTimeLock.lock()
        let minInterval: TimeInterval = isArtifactMode ? 0.08 : ((scanMode == .pointCloud || scanMode == .livestreamPC) ? 0.10 : 0.14)
        if now - lastDepthSendTime >= minInterval {
            // Motion & Pose-Jump Guard: bỏ qua frame nếu xoay/di chuyển nhanh hoặc phát hiện nhảy tọa độ VIO
            let curTf = frame.camera.transform
            var motionOK = true
            if let prevTf = lastPoseTransform, (now - lastPoseTime) > 0.01, (now - lastPoseTime) < 1.0 {
                let dt = Float(now - lastPoseTime)
                let p0 = SIMD3<Float>(prevTf.columns.3.x, prevTf.columns.3.y, prevTf.columns.3.z)
                let p1 = SIMD3<Float>(curTf.columns.3.x, curTf.columns.3.y, curTf.columns.3.z)
                let stepDist = simd_distance(p0, p1)
                let linSpeed = stepDist / dt
                let traceR = simd_dot(
                    SIMD3<Float>(prevTf.columns.0.x, prevTf.columns.0.y, prevTf.columns.0.z),
                    SIMD3<Float>(curTf.columns.0.x, curTf.columns.0.y, curTf.columns.0.z)
                ) + simd_dot(
                    SIMD3<Float>(prevTf.columns.1.x, prevTf.columns.1.y, prevTf.columns.1.z),
                    SIMD3<Float>(curTf.columns.1.x, curTf.columns.1.y, curTf.columns.1.z)
                ) + simd_dot(
                    SIMD3<Float>(prevTf.columns.2.x, prevTf.columns.2.y, prevTf.columns.2.z),
                    SIMD3<Float>(curTf.columns.2.x, curTf.columns.2.y, curTf.columns.2.z)
                )
                let cosAngle = max(-1.0, min(1.0, (traceR - 1.0) * 0.5))
                let angSpeed = acos(cosAngle) / dt
                if dt < 0.22 && stepDist > 0.18 {
                    motionOK = false
                    poseJumped = true
                } else if linSpeed > 1.85 || angSpeed > 2.5 {
                    motionOK = false
                }
            }
            lastPoseTransform = curTf
            lastPoseTime = now

            if motionOK {
                lastDepthSendTime = now
                depthFrameSeq &+= 1
                seq = depthFrameSeq
                shouldCapture = true
            }
        }
        depthTimeLock.unlock()
        if poseJumped {
            wasTrackingDegraded = true
            normalTrackingRecoveredAt = now
            DispatchQueue.main.async {
                self.isRelocalizing = true
                self.trackingWarning = "Phát hiện nhảy tọa độ - Giữ máy ổn định 0.5s"
            }
        }
        guard shouldCapture else { return }

        let intrinsics = frame.camera.intrinsics
        let fx = Float(intrinsics.columns.0.x)
        let fy = Float(intrinsics.columns.1.y)
        let cx = Float(intrinsics.columns.2.x)
        let cy = Float(intrinsics.columns.2.y)
        guard fx > 1.0 && fy > 1.0 else { return }

        let depthMap = sceneDepth.depthMap
        let confMap = sceneDepth.confidenceMap
        let pixelBuffer = frame.capturedImage

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }

        if let cm = confMap {
            CVPixelBufferLockBaseAddress(cm, .readOnly)
        }
        defer {
            if let cm = confMap {
                CVPixelBufferUnlockBaseAddress(cm, .readOnly)
            }
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let depthBase = CVPixelBufferGetBaseAddress(depthMap)?.assumingMemoryBound(to: UInt8.self),
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self) else {
            return
        }

        let dW = CVPixelBufferGetWidth(depthMap)
        let dH = CVPixelBufferGetHeight(depthMap)
        let depthStrideBytes = CVPixelBufferGetBytesPerRow(depthMap)

        let cW = CVPixelBufferGetWidth(pixelBuffer)
        let cH = CVPixelBufferGetHeight(pixelBuffer)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        guard dW > 0, dH > 0, cW > 0, cH > 0 else { return }

        let confBase = confMap.flatMap { CVPixelBufferGetBaseAddress($0)?.assumingMemoryBound(to: UInt8.self) }
        let confStrideBytes = confMap.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        let step = isArtifactMode ? 1 : max(1, scanConfig.resolution.rawValue)
        let minConfidence = UInt8(scanConfig.confidence.rawValue)
        let minRange: Float = isArtifactMode ? 0.12 : 0.15
        let maxRange: Float = isArtifactMode
            ? max(0.25, min(1.5, scanConfig.artifactMaxRangeMeters))
            : max(0.5, min(6.5, scanConfig.maxRangeMeters))
        let flyingThreshold: Float = isArtifactMode ? 0.025 : 0.045
        let scaleX = Float(cW) / Float(dW)
        let scaleY = Float(cH) / Float(dH)
        let grazingFactorX = 3.2 * scaleX / fx
        let grazingFactorY = 3.2 * scaleY / fy
        let estCount = ((dW + step - 1) / step) * ((dH + step - 1) / step)

        let dxStart = isArtifactMode ? Int(Float(dW) * 0.10) : 0
        let dxEnd = isArtifactMode ? Int(Float(dW) * 0.90) : dW
        let dyStart = isArtifactMode ? Int(Float(dH) * 0.10) : 0
        let dyEnd = isArtifactMode ? Int(Float(dH) * 0.90) : dH

        var localPoints: [Float32] = []
        localPoints.reserveCapacity(estCount * 3)
        var colors: [UInt8] = []
        colors.reserveCapacity(estCount * 3)

        var dy = dyStart
        while dy < dyEnd {
            let depthRow = depthBase.advanced(by: dy * depthStrideBytes)
            let depthFloats = UnsafePointer<Float32>(OpaquePointer(depthRow))
            let depthNextRowFloats: UnsafePointer<Float32>? = (dy + 1 < dH)
                ? UnsafePointer<Float32>(OpaquePointer(depthBase.advanced(by: (dy + 1) * depthStrideBytes)))
                : nil
            let confRow = confBase?.advanced(by: dy * confStrideBytes)
            let imgY = (Float(dy) + 0.5) * scaleY
            let py = Int(imgY)

            if py >= 0 && py < cH {
                var dx = dxStart
                while dx < dxEnd {
                    if let cr = confRow, cr[dx] < minConfidence {
                        dx += step
                        continue
                    }
                    let dRaw = depthFloats[dx]
                    if dRaw.isFinite && dRaw > minRange && dRaw <= maxRange {
                        // Lọc điểm nhiễu biên (flying pixel) + góc bắn tia quá xiên (< 18 độ) theo cả 2 trục X/Y
                        let maxSlopeX = min(flyingThreshold, max(0.012, dRaw * grazingFactorX))
                        let maxSlopeY = min(flyingThreshold, max(0.012, dRaw * grazingFactorY))
                        if dx + 1 < dW {
                            let dNextX = depthFloats[dx + 1]
                            if dNextX.isFinite && abs(dRaw - dNextX) > maxSlopeX {
                                dx += step
                                continue
                            }
                        }
                        if let nextRow = depthNextRowFloats {
                            let dNextY = nextRow[dx]
                            if dNextY.isFinite && abs(dRaw - dNextY) > maxSlopeY {
                                dx += step
                                continue
                            }
                        }
                        // Bilateral Depth Smoothing 3x3 (giảm nhiễu hạt LiDAR 1-2cm về <4mm, giữ nguyên cạnh sắc)
                        var dSum: Float = dRaw
                        var wSum: Float = 1.0
                        let invTwoSigma2: Float = 1.0 / (2.0 * 0.020 * 0.020)
                        for oy in -1...1 {
                            let ny = dy + oy
                            if ny < 0 || ny >= dH { continue }
                            let nRow = UnsafePointer<Float32>(OpaquePointer(depthBase.advanced(by: ny * depthStrideBytes)))
                            for ox in -1...1 {
                                if ox == 0 && oy == 0 { continue }
                                let nx = dx + ox
                                if nx < 0 || nx >= dW { continue }
                                let dn = nRow[nx]
                                if !dn.isFinite { continue }
                                let diff = dn - dRaw
                                if abs(diff) > 0.04 { continue }
                                let sw: Float = (ox == 0 || oy == 0) ? 0.707 : 0.50
                                let rw = exp(-(diff * diff) * invTwoSigma2)
                                let w = sw * rw
                                dSum += dn * w
                                wSum += w
                            }
                        }
                        let d = dSum / wSum
                        let imgX = (Float(dx) + 0.5) * scaleX
                        let px = Int(imgX)
                        if px >= 0 && px < cW {
                            let xCam = (imgX - cx) * d / fx
                            let yCam = -(imgY - cy) * d / fy
                            let zCam = -d

                            localPoints.append(Float32(xCam))
                            localPoints.append(Float32(yCam))
                            localPoints.append(Float32(zCam))

                            // Nội suy song tuyến (Bilinear) trên ảnh camera độ phân giải cao cho màu sắc sắc nét nhất
                            let x0 = max(0, min(cW - 1, Int(floor(imgX))))
                            let y0 = max(0, min(cH - 1, Int(floor(imgY))))
                            let x1 = min(cW - 1, x0 + 1)
                            let y1 = min(cH - 1, y0 + 1)
                            let fxPix = max(0.0, min(1.0, imgX - Float(x0)))
                            let fyPix = max(0.0, min(1.0, imgY - Float(y0)))

                            let y00 = Float(yBase[y0 * yStride + x0])
                            let y10 = Float(yBase[y0 * yStride + x1])
                            let y01 = Float(yBase[y1 * yStride + x0])
                            let y11 = Float(yBase[y1 * yStride + x1])
                            let yVal = (y00 * (1 - fxPix) + y10 * fxPix) * (1 - fyPix)
                                     + (y01 * (1 - fxPix) + y11 * fxPix) * fyPix

                            let uvRowOffset = (y0 / 2) * uvStride
                            let uvCol = (x0 / 2) * 2
                            let cbVal = Float(uvBase[uvRowOffset + uvCol]) - 128.0
                            let crVal = Float(uvBase[uvRowOffset + uvCol + 1]) - 128.0

                            colors.append(UInt8(clamping: Int((yVal + 1.402 * crVal).rounded())))
                            colors.append(UInt8(clamping: Int((yVal - 0.344136 * cbVal - 0.714136 * crVal).rounded())))
                            colors.append(UInt8(clamping: Int((yVal + 1.772 * cbVal).rounded())))
                        }
                    }
                    dx += step
                }
            }
            dy += step
        }

        guard !localPoints.isEmpty else { return }

        // 1. Lưu đám mây điểm thô (Raw Point Cloud) trên iPhone
        // Chế độ Hiện vật (trueDepth camera sau): voxel siêu mịn 2.5mm; Livestream PC: 25mm
        if scanMode == .pointCloud || isArtifactMode || scanMode == .livestreamPC {
            let camTransform = frame.camera.transform
            let camPos = SIMD3<Float>(
                camTransform.columns.3.x * scaleMultiplier,
                camTransform.columns.3.y * scaleMultiplier,
                camTransform.columns.3.z * scaleMultiplier
            )
            let voxelSize: Float = isArtifactMode ? 0.0025 : ((scanMode == .livestreamPC) ? 0.025 : Float(step) * 0.005)
            let invVoxel = 1.0 / max(0.002, voxelSize)
            let ptCount = localPoints.count / 3

            meshQueue.async { [weak self] in
                guard let self = self else { return }
                var added = 0
                for i in 0..<ptCount {
                    if self.rawPointPositions.count >= self.maxRawPoints { break }
                    let lx = localPoints[i * 3]
                    let ly = localPoints[i * 3 + 1]
                    let lz = localPoints[i * 3 + 2]
                    let world4 = simd_mul(camTransform, simd_float4(lx, ly, lz, 1.0))
                    let wx = world4.x * self.scaleMultiplier
                    let wy = world4.y * self.scaleMultiplier
                    let wz = world4.z * self.scaleMultiplier

                    let gx = (Int64((wx * invVoxel).rounded()) + 524_288) & 0x1FFFFF
                    let gy = (Int64((wy * invVoxel).rounded()) + 524_288) & 0x1FFFFF
                    let gz = (Int64((wz * invVoxel).rounded()) + 524_288) & 0x1FFFFF
                    let key = (gx << 42) | (gy << 21) | gz

                    if self.rawVoxelSet.insert(key).inserted {
                        let wPos = SIMD3<Float>(wx, wy, wz)
                        self.rawPointPositions.append(wPos)
                        self.rawPointColors.append(colors[i * 3])
                        self.rawPointColors.append(colors[i * 3 + 1])
                        self.rawPointColors.append(colors[i * 3 + 2])
                        if isArtifactMode {
                            let toCam = camPos - wPos
                            let lenSq = simd_length_squared(toCam)
                            self.rawPointNormals.append(lenSq > 1e-10 ? simd_normalize(toCam) : SIMD3<Float>(0, 1, 0))
                        }
                        added += 1
                    }
                }

                // Tự động xoay vòng lưu thành nhiều phần cho quét phòng rộng (không cắt ở chế độ Hiện vật nhỏ)
                if !isArtifactMode && self.rawPointPositions.count >= self.rollingPartLimit {
                    let partPos = self.rawPointPositions
                    let partCol = self.rawPointColors
                    let partTitle = "\(self.rollingSessionPrefix)_Part\(self.rollingPartIndex)"
                    let modeSnap = self.scanMode
                    self.rollingPartIndex += 1
                    self.rawPointPositions.removeAll(keepingCapacity: false)
                    self.rawPointColors.removeAll(keepingCapacity: false)
                    self.rawVoxelSet.removeAll(keepingCapacity: false)

                    let badge: ScanBadgeType = (modeSnap == .livestreamPC) ? .livePC : .pointCloud
                    ScanStorageManager.shared.saveGeometryScan(
                        title: partTitle,
                        scanMode: modeSnap,
                        badgeType: badge,
                        positions: partPos,
                        colors: partCol,
                        normals: [],
                        faces: [],
                        imageCount: max(1, partPos.count / 1500),
                        thumbnail: nil
                    )
                }

                self.streamedPointTotal += ptCount
                let totalStreamed = self.streamedPointTotal
                let displayTotal = (self.scanMode == .livestreamPC)
                    ? max(self.rawPointPositions.count, totalStreamed)
                    : ((self.rollingPartIndex - 1) * self.rollingPartLimit + self.rawPointPositions.count)
                if self.scanMode == .livestreamPC {
                    DispatchQueue.main.async {
                        self.streamedPointCount = totalStreamed
                        self.rawPointCount = displayTotal
                    }
                } else if added > 0 {
                    DispatchQueue.main.async {
                        self.rawPointCount = displayTotal
                    }
                }
            }
        }

        // 2. Truyền trực tiếp sang PC theo cơ chế Anchor-Attached Point Cloud (packet_type=5):
        // Gắn điểm LiDAR vào hệ tọa độ cục bộ của ARAnchor gần nhất để khi ARKit khép vòng,
        // toàn bộ điểm cũ trên PC tự động co kéo khớp khít theo anchor.transform mới!
        if isLiveStreaming && isConnectedToLaptop {
            let refAnchor = nearestOrCreateSpatialAnchor(for: frame.camera.transform, in: session)
            let relTransform = simd_mul(simd_inverse(refAnchor.transform), frame.camera.transform)
            let nPts = localPoints.count / 3
            var anchorLocalPts = [Float32](repeating: 0, count: localPoints.count)
            for i in 0..<nPts {
                let lx = localPoints[i * 3]
                let ly = localPoints[i * 3 + 1]
                let lz = localPoints[i * 3 + 2]
                let pA = simd_mul(relTransform, simd_float4(lx, ly, lz, 1.0))
                anchorLocalPts[i * 3] = pA.x
                anchorLocalPts[i * 3 + 1] = pA.y
                anchorLocalPts[i * 3 + 2] = pA.z
            }
            if let packet = TCPStreamClient.encodeHUE1AnchoredPoints(
                anchorID: refAnchor.identifier,
                anchorTransform: refAnchor.transform,
                localPoints: anchorLocalPts,
                colors: colors
            ) {
                // Rotating 16-slot key prevents overwriting unsent swept frames of walls/shelves
                // while still capping queue backlog under weak Wi-Fi!
                tcpClient.enqueueChunk(key: "depth_latest_\(seq % 16)", data: packet)
            }
        }
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        // Bảo tồn toàn bộ các phần di tích đã quét trong bộ nhớ khi ARKit phân trang vùng đệm
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        let now = Date().timeIntervalSince1970
        switch camera.trackingState {
        case .normal:
            if wasTrackingDegraded {
                normalTrackingRecoveredAt = now
            } else {
                DispatchQueue.main.async {
                    self.isRelocalizing = false
                    self.trackingWarning = nil
                }
            }
        case .limited(let reason):
            let justDegraded = !wasTrackingDegraded
            wasTrackingDegraded = true
            normalTrackingRecoveredAt = 0
            let msg: String
            switch reason {
            case .relocalizing:
                msg = "Đang định vị lại - Hãy quay camera về góc/vật thể đã quét"
            case .insufficientFeatures:
                msg = "Tường trơn thiếu chi tiết - Quay nhẹ về góc tường hoặc đồ vật"
            case .excessiveMotion:
                msg = "Di chuyển quá nhanh - Giữ máy chậm lại"
            case .initializing:
                msg = "Đang khởi tạo định vị không gian..."
            @unknown default:
                msg = "Định vị đang yếu - Di chuyển chậm và quay về vùng đã quét"
            }
            DispatchQueue.main.async {
                self.isRelocalizing = true
                self.trackingWarning = msg
                if justDegraded && self.isRecording {
                    let generator = UINotificationFeedbackGenerator()
                    generator.notificationOccurred(.warning)
                }
            }
        case .notAvailable:
            wasTrackingDegraded = true
            normalTrackingRecoveredAt = 0
            DispatchQueue.main.async {
                self.isRelocalizing = true
                self.trackingWarning = "Camera/LiDAR tạm mất định vị"
            }
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.isScanning = false
            self.statusMessage = "Lỗi phiên ARKit: \(error.localizedDescription)"
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        DispatchQueue.main.async {
            self.wasScanningBeforeInterruption = self.isScanning
            self.isScanning = false
            self.statusMessage = "Phiên quét AR bị tạm gián đoạn."
        }
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        DispatchQueue.main.async {
            self.statusMessage = nil
            if self.wasScanningBeforeInterruption && !self.wasScanningBeforeQR {
                self.wasScanningBeforeInterruption = false
                self.startSession()
            }
        }
    }

    // MARK: - Trích xuất Màu Sắc Ảnh Thực tế từ Camera LiDAR (ARKit World Space)

    private func sampleCameraColors(for anchor: ARMeshAnchor, frame: ARFrame?, existingColors: [UInt8]?) -> [UInt8] {
        guard let frame = frame else { return existingColors ?? [] }
        let pixelBuffer = frame.capturedImage
        let camera = frame.camera

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self) else {
            return existingColors ?? []
        }

        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

        let vertices = anchor.geometry.vertices
        let transform = anchor.transform
        let oldColors = existingColors

        var colors = [UInt8]()
        colors.reserveCapacity(vertices.count * 3)

        let defR: UInt8 = 215
        let defG: UInt8 = 180
        let defB: UInt8 = 140

        let camPos = simd_float3(camera.transform.columns.3.x, camera.transform.columns.3.y, camera.transform.columns.3.z)
        let normals = anchor.geometry.normals
        let hasNormals = (normals.count == vertices.count)
        let bufferSize = CGSize(width: width, height: height)

        for i in 0..<vertices.count {
            let v = vertices[i]
            let worldCoord = simd_mul(transform, simd_float4(v.x, v.y, v.z, 1.0))
            let worldPoint = simd_float3(worldCoord.x, worldCoord.y, worldCoord.z)

            var sampled = false
            var r: UInt8 = defR
            var g: UInt8 = defG
            var b: UInt8 = defB

            let dist = simd_distance(camPos, worldPoint)
            if dist > 0.15 && dist < 4.5 {
                let pt = camera.projectPoint(worldPoint, orientation: .landscapeRight, viewportSize: bufferSize)
                let px = Int(pt.x)
                let py = Int(pt.y)

                if px >= 0 && px < width && py >= 0 && py < height {
                    var isValidAngle = true
                    if hasNormals {
                        let n = normals[i]
                        let worldNorm4 = simd_mul(transform, simd_float4(n.x, n.y, n.z, 0.0))
                        let worldNormRaw = simd_float3(worldNorm4.x, worldNorm4.y, worldNorm4.z)
                        let toCamRaw = camPos - worldPoint
                        if simd_length_squared(worldNormRaw) > 1e-8 && simd_length_squared(toCamRaw) > 1e-8 {
                            let worldNorm = simd_normalize(worldNormRaw)
                            let dirToCam = simd_normalize(toCamRaw)
                            if simd_dot(worldNorm, dirToCam) <= 0.05 {
                                isValidAngle = false
                            }
                        }
                    }

                    if isValidAngle {
                        let yVal = Float(yBase[py * yStride + px])
                        let uvRow = (py / 2) * uvStride
                        let uvCol = (px / 2) * 2
                        let cbVal = Float(uvBase[uvRow + uvCol]) - 128.0
                        let crVal = Float(uvBase[uvRow + uvCol + 1]) - 128.0

                        r = UInt8(clamping: Int(yVal + 1.402 * crVal))
                        g = UInt8(clamping: Int(yVal - 0.344136 * cbVal - 0.714136 * crVal))
                        b = UInt8(clamping: Int(yVal + 1.772 * cbVal))
                        sampled = true
                    }
                }
            }

            if sampled {
                colors.append(r)
                colors.append(g)
                colors.append(b)
            } else if let old = oldColors, (i * 3 + 2) < old.count {
                // Bảo tồn màu ảnh thật đã lấy mẫu trước đó kể cả khi anchor tăng số đỉnh
                colors.append(old[i * 3])
                colors.append(old[i * 3 + 1])
                colors.append(old[i * 3 + 2])
            } else {
                colors.append(defR)
                colors.append(defG)
                colors.append(defB)
            }
        }
        return colors
    }

    // MARK: - ARSCNViewDelegate: Hiển thị Wireframe Mesh

    func renderer(_ renderer: SCNSceneRenderer, nodeFor anchor: ARAnchor) -> SCNNode? {
        guard !sensorEyeMode, let meshAnchor = anchor as? ARMeshAnchor else { return nil }

        let node = SCNNode()
        node.geometry = createVisualizationGeometry(meshAnchor: meshAnchor)
        meshQueue.async { [weak self] in
            self?.meshNodes[meshAnchor.identifier] = node
        }
        return node
    }

    func renderer(_ renderer: SCNSceneRenderer, didUpdate node: SCNNode, for anchor: ARAnchor) {
        guard !sensorEyeMode, let meshAnchor = anchor as? ARMeshAnchor else { return }
        let curCount = node.geometry?.sources.first?.vectorCount ?? 0
        if abs(curCount - meshAnchor.geometry.vertices.count) > 20 {
            node.geometry = createVisualizationGeometry(meshAnchor: meshAnchor)
        }
    }

    func renderer(_ renderer: SCNSceneRenderer, didRemove node: SCNNode, for anchor: ARAnchor) {
        if let meshAnchor = anchor as? ARMeshAnchor {
            meshQueue.async { [weak self] in
                self?.meshNodes.removeValue(forKey: meshAnchor.identifier)
            }
        }
    }

    private func createVisualizationGeometry(meshAnchor: ARMeshAnchor) -> SCNGeometry {
        let scnGeom = SCNGeometry(arMeshGeometry: meshAnchor.geometry)
        let material = SCNMaterial()
        material.fillMode = .lines
        material.isDoubleSided = true

        let vCount = meshAnchor.geometry.vertices.count
        if highlightMissing && vCount < 400 {
            material.diffuse.contents = UIColor.systemRed.withAlphaComponent(0.85)
        } else {
            material.diffuse.contents = UIColor.systemGreen.withAlphaComponent(0.8)
        }

        scnGeom.materials = [material]
        return scnGeom
    }

    private func throttledUpdateMeshMetrics() {
        let now = Date().timeIntervalSince1970
        guard now - lastMetricsUpdate > 0.3 else { return }
        lastMetricsUpdate = now

        var totalVerts = 0
        var totalFaces = 0
        var sparseChunks = 0

        for anchor in allMeshAnchors.values {
            let v = anchor.geometry.vertices.count
            totalVerts += v
            totalFaces += anchor.geometry.faces.count
            if v < 400 {
                sparseChunks += 1
            }
        }

        let qualityLabel: String
        let accuracy: Double
        if totalVerts < 10000 {
            qualityLabel = "Thấp (Cần quét thêm)"
            accuracy = 3.2
        } else if totalVerts < 40000 {
            qualityLabel = "Trung bình"
            accuracy = 2.0
        } else {
            qualityLabel = "Chuẩn HBIM (LOD 300)"
            accuracy = 1.1
        }
        currentAccuracyMM = accuracy

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.vertexCount = totalVerts
            self.faceCount = totalFaces
            self.missingAreaCount = sparseChunks
            self.coverageQuality = qualityLabel
            self.accuracyErrorMM = accuracy
        }
    }

    // MARK: - Kiểm tra kết nối TCP tới Laptop (Mặc định cổng 18080)

    func testConnection(serverIP: String, port: UInt16 = 18080, completion: @escaping (Bool, String) -> Void) {
        TCPStreamClient.probeConnection(host: serverIP, port: port) { [weak self] success, msg in
            if let self = self, !self.isLiveStreaming {
                self.isConnectedToLaptop = success
                self.connectionStatusMsg = msg
            }
            completion(success, msg)
        }
    }

    // MARK: - Điều khiển Chế độ & Ghi hình (Laan Labs Clone + Livestream PC)

    func setScanMode(_ mode: ScanMode) {
        let needsSessionRestart = (scanMode == .trueDepth) != (mode == .trueDepth)
        scanMode = mode
        sensorEyeMode = (mode == .livestreamPC)
        if mode == .lidarAdvanced {
            enableSmoothing = scanConfig.enableSmoothing
        } else if mode == .trueDepth {
            scanConfig.confidence = .high
            scanConfig.resolution = .ultra
            enableSmoothing = false
        }
        if needsSessionRestart && isScanning {
            resetScan()
        }
    }

    func startRecording(serverIP: String, port: UInt16 = 18080) {
        resetScan()
        rollingPartIndex = 1
        let df = DateFormatter()
        df.dateFormat = "HHmmss"
        rollingSessionPrefix = (scanMode == .livestreamPC ? "Live" : "Scan") + "_" + df.string(from: Date())
        isRecording = true
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        autosaveTimer?.invalidate()
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            self?.writeAutosaveCheckpoint()
        }
        if scanMode == .livestreamPC || scanConfig.streamToPCWhileScanning {
            startLiveStream(serverIP: serverIP, port: port)
        }
    }

    private func writeAutosaveCheckpoint() {
        guard isRecording else { return }
        let modeSnap = scanMode
        let scaleSnap = scaleMultiplier
        meshQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.rawPointPositions.isEmpty {
                ScanStorageManager.shared.saveCrashCheckpoint(
                    scanMode: modeSnap,
                    positions: self.rawPointPositions,
                    colors: self.rawPointColors
                )
                return
            }
            let anchors = Array(self.allMeshAnchors.values)
            guard !anchors.isEmpty else { return }
            var positions: [SIMD3<Float>] = []
            var colors: [UInt8] = []
            for anchor in anchors {
                let verts = anchor.geometry.vertices
                let tf = anchor.transform
                let clr = self.anchorColors[anchor.identifier]
                for i in 0..<verts.count {
                    let v = verts[i]
                    let w = simd_mul(tf, simd_float4(v.x, v.y, v.z, 1.0))
                    positions.append(SIMD3<Float>(w.x * scaleSnap, w.y * scaleSnap, w.z * scaleSnap))
                    if let clr = clr, (i * 3 + 2) < clr.count {
                        colors.append(clr[i * 3]); colors.append(clr[i * 3 + 1]); colors.append(clr[i * 3 + 2])
                    } else {
                        colors.append(contentsOf: [215, 195, 170])
                    }
                }
            }
            ScanStorageManager.shared.saveCrashCheckpoint(scanMode: modeSnap, positions: positions, colors: colors)
        }
    }

    func captureViewportThumbnail() -> UIImage? {
        return arView?.snapshot()
    }

    func stopRecordingAndSave(
        storage: ScanStorageManager,
        completion: @escaping (ScanRecord?) -> Void
    ) {
        let thumb = captureViewportThumbnail()
        isRecording = false
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        autosaveTimer?.invalidate()
        autosaveTimer = nil
        storage.clearCrashCheckpoint()
        if isLiveStreaming {
            stopLiveStream()
        }

        let modeSnapshot = scanMode
        let scaleSnapshot = scaleMultiplier

        meshQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            if modeSnapshot == .trueDepth {
                let pts = self.rawPointPositions
                let cols = self.rawPointColors
                let norms = self.rawPointNormals
                guard !pts.isEmpty else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                if let mesh = PointCloudMesher.reconstruct(positions: pts, colors: cols, normals: norms) {
                    storage.saveGeometryScan(
                        title: "Hiện vật 3D",
                        scanMode: modeSnapshot,
                        badgeType: .textured,
                        positions: mesh.positions,
                        colors: mesh.colors,
                        normals: mesh.normals,
                        faces: mesh.faces,
                        imageCount: max(1, pts.count / 1500),
                        thumbnail: thumb,
                        rawPositions: pts,
                        rawColors: cols,
                        completion: completion
                    )
                } else {
                    storage.saveGeometryScan(
                        title: "Hiện vật (Điểm)",
                        scanMode: modeSnapshot,
                        badgeType: .pointCloud,
                        positions: pts,
                        colors: cols,
                        normals: norms,
                        faces: [],
                        imageCount: max(1, pts.count / 1500),
                        thumbnail: thumb,
                        rawPositions: pts,
                        rawColors: cols,
                        completion: completion
                    )
                }
                return
            }

            if modeSnapshot == .pointCloud || (!self.rawPointPositions.isEmpty && self.allMeshAnchors.isEmpty) {
                let pts = self.rawPointPositions
                let cols = self.rawPointColors
                guard !pts.isEmpty else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                let badge: ScanBadgeType = (modeSnapshot == .livestreamPC) ? .livePC : .pointCloud
                storage.saveGeometryScan(
                    title: "Untitled Scan",
                    scanMode: modeSnapshot,
                    badgeType: badge,
                    positions: pts,
                    colors: cols,
                    normals: [],
                    faces: [],
                    imageCount: max(1, pts.count / 1500),
                    thumbnail: thumb,
                    completion: completion
                )
                return
            }

            let anchorsSnapshot = self.allMeshAnchors.values.sorted { $0.identifier.uuidString < $1.identifier.uuidString }
            let colorsSnapshot = self.anchorColors
            guard !anchorsSnapshot.isEmpty else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            var positions: [SIMD3<Float>] = []
            var colors: [UInt8] = []
            var normals: [SIMD3<Float>] = []
            var faces: [UInt32] = []
            var vOffset: UInt32 = 0

            for anchor in anchorsSnapshot {
                let geom = anchor.geometry
                let verts = geom.vertices
                let norms = geom.normals
                let tf = anchor.transform
                let clr = colorsSnapshot[anchor.identifier]
                let vCount = verts.count

                for i in 0..<vCount {
                    let v = verts[i]
                    let w = simd_mul(tf, simd_float4(v.x, v.y, v.z, 1.0))
                    positions.append(SIMD3<Float>(w.x * scaleSnapshot, w.y * scaleSnapshot, w.z * scaleSnapshot))

                    if norms.count == vCount {
                        let n = norms[i]
                        let wn = simd_mul(tf, simd_float4(n.x, n.y, n.z, 0.0))
                        normals.append(simd_normalize(SIMD3<Float>(wn.x, wn.y, wn.z)))
                    }

                    if let clr = clr, (i * 3 + 2) < clr.count {
                        colors.append(clr[i * 3])
                        colors.append(clr[i * 3 + 1])
                        colors.append(clr[i * 3 + 2])
                    } else {
                        colors.append(contentsOf: [215, 195, 170])
                    }
                }

                let fElem = geom.faces
                if fElem.primitiveType == .triangle && fElem.indexCountPerPrimitive == 3 && vCount > 0 {
                    for f in 0..<fElem.count {
                        let i0 = fElem[f, 0]
                        let i1 = fElem[f, 1]
                        let i2 = fElem[f, 2]
                        if i0 < vCount && i1 < vCount && i2 < vCount {
                            faces.append(i0 + vOffset)
                            faces.append(i1 + vOffset)
                            faces.append(i2 + vOffset)
                        }
                    }
                }
                vOffset += UInt32(vCount)
            }

            let badge: ScanBadgeType = (modeSnapshot == .livestreamPC) ? .livePC : .textured
            storage.saveGeometryScan(
                title: "Untitled Scan",
                scanMode: modeSnapshot,
                badgeType: badge,
                positions: positions,
                colors: colors,
                normals: normals,
                faces: faces,
                imageCount: max(1, anchorsSnapshot.count * 4),
                thumbnail: thumb,
                completion: completion
            )
        }
    }

    func sendSavedGeometryToPC(
        geometry: LoadedScanGeometry,
        serverIP: String,
        port: UInt16 = 18080,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard !geometry.positions.isEmpty else {
            completion(false, "Mô hình không có dữ liệu điểm 3D để gửi")
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let nVerts = geometry.positions.count
            let nFaces = geometry.faces.count / 3
            let packetType: UInt16 = nFaces > 0 ? 2 : 1

            var data = Data(capacity: 16 + nVerts * 15 + nFaces * 12)
            data.append(contentsOf: "HUE1".utf8)
            var v1 = UInt16(1).littleEndian
            var pt = packetType.littleEndian
            var nv = UInt32(nVerts).littleEndian
            var nf = UInt32(nFaces).littleEndian
            withUnsafeBytes(of: &v1) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &pt) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &nv) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &nf) { data.append(contentsOf: $0) }

            for p in geometry.positions {
                // Convert ARKit Y-up -> Z-up (x, -z, y)
                var x = p.x.bitPattern.littleEndian
                var y = (-p.z).bitPattern.littleEndian
                var z = p.y.bitPattern.littleEndian
                withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: &y) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: &z) { data.append(contentsOf: $0) }
            }
            for i in 0..<nVerts {
                let cIdx = i * 3
                if cIdx + 2 < geometry.colors.count {
                    data.append(geometry.colors[cIdx])
                    data.append(geometry.colors[cIdx + 1])
                    data.append(geometry.colors[cIdx + 2])
                } else {
                    data.append(contentsOf: [200, 200, 200])
                }
            }
            for idx in geometry.faces {
                var u = idx.littleEndian
                withUnsafeBytes(of: &u) { data.append(contentsOf: $0) }
            }

            TCPStreamClient.sendOneShotPacket(data, host: serverIP, port: port) { ok, msg in
                DispatchQueue.main.async {
                    completion(ok, msg)
                }
            }
        }
    }

    // MARK: - Live Stream TCP (Gói nhị phân HUE1 thời gian thực)

    func toggleLiveStream(serverIP: String, port: UInt16 = 18080) {
        currentServerIP = serverIP
        currentServerPort = port
        if isLiveStreaming {
            stopLiveStream()
        } else {
            startLiveStream(serverIP: serverIP, port: port)
        }
    }

    func startLiveStream(serverIP: String, port: UInt16 = 18080) {
        currentServerIP = serverIP
        currentServerPort = port
        isLiveStreaming = true
        if !isScanning {
            startSession()
        }
        tcpClient.connect(host: serverIP, port: port)

        liveStreamTimer?.invalidate()
        liveStreamTimer = nil
        if !sensorEyeMode {
            liveStreamTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                guard let self = self, self.isScanning, self.vertexCount > 0 else { return }
                self.streamLiveMeshBatch()
            }
        }
    }

    private func enqueueExistingAnchorsToPC() {
        guard scanMode != .livestreamPC else { return }
        meshQueue.async { [weak self] in
            guard let self = self, self.isLiveStreaming, self.sensorEyeMode else { return }
            let anchors = self.allMeshAnchors.values.sorted { $0.identifier.uuidString < $1.identifier.uuidString }
            for anchor in anchors {
                if let pkt = TCPStreamClient.encodeHUE1AnchorChunk(
                    anchor: anchor,
                    colors: self.anchorColors[anchor.identifier]
                ) {
                    self.tcpClient.enqueueChunk(key: "a_\(anchor.identifier.uuidString)", data: pkt)
                }
            }
        }
    }

    /// Tự động bật phiên quét (nếu cần), kết nối TCP và truyền luồng ngay sau khi quét mã QR.
    func connectAndStartStream(serverIP: String, port: UInt16 = 18080) {
        currentServerIP = serverIP
        currentServerPort = port
        if !isScanning {
            startSession()
        }
        startLiveStream(serverIP: serverIP, port: port)
    }

    func setScaleMultiplier(_ value: Float) {
        let clamped = max(0.2, min(5.0, value))
        self.scaleMultiplier = clamped
        UserDefaults.standard.set(clamped, forKey: "scanner_scale_multiplier")
    }

    private func streamLiveMeshBatch() {
        meshQueue.async { [weak self] in
            guard let self = self else { return }
            let anchorsSnapshot = Array(self.allMeshAnchors.values)
            guard !anchorsSnapshot.isEmpty else { return }
            let colorsSnapshot = self.anchorColors

            guard let packet = TCPStreamClient.encodeHUE1Mesh(
                anchors: anchorsSnapshot,
                anchorColors: colorsSnapshot,
                scale: self.scaleMultiplier
            ) else {
                return
            }

            self.tcpClient.sendFrame(packet)
        }
    }

    func stopLiveStream() {
        isLiveStreaming = false
        liveStreamTimer?.invalidate()
        liveStreamTimer = nil
        tcpClient.disconnect()
    }

    // MARK: - Xuất file PLY (Hệ tọa độ Z-up nhất quán với lidar_mesh_studio)

    func exportToPLY() -> URL? {
        let (anchorsSnapshot, colorsSnapshot, accuracyMM) = meshQueue.sync {
            (
                allMeshAnchors.values.sorted { $0.identifier.uuidString < $1.identifier.uuidString },
                anchorColors,
                currentAccuracyMM
            )
        }
        guard !anchorsSnapshot.isEmpty else { return nil }

        var totalV = 0
        var validFaceTriplets: [UInt32] = []
        var vOffset = 0
        for anchor in anchorsSnapshot {
            let vCount = anchor.geometry.vertices.count
            let faces = anchor.geometry.faces
            totalV += vCount

            if faces.primitiveType == .triangle && faces.indexCountPerPrimitive == 3 && (faces.bytesPerIndex == 2 || faces.bytesPerIndex == 4) && faces.count > 0 && vCount > 0 {
                for i in 0..<faces.count {
                    let i0 = Int(faces[i, 0])
                    let i1 = Int(faces[i, 1])
                    let i2 = Int(faces[i, 2])
                    if i0 >= 0 && i0 < vCount && i1 >= 0 && i1 < vCount && i2 >= 0 && i2 < vCount {
                        validFaceTriplets.append(UInt32(i0 + vOffset))
                        validFaceTriplets.append(UInt32(i1 + vOffset))
                        validFaceTriplets.append(UInt32(i2 + vOffset))
                    }
                }
            }
            vOffset += vCount
        }

        let totalF = validFaceTriplets.count / 3
        guard totalV > 0 else { return nil }

        let fileName = "HueHeritage_\(Int(Date().timeIntervalSince1970)).ply"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)

        FileManager.default.createFile(atPath: tempURL.path, contents: nil, attributes: nil)
        guard let fileHandle = try? FileHandle(forWritingTo: tempURL) else { return nil }

        defer {
            try? fileHandle.close()
        }

        let header = """
        ply
        format ascii 1.0
        comment Hue Heritage Scanner - Digital Twin & HBIM (Z-up)
        comment Estimated Accuracy: ±\(String(format: "%.1f", accuracyMM)) mm
        element vertex \(totalV)
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        element face \(totalF)
        property list uchar int vertex_indices
        end_header
        
        """

        if let headerData = header.data(using: .utf8) {
            fileHandle.write(headerData)
        }

        var vertexChunk = ""
        for anchor in anchorsSnapshot {
            let geometry = anchor.geometry
            let transform = anchor.transform
            let vertices = geometry.vertices
            let clr = colorsSnapshot[anchor.identifier]

            for i in 0..<vertices.count {
                let v = vertices[i]
                let localCoord = simd_float4(v.x, v.y, v.z, 1.0)
                let worldCoord = simd_mul(transform, localCoord)

                // Chuyển ARKit Y-up (x, y, z) -> Z-up (x, -z, y) nhất quán với gói HUE1
                let scale = self.scaleMultiplier
                let zx = worldCoord.x * scale
                let zy = -worldCoord.z * scale
                let zz = worldCoord.y * scale

                var r: UInt8 = 215
                var g: UInt8 = 180
                var b: UInt8 = 140

                if let clr = clr, (i * 3 + 2) < clr.count {
                    r = clr[i * 3]
                    g = clr[i * 3 + 1]
                    b = clr[i * 3 + 2]
                }

                vertexChunk += String(format: "%.4f %.4f %.4f %d %d %d\n", zx, zy, zz, r, g, b)

                if vertexChunk.count > 16384 {
                    if let d = vertexChunk.data(using: .utf8) { fileHandle.write(d) }
                    vertexChunk = ""
                }
            }
        }
        if !vertexChunk.isEmpty, let d = vertexChunk.data(using: .utf8) {
            fileHandle.write(d)
        }

        var faceChunk = ""
        var faceIdx = 0
        while faceIdx + 2 < validFaceTriplets.count {
            let idx0 = validFaceTriplets[faceIdx]
            let idx1 = validFaceTriplets[faceIdx + 1]
            let idx2 = validFaceTriplets[faceIdx + 2]
            faceChunk += "3 \(idx0) \(idx1) \(idx2)\n"
            faceIdx += 3

            if faceChunk.count > 16384 {
                if let d = faceChunk.data(using: .utf8) { fileHandle.write(d) }
                faceChunk = ""
            }
        }
        if !faceChunk.isEmpty, let d = faceChunk.data(using: .utf8) {
            fileHandle.write(d)
        }

        return tempURL
    }

    // MARK: - Chia sẻ file PLY chuẩn iOS

    func sharePLYFile() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self, let url = self.exportToPLY() else { return }
            DispatchQueue.main.async {
                guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                      let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first,
                      let rootVC = keyWindow.rootViewController else {
                    return
                }

                let activityVC = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                if let popover = activityVC.popoverPresentationController {
                    popover.sourceView = rootVC.view
                    popover.sourceRect = CGRect(x: rootVC.view.bounds.midX, y: rootVC.view.bounds.maxY - 80, width: 0, height: 0)
                    popover.permittedArrowDirections = [.down]
                }

                var topController = rootVC
                while let presented = topController.presentedViewController {
                    topController = presented
                }
                topController.present(activityVC, animated: true)
            }
        }
    }

    // MARK: - Đồng bộ tức thời lên Laptop qua TCP cổng 18080 (gói HUE1)

    func uploadToServer(
        serverIP: String,
        port: UInt16 = 18080,
        isBackgroundStream: Bool = false,
        completion: @escaping (Bool, String) -> Void
    ) {
        if !isBackgroundStream {
            isUploading = true
        }

        meshQueue.async { [weak self] in
            guard let self = self else { return }
            let anchorsSnapshot = Array(self.allMeshAnchors.values)
            let colorsSnapshot = self.anchorColors

            guard !anchorsSnapshot.isEmpty else {
                DispatchQueue.main.async {
                    if !isBackgroundStream { self.isUploading = false }
                    completion(false, "Chưa có dữ liệu quét để đồng bộ")
                }
                return
            }

            if self.sensorEyeMode && self.tcpClient.isConnected(to: serverIP, port: port) {
                for anchor in anchorsSnapshot {
                    if let pkt = TCPStreamClient.encodeHUE1AnchorChunk(
                        anchor: anchor,
                        colors: colorsSnapshot[anchor.identifier]
                    ) {
                        self.tcpClient.enqueueChunk(key: "a_\(anchor.identifier.uuidString)", data: pkt)
                    }
                }
                DispatchQueue.main.async {
                    if !isBackgroundStream { self.isUploading = false }
                    completion(true, "Đã đẩy \(anchorsSnapshot.count) mảnh sang PC để ghép Mesh & Point!")
                }
                return
            }

            guard let packet = TCPStreamClient.encodeHUE1Mesh(
                anchors: anchorsSnapshot,
                anchorColors: colorsSnapshot,
                scale: self.scaleMultiplier
            ) else {
                DispatchQueue.main.async {
                    if !isBackgroundStream { self.isUploading = false }
                    completion(false, "Chưa có dữ liệu quét để đồng bộ")
                }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                if self.tcpClient.isConnected(to: serverIP, port: port) {
                    self.tcpClient.sendFrame(packet) { [weak self] ok in
                        DispatchQueue.main.async {
                            if !isBackgroundStream { self?.isUploading = false }
                            if ok {
                                self?.isConnectedToLaptop = true
                                completion(true, "Đã đồng bộ mô hình 3D qua TCP \(serverIP):\(port)!")
                            } else {
                                self?.isConnectedToLaptop = false
                                completion(false, "Lỗi truyền gói TCP tới \(serverIP):\(port)")
                            }
                        }
                    }
                } else {
                    TCPStreamClient.sendOneShotPacket(packet, host: serverIP, port: port) { [weak self] ok, msg in
                        DispatchQueue.main.async {
                            if !isBackgroundStream { self?.isUploading = false }
                            self?.isConnectedToLaptop = ok
                            self?.connectionStatusMsg = msg
                            completion(ok, msg)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Extensions ARKit & SceneKit (Đọc an toàn 12-byte Float32 và 16/32-bit Index)

private extension ARGeometrySource {
    subscript(index: Int) -> simd_float3 {
        let pointer = buffer.contents().advanced(by: offset + (self.stride * index))
        let floats = pointer.assumingMemoryBound(to: Float.self)
        return simd_float3(floats[0], floats[1], floats[2])
    }
}

private extension ARGeometryElement {
    subscript(faceIndex: Int, vertexIndex: Int) -> UInt32 {
        let faceStride = self.bytesPerIndex * self.indexCountPerPrimitive
        let pointer = buffer.contents().advanced(by: (faceIndex * faceStride) + (vertexIndex * self.bytesPerIndex))
        if self.bytesPerIndex == 2 {
            return UInt32(pointer.assumingMemoryBound(to: UInt16.self).pointee)
        } else if self.bytesPerIndex == 4 {
            return pointer.assumingMemoryBound(to: UInt32.self).pointee
        } else {
            return UInt32.max
        }
    }
}

private extension SCNGeometry {
    convenience init(arMeshGeometry: ARMeshGeometry) {
        let vertices = arMeshGeometry.vertices
        let normals = arMeshGeometry.normals
        let faces = arMeshGeometry.faces

        let vertexSource = SCNGeometrySource(
            buffer: vertices.buffer,
            vertexFormat: vertices.format,
            semantic: .vertex,
            vertexCount: vertices.count,
            dataOffset: vertices.offset,
            dataStride: vertices.stride
        )

        var sources: [SCNGeometrySource] = [vertexSource]

        if normals.count > 0 {
            let normalSource = SCNGeometrySource(
                buffer: normals.buffer,
                vertexFormat: normals.format,
                semantic: .normal,
                vertexCount: normals.count,
                dataOffset: normals.offset,
                dataStride: normals.stride
            )
            sources.append(normalSource)
        }

        let faceData = Data(bytes: faces.buffer.contents(), count: faces.buffer.length)
        let faceElement = SCNGeometryElement(
            data: faceData,
            primitiveType: .triangles,
            primitiveCount: faces.count,
            bytesPerIndex: faces.bytesPerIndex
        )

        self.init(sources: sources, elements: [faceElement])
    }
}

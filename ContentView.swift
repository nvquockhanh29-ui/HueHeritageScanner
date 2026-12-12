import SwiftUI
import ARKit
import SceneKit

struct ARViewContainer: UIViewRepresentable {
    @ObservedObject var manager: ARScannerManager

    func makeUIView(context: Context) -> ARSCNView {
        let arView = ARSCNView(frame: .zero)
        arView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        arView.automaticallyUpdatesLighting = true
        arView.delegate = manager
        arView.session.delegate = manager

        let showWire = manager.isRecording && (manager.scanMode == .lidar || manager.scanMode == .lidarAdvanced)
        arView.debugOptions = showWire ? [.showWireframe] : []

        #if !targetEnvironment(simulator)
        manager.arView = arView
        manager.startSession()
        #endif

        return arView
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {
        let showWire = manager.isRecording && (manager.scanMode == .lidar || manager.scanMode == .lidarAdvanced)
        let expected: ARSCNDebugOptions = showWire ? [.showWireframe] : []
        if uiView.debugOptions != expected {
            uiView.debugOptions = expected
        }
    }
}

private enum ActiveModal: Identifiable {
    case library
    case viewer(ScanRecord)
    case settings
    case qrScanner

    var id: String {
        switch self {
        case .library: return "library"
        case .viewer(let rec): return "viewer_\(rec.id.uuidString)"
        case .settings: return "settings"
        case .qrScanner: return "qrScanner"
        }
    }
}

struct ContentView: View {
    @StateObject private var scanner = ARScannerManager()
    @StateObject private var storage = ScanStorageManager.shared

    @AppStorage("serverIP") private var serverIP: String = "192.168.137.1"
    @AppStorage("serverPort") private var serverPort: Int = 18080

    @State private var activeModal: ActiveModal? = nil
    @State private var showModeMenu = false
    @State private var showQuickTunePanel = false
    @State private var isExpandedView = true
    @State private var showHelpAlert = false
    @State private var showRecoveryAlert = false
    @State private var isSavingScan = false

    @State private var pendingQRTransition = false
    @State private var pendingAutoConnectTarget: QRConnectionTarget? = nil
    @State private var statusToast: String? = nil

    private var validServerPort: UInt16 {
        (1...65535).contains(serverPort) ? UInt16(serverPort) : 18080
    }

    var body: some View {
        ZStack {
            Color.black.edgesIgnoringSafeArea(.all)

            if scanner.scanMode == .roomPlan {
                RoomPlanScreenView(
                    storage: storage,
                    onOpenScans: { activeModal = .library },
                    onOpenModeMenu: { withAnimation(.spring(response: 0.25)) { showModeMenu.toggle() } },
                    onSaved: { record in
                        activeModal = .viewer(record)
                    }
                )
            } else if scanner.scanMode == .photos {
                PhotoCaptureView(
                    storage: storage,
                    onCancel: { scanner.setScanMode(.lidar) },
                    onSaved: { record in
                        scanner.setScanMode(.lidar)
                        activeModal = .viewer(record)
                    }
                )
            } else {
                mainLiDARCameraView
            }

            if showModeMenu {
                Color.black.opacity(0.01)
                    .edgesIgnoringSafeArea(.all)
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.15)) {
                            showModeMenu = false
                        }
                    }

                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        scanModePopupMenu
                            .padding(.trailing, 18)
                            .padding(.bottom, 108)
                    }
                }
            }

            if isSavingScan {
                Color.black.opacity(0.55).edgesIgnoringSafeArea(.all)
                ProgressView("Đang xử lý & lưu bản quét...")
                    .padding(20)
                    .background(Color(UIColor.secondarySystemBackground))
                    .cornerRadius(14)
            }

            if let toast = statusToast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.84))
                        .cornerRadius(20)
                        .padding(.bottom, 120)
                }
            }
        }
        .fullScreenCover(item: $activeModal, onDismiss: {
            handleModalDismiss()
        }) { modal in
            switch modal {
            case .library:
                ScansLibraryView(
                    storage: storage,
                    scanner: scanner,
                    onSelectScan: { rec in
                        activeModal = .viewer(rec)
                    },
                    onOpenSettings: {
                        activeModal = .settings
                    },
                    onOpenPCLiveSetup: {
                        scanner.setScanMode(.livestreamPC)
                        activeModal = .settings
                    },
                    onClose: {
                        activeModal = nil
                    }
                )
            case .viewer(let rec):
                ScanResultViewer(
                    record: rec,
                    storage: storage,
                    scanner: scanner,
                    onClose: {
                        activeModal = .library
                    }
                )
            case .settings:
                ScannerSettingsSheet(
                    scanner: scanner,
                    serverIP: $serverIP,
                    serverPort: $serverPort,
                    onOpenQR: {
                        pendingQRTransition = true
                        activeModal = nil
                    },
                    onClose: {
                        activeModal = nil
                    }
                )
            case .qrScanner:
                QRScannerView(
                    onCodeScanned: { target in
                        serverIP = target.host
                        serverPort = Int(target.port)
                        pendingAutoConnectTarget = target
                        activeModal = nil
                    },
                    onCancel: {
                        activeModal = nil
                    }
                )
            }
        }
        .alert(scanner.scanMode.displayName, isPresented: $showHelpAlert) {
            Button("Đóng", role: .cancel) {}
        } message: {
            Text(scanner.scanMode.helpDescription)
        }
        .onAppear {
            if storage.hasCrashCheckpoint() {
                showRecoveryAlert = true
            }
        }
        .alert("Khôi phục bản quét chưa lưu", isPresented: $showRecoveryAlert) {
            Button("Khôi phục") {
                storage.recoverCrashCheckpoint { rec in
                    if let rec = rec {
                        activeModal = .viewer(rec)
                    }
                }
            }
            Button("Bỏ qua", role: .destructive) {
                storage.clearCrashCheckpoint()
            }
        } message: {
            Text("Phát hiện dữ liệu quét LiDAR được lưu tự động trước khi ứng dụng đóng đột ngột. Bạn có muốn khôi phục lại không?")
        }
    }

    // MARK: - Main AR / LiDAR Camera View (Screenshots 6-10)

    private var mainLiDARCameraView: some View {
        ZStack {
            ARViewContainer(manager: scanner)
                .cornerRadius(isExpandedView ? 0 : 14)
                .padding(.vertical, isExpandedView ? 0 : 90)
                .edgesIgnoringSafeArea(.all)

            // Khung ngắm vùng quét hiện vật gần (Camera sau, loại bỏ vật thể xa/rìa)
            if scanner.scanMode == .trueDepth {
                VStack(spacing: 8) {
                    Spacer()
                    RoundedRectangle(cornerRadius: 18)
                        .strokeBorder(
                            scanner.isRecording ? Color.orange : Color.white.opacity(0.65),
                            style: StrokeStyle(lineWidth: 1.5, dash: [8, 6])
                        )
                        .frame(width: 240, height: 240)
                        .allowsHitTesting(false)

                    Text("Vùng quét hiện vật • Phạm vi ≤ \(String(format: "%.2fm", scanner.scanConfig.artifactMaxRangeMeters))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.60))
                        .cornerRadius(10)
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                // Top Bar
                HStack(spacing: 12) {
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isExpandedView.toggle()
                        }
                    }) {
                        Image(systemName: isExpandedView
                              ? "arrow.down.right.and.arrow.up.left"
                              : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.black.opacity(0.35))
                            .clipShape(Circle())
                    }

                    if scanner.scanMode == .lidarAdvanced || scanner.scanMode == .pointCloud || scanner.scanMode == .livestreamPC || scanner.scanMode == .trueDepth {
                        Button(action: {
                            withAnimation(.spring(response: 0.25)) {
                                showQuickTunePanel.toggle()
                            }
                        }) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(showQuickTunePanel ? .yellow : .white)
                                .frame(width: 40, height: 40)
                                .background(Color.black.opacity(0.45))
                                .clipShape(Circle())
                        }
                    }

                    Spacer()

                    // Livestream PC Pill + 1-Tap QR Button
                    HStack(spacing: 6) {
                        Button(action: { activeModal = .settings }) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(scanner.isConnectedToLaptop ? Color.green : Color.orange)
                                    .frame(width: 7, height: 7)
                                Text(scanner.isConnectedToLaptop ? "PC :\(validServerPort)" : "PC OFFLINE")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundColor(.white)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.black.opacity(0.62))
                            .cornerRadius(16)
                        }

                        Button(action: {
                            scanner.pauseForQR()
                            activeModal = .qrScanner
                        }) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.cyan)
                                .frame(width: 36, height: 36)
                                .background(Color.black.opacity(0.62))
                                .clipShape(Circle())
                        }
                    }

                    Spacer()

                    Button(action: { showHelpAlert = true }) {
                        Image(systemName: "questionmark")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.black.opacity(0.35))
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 52)

                if let warning = scanner.trackingWarning {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.yellow)
                        Text(warning)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.red.opacity(0.85))
                    .cornerRadius(12)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                }

                // Quick Tune Panel (Confidence, Resolution, Range, Stream PC)
                if showQuickTunePanel {
                    quickTuneOverlay
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                }

                // Live Recording Stats
                if scanner.isRecording {
                    HStack(spacing: 10) {
                        Circle().fill(Color.red).frame(width: 8, height: 8)
                        if scanner.scanMode == .pointCloud || scanner.scanMode == .livestreamPC || scanner.scanMode == .trueDepth {
                            let ptsText = scanner.rawPointCount >= 1000
                                ? "\(scanner.rawPointCount / 1000)k pts"
                                : "\(scanner.rawPointCount) pts"
                            Text(ptsText)
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                        } else {
                            Text("\(scanner.vertexCount / 1000)k verts")
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                        }
                        if scanner.isLiveStreaming {
                            Text("• LIVE PC (\(scanner.sentChunkCount) pkts)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(.cyan)
                        }
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.65))
                    .cornerRadius(14)
                    .padding(.top, 10)
                }

                Spacer()

                // Bottom Bar matching Screenshots 6-10
                HStack {
                    Button(action: {
                        showModeMenu = false
                        activeModal = .library
                    }) {
                        Text("SCANS")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 11)
                            .background(Color(red: 0.0, green: 0.48, blue: 1.0))
                            .cornerRadius(22)
                    }
                    .disabled(scanner.isRecording)
                    .opacity(scanner.isRecording ? 0.5 : 1.0)

                    Spacer()

                    Button(action: handleRecordTap) {
                        ZStack {
                            Circle()
                                .stroke(Color.white, lineWidth: 4)
                                .frame(width: 72, height: 72)

                            if scanner.isRecording {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.red)
                                    .frame(width: 28, height: 28)
                            } else {
                                Circle()
                                    .fill(Color(red: 1.0, green: 0.16, blue: 0.22))
                                    .frame(width: 58, height: 58)
                            }
                        }
                    }

                    Spacer()

                    Button(action: {
                        withAnimation(.spring(response: 0.25)) {
                            showModeMenu.toggle()
                        }
                    }) {
                        HStack(spacing: 5) {
                            if scanner.scanMode == .lidar || scanner.scanMode == .lidarAdvanced {
                                Image(systemName: "arrowtriangle.up.fill")
                                    .font(.system(size: 7))
                            }
                            Text(scanner.scanMode.pillTitle)
                                .font(.system(size: 13, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(Color(white: 0.35, opacity: 0.85))
                        .cornerRadius(22)
                    }
                    .disabled(scanner.isRecording)
                    .opacity(scanner.isRecording ? 0.5 : 1.0)
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 32)
            }
        }
    }

    // MARK: - Scan Mode Popup Menu (Screenshots 7 & 8)

    private var scanModePopupMenu: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Scan Mode")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Color(white: 0.72))
                Spacer()
                Button("Help") {
                    showModeMenu = false
                    showHelpAlert = true
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Color(red: 0.10, green: 0.56, blue: 1.0))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().background(Color.white.opacity(0.15))

            ForEach(ScanMode.allCases) { mode in
                let isSelected = (scanner.scanMode == mode)
                Button(action: {
                    scanner.setScanMode(mode)
                    withAnimation(.easeOut(duration: 0.15)) {
                        showModeMenu = false
                    }
                    if mode == .lidarAdvanced || mode == .pointCloud || mode == .livestreamPC || mode == .trueDepth {
                        showQuickTunePanel = true
                    } else {
                        showQuickTunePanel = false
                    }
                }) {
                    HStack(spacing: 12) {
                        Image(systemName: mode.iconName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(isSelected ? .white : mode.iconColor)
                            .frame(width: 24)

                        Text(mode.displayName)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(.white)

                        Spacer()

                        if mode == .livestreamPC {
                            Text("PC")
                                .font(.system(size: 10, weight: .black, design: .monospaced))
                                .foregroundColor(.black)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.cyan)
                                .cornerRadius(4)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(isSelected ? Color(red: 0.04, green: 0.52, blue: 1.0) : Color.clear)
                }

                if mode != ScanMode.allCases.last {
                    Divider().background(Color.white.opacity(0.12))
                }
            }
        }
        .frame(width: 246)
        .background(Color(white: 0.18, opacity: 0.96))
        .cornerRadius(14)
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }

    // MARK: - Quick Tune Overlay (Confidence, Resolution, Range)

    private var quickTuneOverlay: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Confidence")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 68, alignment: .leading)
                HStack(spacing: 6) {
                    ForEach(ScanConfidence.allCases) { c in
                        let selected = scanner.scanConfig.confidence == c
                        Button(action: { scanner.scanConfig.confidence = c }) {
                            Text(c.label)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .foregroundColor(selected ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(selected ? Color.white : Color.white.opacity(0.14))
                                .cornerRadius(8)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Text("Resolution")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 68, alignment: .leading)
                HStack(spacing: 5) {
                    ForEach(ScanResolution.allCases) { r in
                        let selected = scanner.scanConfig.resolution == r
                        Button(action: { scanner.scanConfig.resolution = r }) {
                            Text(r.label)
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .foregroundColor(selected ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(selected ? Color.white : Color.white.opacity(0.14))
                                .cornerRadius(8)
                        }
                    }
                }
            }

            if scanner.scanMode == .trueDepth {
                HStack {
                    Text("Gần \(String(format: "%.2fm", scanner.scanConfig.artifactMaxRangeMeters))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.orange)
                        .frame(width: 68, alignment: .leading)
                    Slider(value: $scanner.scanConfig.artifactMaxRangeMeters, in: 0.25...1.50, step: 0.05)
                        .accentColor(.orange)
                    Button(action: { scanner.toggleTorch() }) {
                        Image(systemName: scanner.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(scanner.isTorchOn ? .yellow : .white)
                            .frame(width: 32, height: 28)
                            .background(Color.white.opacity(0.16))
                            .cornerRadius(8)
                    }
                }
            } else {
                HStack {
                    Text("Range \(String(format: "%.1fm", scanner.scanConfig.maxRangeMeters))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.9))
                        .frame(width: 68, alignment: .leading)
                    Slider(value: $scanner.scanConfig.maxRangeMeters, in: 0.5...5.0, step: 0.5)
                        .accentColor(.cyan)
                }
            }

            Toggle(isOn: $scanner.scanConfig.streamToPCWhileScanning) {
                Text("Truyền trực tiếp sang PC")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.cyan)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .tint(.cyan)
        }
        .padding(12)
        .background(Color.black.opacity(0.78))
        .cornerRadius(12)
        .colorScheme(.dark)
    }

    // MARK: - Actions

    private func handleRecordTap() {
        if scanner.isRecording {
            isSavingScan = true
            scanner.stopRecordingAndSave(storage: storage) { record in
                isSavingScan = false
                if let rec = record {
                    activeModal = .viewer(rec)
                } else {
                    showToast("Chưa thu được điểm 3D nào, hãy quét chậm hơn")
                }
            }
        } else {
            scanner.startRecording(serverIP: serverIP, port: validServerPort)
        }
    }

    private func handleModalDismiss() {
        if pendingQRTransition {
            pendingQRTransition = false
            scanner.pauseForQR()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                activeModal = .qrScanner
            }
            return
        }

        if let target = pendingAutoConnectTarget {
            pendingAutoConnectTarget = nil
            scanner.resumeAfterQR()
            scanner.setScanMode(.livestreamPC)
            scanner.scanConfig.streamToPCWhileScanning = true
            scanner.isRecording = true
            scanner.connectAndStartStream(serverIP: target.host, port: target.port)
            showToast("Đã kết nối & đang truyền 3D sang PC \(target.host):\(target.port)")
            return
        }

        if !scanner.isScanning && scanner.scanMode != .roomPlan && scanner.scanMode != .photos {
            scanner.resumeAfterQR()
        }
    }

    private func showToast(_ msg: String) {
        statusToast = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            if statusToast == msg { statusToast = nil }
        }
    }
}

// MARK: - Settings & PC Livestream Setup Sheet

struct ScannerSettingsSheet: View {
    @ObservedObject var scanner: ARScannerManager
    @Binding var serverIP: String
    @Binding var serverPort: Int
    var onOpenQR: () -> Void
    var onClose: () -> Void

    @State private var testResult: String? = nil

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Livestream Scan 3D (Kết nối Máy tính PC)")) {
                    HStack {
                        Text("IP Máy tính")
                        Spacer()
                        TextField("192.168.137.1", text: $serverIP)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                    }
                    HStack {
                        Text("Cổng TCP (HUE1)")
                        Spacer()
                        TextField("18080", value: $serverPort, formatter: NumberFormatter())
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }
                    Button(action: onOpenQR) {
                        Label("Quét mã QR từ lidar_mesh_studio", systemImage: "qrcode.viewfinder")
                            .foregroundColor(.blue)
                    }
                    Button(action: {
                        let p = UInt16((1...65535).contains(serverPort) ? serverPort : 18080)
                        scanner.testConnection(serverIP: serverIP, port: p) { _, msg in
                            testResult = msg
                        }
                    }) {
                        Label("Kiểm tra kết nối TCP", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    if let res = testResult {
                        Text(res).font(.caption).foregroundColor(.secondary)
                    }
                    Toggle("Tự động Livestream PC khi quét", isOn: $scanner.scanConfig.streamToPCWhileScanning)
                }

                Section(header: Text("Tùy chỉnh LiDAR & Point Cloud")) {
                    Picker("Confidence", selection: $scanner.scanConfig.confidence) {
                        ForEach(ScanConfidence.allCases) { c in
                            Text(c.label).tag(c)
                        }
                    }
                    Picker("Resolution", selection: $scanner.scanConfig.resolution) {
                        ForEach(ScanResolution.allCases) { r in
                            Text(r.label).tag(r)
                        }
                    }
                    VStack(alignment: .leading) {
                        Text("Max Range: \(String(format: "%.1f m", scanner.scanConfig.maxRangeMeters))")
                        Slider(value: $scanner.scanConfig.maxRangeMeters, in: 0.5...5.0, step: 0.5)
                    }
                    Toggle("Làm mượt lưới (Smoothing)", isOn: $scanner.scanConfig.enableSmoothing)
                }

                Section(header: Text("Định dạng xuất miễn phí")) {
                    Text("PLY, OBJ, STL, USDZ, GLB, LAS, E57, XYZ")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Cài đặt Scanner")
            .navigationBarItems(trailing: Button("Xong") { onClose() })
        }
    }
}

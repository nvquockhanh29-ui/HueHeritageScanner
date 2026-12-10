import SwiftUI
import SceneKit
import QuickLook
import UIKit
import simd

struct ScanResultViewer: View {
    @State var record: ScanRecord
    @ObservedObject var storage: ScanStorageManager
    @ObservedObject var scanner: ARScannerManager
    @AppStorage("serverIP") private var serverIP: String = "192.168.137.1"
    @AppStorage("serverPort") private var serverPort: Int = 18080

    var onClose: () -> Void

    @State private var geometry: LoadedScanGeometry? = nil
    @State private var isLoading = true
    @State private var isWalkthroughMode = false
    @State private var isMeasureMode = false
    @State private var measuredPoints: [SIMD3<Float>] = []
    @State private var measuredDistanceText: String? = nil

    @State private var showAdjustSheet = false
    @State private var showShareSheet = false
    @State private var showMoreSheet = false
    @State private var showProcessSheet = false
    @State private var showRenameAlert = false
    @State private var renameText = ""
    @State private var showHelpAlert = false

    @State private var pointSize: CGFloat = 3.5
    @State private var showWireframe = false
    @State private var darkBackground = false

    @State private var statusToast: String? = nil
    @State private var quickLookURL: URL? = nil
    @State private var shareFileURL: URL? = nil

    // Walkthrough joystick state (-1...1)
    @State private var moveStick: CGSize = .zero
    @State private var lookStick: CGSize = .zero

    var body: some View {
        ZStack {
            (darkBackground ? Color(white: 0.10) : Color(red: 0.87, green: 0.87, blue: 0.89))
                .edgesIgnoringSafeArea(.all)

            if isLoading {
                ProgressView("Đang nạp mô hình 3D...")
            } else if let geom = geometry, !geom.positions.isEmpty {
                ScanSceneKitView(
                    geometry: geom,
                    pointSize: pointSize,
                    showWireframe: showWireframe,
                    darkBackground: darkBackground,
                    isWalkthroughMode: isWalkthroughMode,
                    isMeasureMode: isMeasureMode,
                    measuredPoints: $measuredPoints,
                    moveStick: $moveStick,
                    lookStick: $lookStick,
                    onMeasureUpdate: { dist in
                        if let d = dist {
                            measuredDistanceText = d >= 1.0
                                ? String(format: "%.2f m", d)
                                : String(format: "%.1f cm", d * 100.0)
                        } else {
                            measuredDistanceText = nil
                        }
                    }
                )
                .edgesIgnoringSafeArea(.all)
            } else if let geom = geometry, !geom.photoURLs.isEmpty {
                photoGalleryFallback(urls: geom.photoURLs)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 44))
                        .foregroundColor(.gray)
                    Text("Không có dữ liệu hình học 3D")
                        .foregroundColor(.secondary)
                }
            }

            if isWalkthroughMode {
                walkthroughOverlay
            } else {
                standardViewerOverlay
            }

            if let toast = statusToast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.82))
                        .cornerRadius(20)
                        .padding(.bottom, 100)
                }
            }
        }
        .onAppear { loadModel() }
        .sheet(item: Binding(
            get: { shareFileURL.map { IdentifiableURL(url: $0) } },
            set: { if $0 == nil { shareFileURL = nil } }
        )) { item in
            ActivityShareSheet(activityItems: [item.url])
        }
        .sheet(item: Binding(
            get: { quickLookURL.map { IdentifiableURL(url: $0) } },
            set: { if $0 == nil { quickLookURL = nil } }
        )) { item in
            ARQuickLookPreview(url: item.url)
        }
        .confirmationDialog("Xuất & Chia sẻ (Miễn phí 8 định dạng)", isPresented: $showShareSheet, titleVisibility: .visible) {
            ForEach(ExportFormat.allCases) { fmt in
                Button("\(fmt.rawValue) — \(fmt.subtitle)") {
                    exportAndShare(format: fmt)
                }
            }
            Button("Hủy", role: .cancel) {}
        }
        .confirmationDialog("Tùy chọn mô hình", isPresented: $showMoreSheet, titleVisibility: .visible) {
            Button("Gửi sang Máy tính (PC :\(serverPort))") {
                sendToPC()
            }
            Button("Đổi tên Scan") {
                renameText = record.title
                showRenameAlert = true
            }
            Button("Xóa Scan", role: .destructive) {
                storage.deleteScans(ids: [record.id])
                onClose()
            }
            Button("Hủy", role: .cancel) {}
        }
        .confirmationDialog("Xử lý hậu kỳ (Process)", isPresented: $showProcessSheet, titleVisibility: .visible) {
            Button("Lọc nhiễu & Làm mượt nhẹ") {
                applyLightSmoothing()
            }
            Button("Giảm mật độ điểm (Decimate 50%)") {
                applyDecimation()
            }
            Button("Đẩy sang PC để dựng Mesh HBIM") {
                sendToPC()
            }
            Button("Hủy", role: .cancel) {}
        }
        .sheet(isPresented: $showAdjustSheet) {
            adjustSheetView
        }
        .alert("Đổi tên Scan", isPresented: $showRenameAlert) {
            TextField("Tên mô hình", text: $renameText)
            Button("Lưu") {
                storage.renameScan(id: record.id, newTitle: renameText)
                record.title = renameText
            }
            Button("Hủy", role: .cancel) {}
        }
        .alert("Hướng dẫn xem 3D", isPresented: $showHelpAlert) {
            Button("Đóng", role: .cancel) {}
        } message: {
            Text("• 1 ngón xoay, 2 ngón phóng to/thu nhỏ hoặc trượt.\n• Nhấn nút Người đi bộ để bật chế độ đi dạo 2 cần gạt.\n• Nhấn Measure (Vàng) rồi chạm 2 điểm trên mô hình để đo khoảng cách.\n• Nhấn Share (Xanh) để xuất miễn phí PLY, OBJ, STL, USDZ, GLB, LAS, E57, XYZ.")
        }
    }

    // MARK: - Overlays

    private var standardViewerOverlay: some View {
        VStack(spacing: 0) {
            // Top bar matching Screenshot 1
            HStack {
                Button(action: onClose) {
                    Circle()
                        .fill(Color.white.opacity(0.92))
                        .frame(width: 42, height: 42)
                        .overlay(Image(systemName: "chevron.left").font(.system(size: 18, weight: .semibold)).foregroundColor(.black))
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                }

                Spacer()

                Button(action: {
                    renameText = record.title
                    showRenameAlert = true
                }) {
                    HStack(spacing: 5) {
                        Image(systemName: "pencil")
                            .font(.system(size: 14, weight: .semibold))
                        Text(record.title)
                            .font(.system(size: 20, weight: .bold))
                            .lineLimit(1)
                    }
                    .foregroundColor(darkBackground ? .white : .black)
                }

                Spacer()

                Button(action: onClose) {
                    Text("Close")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.92))
                        .cornerRadius(21)
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 54)

            // Stats & Badge
            VStack(spacing: 6) {
                Text(record.formattedStatsHeader)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundColor(darkBackground ? .white.opacity(0.8) : Color(white: 0.35))

                Text(record.scanMode == .roomPlan ? "RoomPlan Beta" : record.badgeType.rawValue)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    .background(record.badgeType.color)
                    .cornerRadius(12)
            }
            .padding(.top, 6)

            // Side floating buttons
            HStack(alignment: .top) {
                Button(action: { showAdjustSheet = true }) {
                    Circle()
                        .fill(Color.white.opacity(0.92))
                        .frame(width: 44, height: 44)
                        .overlay(Image(systemName: "slider.horizontal.3").font(.system(size: 17)).foregroundColor(.black))
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                }

                Spacer()

                VStack(spacing: 12) {
                    Button(action: openARQuickLook) {
                        Circle()
                            .fill(Color.white.opacity(0.92))
                            .frame(width: 44, height: 44)
                            .overlay(Text("AR").font(.system(size: 14, weight: .bold)).foregroundColor(.black))
                            .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                    }

                    Button(action: {
                        isMeasureMode = false
                        isWalkthroughMode = true
                    }) {
                        Circle()
                            .fill(Color.white.opacity(0.92))
                            .frame(width: 44, height: 44)
                            .overlay(Image(systemName: "figure.walk").font(.system(size: 18)).foregroundColor(.black))
                            .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                    }

                    Button(action: { showHelpAlert = true }) {
                        Image(systemName: "questionmark")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundColor(darkBackground ? .white : .black)
                            .frame(width: 44, height: 36)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)

            Spacer()

            if isMeasureMode {
                HStack(spacing: 10) {
                    Image(systemName: "ruler")
                    Text(measuredDistanceText ?? "Chạm 2 điểm trên mô hình để đo")
                        .font(.system(size: 13, weight: .bold))
                    if !measuredPoints.isEmpty {
                        Button("Xóa") {
                            measuredPoints.removeAll()
                            measuredDistanceText = nil
                        }
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.yellow)
                    }
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.75))
                .cornerRadius(16)
                .padding(.bottom, 10)
            }

            // Bottom 4-pill bar matching Screenshot 1
            HStack(spacing: 10) {
                Button(action: { showMoreSheet = true }) {
                    Text("More")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.white.opacity(0.95))
                        .cornerRadius(22)
                        .shadow(color: .black.opacity(0.10), radius: 4, y: 2)
                }

                Button(action: { showProcessSheet = true }) {
                    Text("Process")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.white.opacity(0.95))
                        .cornerRadius(22)
                        .shadow(color: .black.opacity(0.10), radius: 4, y: 2)
                }

                Button(action: {
                    isMeasureMode.toggle()
                    if !isMeasureMode {
                        measuredPoints.removeAll()
                        measuredDistanceText = nil
                    }
                }) {
                    Text("Measure")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(isMeasureMode ? Color.orange : Color(red: 1.0, green: 0.84, blue: 0.04))
                        .cornerRadius(22)
                        .shadow(color: .black.opacity(0.10), radius: 4, y: 2)
                }

                Button(action: { showShareSheet = true }) {
                    Text("Share")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color(red: 0.0, green: 0.48, blue: 1.0))
                        .cornerRadius(22)
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
        }
    }

    private var walkthroughOverlay: some View {
        VStack {
            HStack {
                Button(action: { isWalkthroughMode = false }) {
                    Circle()
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 44, height: 44)
                        .overlay(Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundColor(.gray))
                }
                Spacer()
                Button(action: { showHelpAlert = true }) {
                    Circle()
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 44, height: 44)
                        .overlay(Image(systemName: "questionmark").font(.system(size: 17, weight: .semibold)).foregroundColor(.gray))
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 54)

            Spacer()

            // Dual Virtual Joysticks matching Screenshot 11
            HStack {
                VirtualJoystick(offset: $moveStick, knobColor: .white)
                Spacer()
                VirtualJoystick(offset: $lookStick, knobColor: .red)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 34)
        }
    }

    private var adjustSheetView: some View {
        NavigationView {
            Form {
                Section(header: Text("Hiển thị 3D")) {
                    VStack(alignment: .leading) {
                        Text("Kích thước điểm (Point Size): \(String(format: "%.1f", pointSize))")
                        Slider(value: $pointSize, in: 1.5...10.0, step: 0.5)
                    }
                    Toggle("Hiển thị lưới (Wireframe)", isOn: $showWireframe)
                    Toggle("Nền tối (Dark Viewport)", isOn: $darkBackground)
                }
            }
            .navigationTitle("Tùy chỉnh hiển thị")
            .navigationBarItems(trailing: Button("Xong") { showAdjustSheet = false })
        }
    }

    private func photoGalleryFallback(urls: [URL]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110))], spacing: 8) {
                ForEach(urls, id: \.self) { url in
                    if let img = UIImage(contentsOfFile: url.path) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                            .frame(height: 110)
                            .clipped()
                            .cornerRadius(8)
                    }
                }
            }
            .padding(.top, 140)
            .padding(.horizontal, 16)
        }
    }

    // MARK: - Actions

    private func loadModel() {
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = storage.loadGeometry(for: record)
            DispatchQueue.main.async {
                self.geometry = loaded
                self.isLoading = false
            }
        }
    }

    private func exportAndShare(format: ExportFormat) {
        guard let geom = geometry else {
            showToast("Không có dữ liệu để xuất")
            return
        }
        showToast("Đang xuất \(format.rawValue)...")
        DispatchQueue.global(qos: .userInitiated).async {
            let url = ScanExporter.export(record: record, geometry: geom, format: format)
            DispatchQueue.main.async {
                if let url = url {
                    self.statusToast = nil
                    self.shareFileURL = url
                } else {
                    showToast("Lỗi xuất định dạng \(format.rawValue)")
                }
            }
        }
    }

    private func openARQuickLook() {
        if let existing = geometry?.usdzURL {
            quickLookURL = existing
            return
        }
        guard let geom = geometry else { return }
        showToast("Đang chuẩn bị AR USDZ...")
        DispatchQueue.global(qos: .userInitiated).async {
            let url = ScanExporter.export(record: record, geometry: geom, format: .usdz)
            DispatchQueue.main.async {
                self.statusToast = nil
                if let url = url {
                    self.quickLookURL = url
                } else {
                    showToast("Không thể tạo file AR USDZ")
                }
            }
        }
    }

    private func sendToPC() {
        guard let geom = geometry else { return }
        let port = UInt16((1...65535).contains(serverPort) ? serverPort : 18080)
        showToast("Đang gửi sang PC \(serverIP):\(port)...")
        scanner.sendSavedGeometryToPC(geometry: geom, serverIP: serverIP, port: port) { _, msg in
            showToast(msg)
        }
    }

    private func applyLightSmoothing() {
        guard var geom = geometry, geom.positions.count > 10 else { return }
        showToast("Đã làm mượt nhẹ bề mặt!")
        // Simple Laplacian-style local neighbor blend for vertices
        let count = geom.positions.count
        var smoothed = geom.positions
        if !geom.faces.isEmpty {
            var sums = [SIMD3<Float>](repeating: .zero, count: count)
            var counts = [Int](repeating: 0, count: count)
            let nF = geom.faces.count / 3
            for f in 0..<nF {
                let i0 = Int(geom.faces[f * 3])
                let i1 = Int(geom.faces[f * 3 + 1])
                let i2 = Int(geom.faces[f * 3 + 2])
                if i0 < count && i1 < count && i2 < count {
                    sums[i0] += geom.positions[i1] + geom.positions[i2]; counts[i0] += 2
                    sums[i1] += geom.positions[i0] + geom.positions[i2]; counts[i1] += 2
                    sums[i2] += geom.positions[i0] + geom.positions[i1]; counts[i2] += 2
                }
            }
            for i in 0..<count where counts[i] > 0 {
                let avg = sums[i] / Float(counts[i])
                smoothed[i] = geom.positions[i] * 0.65 + avg * 0.35
            }
            geom.positions = smoothed
            geometry = geom
        }
    }

    private func applyDecimation() {
        guard var geom = geometry, geom.faces.isEmpty, geom.positions.count > 100 else {
            showToast("Chỉ giảm mật độ cho Point Cloud thô")
            return
        }
        var newPos: [SIMD3<Float>] = []
        var newCol: [UInt8] = []
        for i in stride(from: 0, to: geom.positions.count, by: 2) {
            newPos.append(geom.positions[i])
            let c = i * 3
            if c + 2 < geom.colors.count {
                newCol.append(geom.colors[c]); newCol.append(geom.colors[c + 1]); newCol.append(geom.colors[c + 2])
            }
        }
        geom.positions = newPos
        geom.colors = newCol
        geometry = geom
        record.vertexCount = newPos.count
        showToast("Đã giảm còn \(newPos.count) điểm")
    }

    private func showToast(_ msg: String) {
        statusToast = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            if statusToast == msg { statusToast = nil }
        }
    }
}

// MARK: - Virtual Joystick (Screenshot 11)

private struct VirtualJoystick: View {
    @Binding var offset: CGSize
    var knobColor: Color
    private let radius: CGFloat = 52

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.28))
                .overlay(Circle().stroke(Color.white.opacity(0.55), lineWidth: 1.5))
                .frame(width: radius * 2, height: radius * 2)

            Circle()
                .fill(knobColor)
                .frame(width: 24, height: 24)
                .shadow(color: .black.opacity(0.25), radius: 3)
                .offset(x: offset.width * (radius - 16), y: offset.height * (radius - 16))
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { val in
                    let dx = val.translation.width / radius
                    let dy = val.translation.height / radius
                    let mag = sqrt(dx * dx + dy * dy)
                    if mag > 1.0 {
                        offset = CGSize(width: dx / mag, height: dy / mag)
                    } else {
                        offset = CGSize(width: dx, height: dy)
                    }
                }
                .onEnded { _ in
                    offset = .zero
                }
        )
    }
}

// MARK: - SceneKit 3D Viewport

private struct ScanSceneKitView: UIViewRepresentable {
    let geometry: LoadedScanGeometry
    let pointSize: CGFloat
    let showWireframe: Bool
    let darkBackground: Bool
    let isWalkthroughMode: Bool
    let isMeasureMode: Bool
    @Binding var measuredPoints: [SIMD3<Float>]
    @Binding var moveStick: CGSize
    @Binding var lookStick: CGSize
    var onMeasureUpdate: (Float?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.backgroundColor = darkBackground ? UIColor(white: 0.10, alpha: 1) : UIColor(red: 0.87, green: 0.87, blue: 0.89, alpha: 1)
        view.allowsCameraControl = !isWalkthroughMode
        view.autoenablesDefaultLighting = true

        let scene = SCNScene()
        let scnGeom = ScanExporter.buildSceneKitGeometry(geometry: geometry)
        let modelNode = SCNNode(geometry: scnGeom)
        modelNode.name = "scannedModel"
        scene.rootNode.addChildNode(modelNode)

        let (minB, maxB) = modelNode.boundingBox
        let center = SCNVector3(
            (minB.x + maxB.x) * 0.5,
            (minB.y + maxB.y) * 0.5,
            (minB.z + maxB.z) * 0.5
        )
        let span = max(maxB.x - minB.x, max(maxB.y - minB.y, maxB.z - minB.z))
        let camDist = max(1.5, Float(span) * 1.45)

        let camNode = SCNNode()
        camNode.camera = SCNCamera()
        camNode.camera?.zNear = 0.02
        camNode.camera?.zFar = 200.0
        camNode.position = SCNVector3(center.x, center.y + Float(span) * 0.25, center.z + camDist)
        camNode.look(at: center)
        scene.rootNode.addChildNode(camNode)
        view.pointOfView = camNode

        view.scene = scene
        context.coordinator.scnView = view
        context.coordinator.modelNode = modelNode
        context.coordinator.cameraNode = camNode
        context.coordinator.startWalkthroughLoop()

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)

        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.parent = self
        view.backgroundColor = darkBackground ? UIColor(white: 0.10, alpha: 1) : UIColor(red: 0.87, green: 0.87, blue: 0.89, alpha: 1)
        view.allowsCameraControl = !isWalkthroughMode
        view.debugOptions = showWireframe ? [.showWireframe] : []
        if let elem = context.coordinator.modelNode?.geometry?.elements.first, elem.primitiveType == .point {
            elem.pointSize = pointSize
        }
        context.coordinator.syncMeasurementNodes(points: measuredPoints)
    }

    final class Coordinator: NSObject {
        var parent: ScanSceneKitView
        weak var scnView: SCNView?
        weak var modelNode: SCNNode?
        weak var cameraNode: SCNNode?
        private var measureGroup = SCNNode()
        private var timer: Timer?

        init(_ parent: ScanSceneKitView) {
            self.parent = parent
        }

        deinit {
            timer?.invalidate()
        }

        func startWalkthroughLoop() {
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                guard let self = self, self.parent.isWalkthroughMode, let cam = self.cameraNode else { return }
                let mx = Float(self.parent.moveStick.width)
                let my = Float(self.parent.moveStick.height)
                let lx = Float(self.parent.lookStick.width)
                let ly = Float(self.parent.lookStick.height)

                if abs(lx) > 0.04 || abs(ly) > 0.04 {
                    cam.eulerAngles.y -= lx * 0.045
                    cam.eulerAngles.x = max(-1.2, min(1.2, cam.eulerAngles.x - ly * 0.035))
                }
                if abs(mx) > 0.04 || abs(my) > 0.04 {
                    let yaw = cam.eulerAngles.y
                    let forward = SIMD3<Float>(-sin(yaw), 0, -cos(yaw))
                    let right = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
                    let delta = (forward * (-my) + right * mx) * 0.08
                    cam.position.x += delta.x
                    cam.position.z += delta.z
                }
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard parent.isMeasureMode, let view = scnView else { return }
            let loc = gesture.location(in: view)
            let hits = view.hitTest(loc, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue])
            guard let hit = hits.first else { return }
            let pt = SIMD3<Float>(hit.worldCoordinates.x, hit.worldCoordinates.y, hit.worldCoordinates.z)

            DispatchQueue.main.async {
                if self.parent.measuredPoints.count >= 2 {
                    self.parent.measuredPoints = [pt]
                    self.parent.onMeasureUpdate(nil)
                } else {
                    self.parent.measuredPoints.append(pt)
                    if self.parent.measuredPoints.count == 2 {
                        let d = simd_distance(self.parent.measuredPoints[0], self.parent.measuredPoints[1])
                        self.parent.onMeasureUpdate(d)
                    }
                }
            }
        }

        func syncMeasurementNodes(points: [SIMD3<Float>]) {
            guard let scene = scnView?.scene else { return }
            if measureGroup.parent == nil {
                scene.rootNode.addChildNode(measureGroup)
            }
            measureGroup.childNodes.forEach { $0.removeFromParentNode() }
            for p in points {
                let sphere = SCNSphere(radius: 0.018)
                sphere.firstMaterial?.diffuse.contents = UIColor.systemYellow
                let node = SCNNode(geometry: sphere)
                node.position = SCNVector3(p.x, p.y, p.z)
                measureGroup.addChildNode(node)
            }
            if points.count == 2 {
                let p0 = points[0], p1 = points[1]
                let src = SCNGeometrySource(vertices: [SCNVector3(p0.x, p0.y, p0.z), SCNVector3(p1.x, p1.y, p1.z)])
                let idx: [Int32] = [0, 1]
                let elem = SCNGeometryElement(data: Data(bytes: idx, count: 8), primitiveType: .line, primitiveCount: 1, bytesPerIndex: 4)
                let line = SCNGeometry(sources: [src], elements: [elem])
                line.firstMaterial?.diffuse.contents = UIColor.cyan
                measureGroup.addChildNode(SCNNode(geometry: line))
            }
        }
    }
}

// MARK: - Helpers (Share Sheet & AR QuickLook)

private struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct ARQuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

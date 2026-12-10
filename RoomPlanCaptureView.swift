import SwiftUI
import UIKit
import simd

#if canImport(RoomPlan)
import RoomPlan

@available(iOS 16.0, *)
final class RoomPlanCoordinator: NSObject, RoomCaptureViewDelegate, ObservableObject {
    @Published var isCapturing = false
    @Published var capturedRoom: CapturedRoom?
    @Published var statusText = "Quét xung quanh phòng để dựng mặt bằng 3D"

    weak var roomCaptureView: RoomCaptureView?

    override init() {
        super.init()
    }

    required init?(coder: NSCoder) {
        super.init()
    }

    func encode(with coder: NSCoder) {}

    func startCapture() {
        let config = RoomCaptureSession.Configuration()
        roomCaptureView?.captureSession.run(configuration: config)
        isCapturing = true
        statusText = "Đang quét RoomPlan..."
    }

    func stopCapture() {
        roomCaptureView?.captureSession.stop()
        isCapturing = false
    }

    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool {
        return true
    }

    func captureView(didPresent processedResult: CapturedRoom, error: Error?) {
        DispatchQueue.main.async {
            self.capturedRoom = processedResult
            self.isCapturing = false
            self.statusText = "Đã xử lý xong RoomPlan"
        }
    }

    func exportAndSave(storage: ScanStorageManager, completion: @escaping (ScanRecord?) -> Void) {
        guard let room = capturedRoom else {
            completion(nil)
            return
        }

        let tempUSDZ = FileManager.default.temporaryDirectory
            .appendingPathComponent("room_\(UUID().uuidString).usdz")
        try? FileManager.default.removeItem(at: tempUSDZ)

        do {
            try room.export(to: tempUSDZ)
        } catch {
            completion(nil)
            return
        }

        // Tạo lưới hộp đại diện cho tường/cửa/vật thể để xem & xuất PLY/OBJ/STL/GLB/LAS/E57/XYZ
        var positions: [SIMD3<Float>] = []
        var colors: [UInt8] = []
        var faces: [UInt32] = []

        func appendBox(transform: simd_float4x4, dimensions: simd_float3, rgb: (UInt8, UInt8, UInt8)) {
            let hx = dimensions.x * 0.5
            let hy = dimensions.y * 0.5
            let hz = dimensions.z * 0.5
            let localVerts: [SIMD3<Float>] = [
                SIMD3(-hx, -hy, -hz), SIMD3(hx, -hy, -hz), SIMD3(hx, hy, -hz), SIMD3(-hx, hy, -hz),
                SIMD3(-hx, -hy,  hz), SIMD3(hx, -hy,  hz), SIMD3(hx, hy,  hz), SIMD3(-hx, hy,  hz)
            ]
            let baseIdx = UInt32(positions.count)
            for lv in localVerts {
                let w = simd_mul(transform, simd_float4(lv.x, lv.y, lv.z, 1.0))
                positions.append(SIMD3<Float>(w.x, w.y, w.z))
                colors.append(rgb.0); colors.append(rgb.1); colors.append(rgb.2)
            }
            let boxIndices: [UInt32] = [
                0,1,2, 0,2,3, 4,6,5, 4,7,6,
                0,4,5, 0,5,1, 2,6,7, 2,7,3,
                0,3,7, 0,7,4, 1,5,6, 1,6,2
            ]
            for idx in boxIndices { faces.append(baseIdx + idx) }
        }

        for wall in room.walls {
            appendBox(transform: wall.transform, dimensions: wall.dimensions, rgb: (225, 225, 225))
        }
        for door in room.doors {
            appendBox(transform: door.transform, dimensions: door.dimensions, rgb: (140, 220, 240))
        }
        for win in room.windows {
            appendBox(transform: win.transform, dimensions: win.dimensions, rgb: (120, 200, 255))
        }
        for obj in room.objects {
            appendBox(transform: obj.transform, dimensions: obj.dimensions, rgb: (200, 205, 212))
        }

        storage.saveGeometryScan(
            title: "Untitled Scan",
            scanMode: .roomPlan,
            badgeType: .roomPlan,
            positions: positions,
            colors: colors,
            normals: [],
            faces: faces,
            imageCount: max(1, room.walls.count + room.objects.count),
            thumbnail: nil,
            usdzSourceURL: tempUSDZ,
            completion: completion
        )
    }
}

@available(iOS 16.0, *)
struct RoomCaptureViewWrapper: UIViewRepresentable {
    @ObservedObject var coordinator: RoomPlanCoordinator

    func makeUIView(context: Context) -> RoomCaptureView {
        let view = RoomCaptureView(frame: .zero)
        view.delegate = coordinator
        coordinator.roomCaptureView = view
        return view
    }

    func updateUIView(_ uiView: RoomCaptureView, context: Context) {}
}
#endif

struct RoomPlanScreenView: View {
    @ObservedObject var storage: ScanStorageManager
    var onOpenScans: () -> Void
    var onOpenModeMenu: () -> Void
    var onSaved: (ScanRecord) -> Void

    #if canImport(RoomPlan)
    @StateObject private var coordinator = RoomPlanCoordinator()
    #endif
    @State private var isSaving = false

    var body: some View {
        ZStack {
            Color.black.edgesIgnoringSafeArea(.all)

            #if canImport(RoomPlan)
            if #available(iOS 16.0, *), RoomCaptureSession.isSupported {
                RoomCaptureViewWrapper(coordinator: coordinator)
                    .edgesIgnoringSafeArea(.all)
                    .onAppear {
                        coordinator.startCapture()
                    }
            } else {
                unsupportedView
            }
            #else
            unsupportedView
            #endif

            VStack {
                HStack {
                    Spacer()
                    Text("RoomPlan Beta")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color(red: 0.92, green: 0.36, blue: 0.38))
                        .cornerRadius(14)
                    Spacer()
                }
                .padding(.top, 56)

                Spacer()

                HStack(spacing: 24) {
                    Button(action: onOpenScans) {
                        Text("SCANS")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(Color(red: 0.0, green: 0.48, blue: 1.0))
                            .cornerRadius(20)
                    }

                    Button(action: handleShutter) {
                        ZStack {
                            Circle()
                                .stroke(Color.white, lineWidth: 4)
                                .frame(width: 70, height: 70)
                            #if canImport(RoomPlan)
                            if coordinator.isCapturing {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.red)
                                    .frame(width: 28, height: 28)
                            } else {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 56, height: 56)
                            }
                            #else
                            Circle().fill(Color.red).frame(width: 56, height: 56)
                            #endif
                        }
                    }

                    Button(action: onOpenModeMenu) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 8))
                            Text("ROOMPLAN")
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.65))
                        .cornerRadius(20)
                    }
                }
                .padding(.bottom, 34)
            }

            if isSaving {
                Color.black.opacity(0.55).edgesIgnoringSafeArea(.all)
                ProgressView("Đang lưu RoomPlan...")
                    .padding(20)
                    .background(Color(UIColor.secondarySystemBackground))
                    .cornerRadius(14)
            }
        }
    }

    private var unsupportedView: some View {
        VStack(spacing: 12) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 48))
                .foregroundColor(.green)
            Text("RoomPlan yêu cầu iPhone/iPad có LiDAR & iOS 16+")
                .font(.headline)
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
    }

    private func handleShutter() {
        #if canImport(RoomPlan)
        if coordinator.isCapturing {
            coordinator.stopCapture()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if coordinator.capturedRoom != nil {
                    isSaving = true
                    coordinator.exportAndSave(storage: storage) { rec in
                        isSaving = false
                        if let rec = rec {
                            onSaved(rec)
                        }
                    }
                }
            }
        } else {
            coordinator.startCapture()
        }
        #endif
    }
}

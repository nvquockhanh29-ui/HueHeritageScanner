import SwiftUI
import UIKit

struct ScansLibraryView: View {
    @ObservedObject var storage: ScanStorageManager
    @ObservedObject var scanner: ARScannerManager
    @AppStorage("serverIP") private var serverIP: String = "192.168.137.1"
    @AppStorage("serverPort") private var serverPort: Int = 18080

    var onSelectScan: (ScanRecord) -> Void
    var onOpenSettings: () -> Void
    var onOpenPCLiveSetup: () -> Void
    var onClose: () -> Void

    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var renamingRecord: ScanRecord? = nil
    @State private var renameText = ""
    @State private var toastMsg: String? = nil

    var body: some View {
        ZStack {
            Color.white.edgesIgnoringSafeArea(.all)

            VStack(spacing: 0) {
                // Top Header matching Screenshot 3
                HStack {
                    Button(action: {
                        if isSelecting {
                            selectedIDs.removeAll()
                        }
                        isSelecting.toggle()
                    }) {
                        Text(isSelecting ? "Done" : "Select")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Color.white)
                            .cornerRadius(20)
                            .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                    }

                    Spacer()

                    Text("Scans")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(.black)

                    Spacer()

                    Button(action: onClose) {
                        Text("Close")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Color.white)
                            .cornerRadius(20)
                            .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 54)
                .padding(.bottom, 12)

                if storage.scans.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "cube.box")
                            .font(.system(size: 52))
                            .foregroundColor(.gray.opacity(0.6))
                        Text("Chưa có bản quét nào")
                            .font(.headline)
                            .foregroundColor(.gray)
                        Text("Nhấn nút Đỏ ở màn hình chính để quét LiDAR, Point Cloud, RoomPlan hoặc Livestream PC.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                    }
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 18) {
                            ForEach(storage.scans) { rec in
                                scanRow(rec)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 96)
                    }
                }
            }

            // Floating bottom bar matching Screenshot 3
            VStack {
                Spacer()
                if isSelecting && !selectedIDs.isEmpty {
                    Button(action: {
                        storage.deleteScans(ids: selectedIDs)
                        selectedIDs.removeAll()
                        isSelecting = false
                    }) {
                        Text("Delete (\(selectedIDs.count))")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                            .background(Color.red)
                            .cornerRadius(24)
                            .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
                    }
                    .padding(.bottom, 28)
                } else {
                    HStack {
                        Button(action: onOpenSettings) {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 52, height: 52)
                                .overlay(Image(systemName: "gearshape").font(.system(size: 22)).foregroundColor(.black))
                                .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                        }

                        Spacer()

                        Button(action: onOpenPCLiveSetup) {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 52, height: 52)
                                .overlay(
                                    Image(systemName: scanner.isConnectedToLaptop ? "desktopcomputer" : "globe")
                                        .font(.system(size: 22))
                                        .foregroundColor(scanner.isConnectedToLaptop ? Color(red: 0.0, green: 0.48, blue: 1.0) : .black)
                                )
                                .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                        }

                        Spacer()

                        Button(action: {
                            if let first = storage.scans.first {
                                onSelectScan(first)
                            }
                        }) {
                            Capsule()
                                .fill(Color.white)
                                .frame(width: 68, height: 48)
                                .overlay(Text("AR").font(.system(size: 16, weight: .bold)).foregroundColor(.black))
                                .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.bottom, 24)
                }
            }

            if let msg = toastMsg {
                VStack {
                    Spacer()
                    Text(msg)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.85))
                        .cornerRadius(20)
                        .padding(.bottom, 90)
                }
            }
        }
        .alert("Đổi tên Scan", isPresented: Binding(
            get: { renamingRecord != nil },
            set: { if !$0 { renamingRecord = nil } }
        )) {
            TextField("Tên mô hình", text: $renameText)
            Button("Lưu") {
                if let rec = renamingRecord {
                    storage.renameScan(id: rec.id, newTitle: renameText)
                }
                renamingRecord = nil
            }
            Button("Hủy", role: .cancel) { renamingRecord = nil }
        }
    }

    @ViewBuilder
    private func scanRow(_ rec: ScanRecord) -> some View {
        HStack(alignment: .top, spacing: 14) {
            if isSelecting {
                Button(action: {
                    if selectedIDs.contains(rec.id) {
                        selectedIDs.remove(rec.id)
                    } else {
                        selectedIDs.insert(rec.id)
                    }
                }) {
                    Image(systemName: selectedIDs.contains(rec.id) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 24))
                        .foregroundColor(selectedIDs.contains(rec.id) ? .blue : .gray)
                        .padding(.top, 38)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                thumbnailView(for: rec)
                    .frame(width: 112, height: 112)
                    .cornerRadius(14)
                    .clipped()

                HStack(spacing: 8) {
                    Button(action: { storage.toggleFavorite(id: rec.id) }) {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.gray.opacity(0.35), lineWidth: 1)
                            .frame(width: 48, height: 34)
                            .overlay(
                                Image(systemName: rec.isFavorite ? "heart.fill" : "heart")
                                    .font(.system(size: 15))
                                    .foregroundColor(rec.isFavorite ? .red : .gray)
                            )
                    }

                    Menu {
                        Button("Mở xem 3D") { onSelectScan(rec) }
                        Button("Gửi sang PC (:\(serverPort))") { pushScanToPC(rec) }
                        Button("Đổi tên") {
                            renameText = rec.title
                            renamingRecord = rec
                        }
                        Button("Xóa", role: .destructive) {
                            storage.deleteScans(ids: [rec.id])
                        }
                    } label: {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.gray.opacity(0.35), lineWidth: 1)
                            .frame(width: 48, height: 34)
                            .overlay(
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 15))
                                    .foregroundColor(.gray)
                            )
                    }
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                Text(rec.title)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(.black)
                    .lineLimit(1)

                Text(ScanStorageManager.formatRelativeDate(rec.createdAt))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.gray)

                HStack(spacing: 8) {
                    Text(rec.formattedSize)
                    if rec.vertexCount > 0 && rec.badgeType == .textured {
                        Text(rec.formattedVertexCount)
                    }
                    Text("\(rec.imageCount) Images")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.gray)

                Text(rec.badgeType.rawValue)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(rec.badgeType.color)
                    .cornerRadius(6)
                    .padding(.top, 2)
            }
            .padding(.top, 2)

            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelecting {
                if selectedIDs.contains(rec.id) { selectedIDs.remove(rec.id) }
                else { selectedIDs.insert(rec.id) }
            } else {
                onSelectScan(rec)
            }
        }
    }

    @ViewBuilder
    private func thumbnailView(for rec: ScanRecord) -> some View {
        let thumbPath = storage.thumbnailURL(for: rec.id).path
        if let uiImg = UIImage(contentsOfFile: thumbPath) {
            Image(uiImage: uiImg)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                Color(white: 0.92)
                Image(systemName: rec.scanMode.iconName)
                    .font(.system(size: 32))
                    .foregroundColor(rec.scanMode.iconColor)
            }
        }
    }

    private func pushScanToPC(_ rec: ScanRecord) {
        let port = UInt16((1...65535).contains(serverPort) ? serverPort : 18080)
        toastMsg = "Đang gửi \(rec.title) sang PC..."
        DispatchQueue.global(qos: .userInitiated).async {
            guard let geom = storage.loadGeometry(for: rec) else {
                DispatchQueue.main.async { showToast("Không có dữ liệu 3D để gửi") }
                return
            }
            scanner.sendSavedGeometryToPC(geometry: geom, serverIP: serverIP, port: port) { _, msg in
                showToast(msg)
            }
        }
    }

    private func showToast(_ msg: String) {
        toastMsg = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if toastMsg == msg { toastMsg = nil }
        }
    }
}

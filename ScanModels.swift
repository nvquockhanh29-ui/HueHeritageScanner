import Foundation
import SwiftUI
import simd

enum ScanMode: String, CaseIterable, Codable, Identifiable {
    case lidar
    case lidarAdvanced
    case pointCloud
    case photos
    case trueDepth
    case roomPlan
    case livestreamPC

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lidar: return "LiDAR"
        case .lidarAdvanced: return "LiDAR Advanced"
        case .pointCloud: return "Point Cloud"
        case .photos: return "Photos"
        case .trueDepth: return "TrueDepth (Hiện vật)"
        case .roomPlan: return "RoomPlan"
        case .livestreamPC: return "Livestream PC"
        }
    }

    var pillTitle: String {
        switch self {
        case .lidar: return "NORMAL"
        case .lidarAdvanced: return "ADVANCED"
        case .pointCloud: return "POINTS"
        case .photos: return "PHOTOS"
        case .trueDepth: return "TRUEDEPTH"
        case .roomPlan: return "ROOMPLAN"
        case .livestreamPC: return "LIVE PC"
        }
    }

    var iconName: String {
        switch self {
        case .lidar: return "bolt.fill"
        case .lidarAdvanced: return "bolt"
        case .pointCloud: return "circle.hexagongrid.fill"
        case .photos: return "camera.fill"
        case .trueDepth: return "cube.fill"
        case .roomPlan: return "cube.transparent"
        case .livestreamPC: return "desktopcomputer"
        }
    }

    var iconColor: Color {
        switch self {
        case .lidar: return Color(red: 0.72, green: 0.25, blue: 0.95)
        case .lidarAdvanced: return Color(red: 0.20, green: 0.65, blue: 1.0)
        case .pointCloud: return Color(red: 0.15, green: 0.58, blue: 1.0)
        case .photos: return Color(red: 0.15, green: 0.80, blue: 0.85)
        case .trueDepth: return Color(red: 1.0, green: 0.62, blue: 0.15)
        case .roomPlan: return Color(red: 0.25, green: 0.82, blue: 0.42)
        case .livestreamPC: return Color(red: 0.0, green: 0.88, blue: 0.78)
        }
    }

    var helpDescription: String {
        switch self {
        case .lidar:
            return "Quét lưới 3D LiDAR tiêu chuẩn, cân bằng tốc độ và độ mượt cho cấu kiện và không gian di tích."
        case .lidarAdvanced:
            return "Tùy chỉnh sâu Confidence, Resolution và Range để tối ưu độ chính xác hình học cho HBIM."
        case .pointCloud:
            return "Thu nhận trực tiếp đám mây điểm LiDAR thô (Raw XYZRGB) không làm mượt bề mặt."
        case .photos:
            return "Chụp bộ ảnh chồng lấn (Auto Capture / Manual) phục vụ Photogrammetry tái tạo texture siêu nét."
        case .trueDepth:
            return "Chế độ camera sau chuyên quét hiện vật & vật thể nhỏ ở cự ly gần (0.12m – 0.65m). Tự động lấy nét độ phân giải cao nhất, lọc nền xa và xuất được cả mô hình 3D (OBJ, STL, USDZ, GLB) lẫn file điểm (PLY, LAS, E57, XYZ)."
        case .roomPlan:
            return "Quét mặt bằng kiến trúc (tường, cửa đi, cửa sổ, nội thất) bằng Apple RoomPlan."
        case .livestreamPC:
            return "Chế độ quét trực tiếp (Livestream Scan 3D): truyền dữ liệu LiDAR qua TCP (HUE1 :18080) để máy tính xử lý và dựng mô hình thời gian thực."
        }
    }
}

enum ScanConfidence: Int, CaseIterable, Codable, Identifiable {
    case low = 0
    case medium = 1
    case high = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Med"
        case .high: return "High"
        }
    }
}

enum ScanResolution: Int, CaseIterable, Codable, Identifiable {
    case ultra = 1
    case high = 2
    case medium = 4
    case low = 6

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .ultra: return "5mm"
        case .high: return "10mm"
        case .medium: return "15mm"
        case .low: return "25mm"
        }
    }
}

struct ScanConfig: Codable, Equatable {
    var confidence: ScanConfidence = .medium
    var resolution: ScanResolution = .high
    var maxRangeMeters: Float = 3.5
    var artifactMaxRangeMeters: Float = 0.65
    var enableSmoothing: Bool = true
    var streamToPCWhileScanning: Bool = false
}

enum ScanBadgeType: String, Codable {
    case pointCloud = "POINT CLOUD"
    case textured = "TEXTURED"
    case roomPlan = "ROOMPLAN"
    case photos = "PHOTOS"
    case livePC = "LIVE PC"

    var color: Color {
        switch self {
        case .pointCloud: return Color(red: 0.22, green: 0.78, blue: 0.42)
        case .textured: return Color(red: 0.08, green: 0.56, blue: 0.98)
        case .roomPlan: return Color(red: 0.92, green: 0.36, blue: 0.38)
        case .photos: return Color(red: 0.12, green: 0.72, blue: 0.76)
        case .livePC: return Color(red: 0.0, green: 0.74, blue: 0.85)
        }
    }
}

enum ExportFormat: String, CaseIterable, Identifiable {
    case ply = "PLY"
    case obj = "OBJ"
    case stl = "STL"
    case usdz = "USDZ"
    case glb = "GLB"
    case las = "LAS"
    case e57 = "E57"
    case xyz = "XYZ"

    var id: String { rawValue }

    var fileExtension: String {
        rawValue.lowercased()
    }

    var subtitle: String {
        switch self {
        case .ply: return "Stanford Polygon (Point Cloud & Mesh)"
        case .obj: return "Wavefront 3D Mesh + Vertex Colors"
        case .stl: return "Binary Stereolithography (3D Print)"
        case .usdz: return "Apple AR QuickLook / Scene"
        case .glb: return "Binary glTF 2.0 (Web / BIM)"
        case .las: return "ASPRS LiDAR Point Cloud (HBIM)"
        case .e57: return "ASTM E57 3D Imaging Standard"
        case .xyz: return "ASCII Raw X Y Z R G B"
        }
    }
}

struct ScanRecord: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var createdAt: Date
    var badgeType: ScanBadgeType
    var scanMode: ScanMode
    var vertexCount: Int
    var faceCount: Int
    var imageCount: Int
    var fileSizeBytes: Int64
    var isFavorite: Bool
    var hasPointCloud: Bool
    var hasMesh: Bool
    var hasUSDZ: Bool
    var hasPhotos: Bool

    var formattedSize: String {
        let mb = Double(fileSizeBytes) / (1024.0 * 1024.0)
        if mb >= 1.0 {
            return "\(Int(mb.rounded())) mb"
        }
        let kb = max(1, Int((Double(fileSizeBytes) / 1024.0).rounded()))
        return "\(kb) kb"
    }

    var formattedVertexCount: String {
        if vertexCount >= 1_000_000 {
            return String(format: "%.1fm Verts", Double(vertexCount) / 1_000_000.0)
        } else if vertexCount >= 1_000 {
            return "\(vertexCount / 1_000)k Verts"
        }
        return "\(vertexCount) Verts"
    }

    var formattedStatsHeader: String {
        let vText = vertexCount >= 1000 ? "\(vertexCount / 1000)k vertices" : "\(vertexCount) vertices"
        let fText = faceCount >= 1000 ? "\(faceCount / 1000)k faces" : "\(faceCount) faces"
        return faceCount > 0 ? "\(vText)  \(fText)" : vText
    }
}

struct LoadedScanGeometry {
    var positions: [SIMD3<Float>]
    var colors: [UInt8] // R, G, B per vertex (count == positions.count * 3)
    var normals: [SIMD3<Float>]
    var faces: [UInt32] // 3 indices per triangle
    var usdzURL: URL?
    var photoURLs: [URL]
    var rawPointPositions: [SIMD3<Float>] = []
    var rawPointColors: [UInt8] = []
}

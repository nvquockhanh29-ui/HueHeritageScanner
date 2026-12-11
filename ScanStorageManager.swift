import Foundation
import UIKit
import simd

final class ScanStorageManager: ObservableObject {
    static let shared = ScanStorageManager()

    @Published var scans: [ScanRecord] = []

    private let fileManager = FileManager.default
    private let ioQueue = DispatchQueue(label: "vn.hueheritage.scanStorage", qos: .userInitiated)

    private var scansRootURL: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Scans", isDirectory: true)
    }

    private var indexURL: URL {
        scansRootURL.appendingPathComponent("scans_index.json")
    }

    private init() {
        ensureRootDirectory()
        loadIndex()
    }

    private func ensureRootDirectory() {
        if !fileManager.fileExists(atPath: scansRootURL.path) {
            try? fileManager.createDirectory(at: scansRootURL, withIntermediateDirectories: true)
        }
    }

    func folderURL(for scanID: UUID) -> URL {
        scansRootURL.appendingPathComponent(scanID.uuidString, isDirectory: true)
    }

    private var autosaveDirURL: URL {
        scansRootURL.appendingPathComponent("_autosave", isDirectory: true)
    }

    private var autosavePLYURL: URL {
        autosaveDirURL.appendingPathComponent("checkpoint.ply")
    }

    private var autosaveMetaURL: URL {
        autosaveDirURL.appendingPathComponent("checkpoint_meta.json")
    }

    func hasCrashCheckpoint() -> Bool {
        fileManager.fileExists(atPath: autosavePLYURL.path)
    }

    func clearCrashCheckpoint() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            try? self.fileManager.removeItem(at: self.autosaveDirURL)
        }
    }

    func saveCrashCheckpoint(
        scanMode: ScanMode,
        positions: [SIMD3<Float>],
        colors: [UInt8],
        normals: [SIMD3<Float>] = [],
        faces: [UInt32] = []
    ) {
        guard !positions.isEmpty else { return }
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.ensureRootDirectory()
            try? self.fileManager.createDirectory(at: self.autosaveDirURL, withIntermediateDirectories: true)
            let plyData = Self.encodeBinaryPLY(positions: positions, colors: colors, normals: normals, faces: faces)
            try? plyData.write(to: self.autosavePLYURL, options: .atomic)
            let meta: [String: String] = ["scanMode": scanMode.rawValue]
            if let metaData = try? JSONSerialization.data(withJSONObject: meta) {
                try? metaData.write(to: self.autosaveMetaURL, options: .atomic)
            }
        }
    }

    func recoverCrashCheckpoint(completion: @escaping (ScanRecord?) -> Void) {
        ioQueue.async { [weak self] in
            guard let self = self,
                  let data = try? Data(contentsOf: self.autosavePLYURL),
                  let geom = Self.decodeBinaryPLY(data),
                  !geom.positions.isEmpty else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            var mode: ScanMode = .lidar
            if let mData = try? Data(contentsOf: self.autosaveMetaURL),
               let obj = try? JSONSerialization.jsonObject(with: mData) as? [String: String],
               let raw = obj["scanMode"],
               let parsed = ScanMode(rawValue: raw) {
                mode = parsed
            }
            let badge: ScanBadgeType = geom.faces.isEmpty ? .pointCloud : .textured
            try? self.fileManager.removeItem(at: self.autosaveDirURL)
            self.saveGeometryScan(
                title: "Recovered Scan",
                scanMode: mode,
                badgeType: badge,
                positions: geom.positions,
                colors: geom.colors,
                normals: geom.normals,
                faces: geom.faces,
                imageCount: max(1, geom.positions.count / 1500),
                thumbnail: nil,
                completion: completion
            )
        }
    }

    func thumbnailURL(for scanID: UUID) -> URL {
        folderURL(for: scanID).appendingPathComponent("thumbnail.jpg")
    }

    func plyURL(for scanID: UUID) -> URL {
        folderURL(for: scanID).appendingPathComponent("scan.ply")
    }

    func rawPointsPLYURL(for scanID: UUID) -> URL {
        folderURL(for: scanID).appendingPathComponent("raw_points.ply")
    }

    func usdzURL(for scanID: UUID) -> URL {
        folderURL(for: scanID).appendingPathComponent("scan.usdz")
    }

    func photosDirectoryURL(for scanID: UUID) -> URL {
        folderURL(for: scanID).appendingPathComponent("photos", isDirectory: true)
    }

    // MARK: - Index Persistence

    func loadIndex() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard let data = try? Data(contentsOf: self.indexURL) else {
                DispatchQueue.main.async { self.scans = [] }
                return
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = (try? decoder.decode([ScanRecord].self, from: data)) ?? []
            let sorted = decoded.sorted { $0.createdAt > $1.createdAt }
            DispatchQueue.main.async {
                self.scans = sorted
            }
        }
    }

    private func saveIndexSync(_ records: [ScanRecord]) {
        ensureRootDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(records) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    // MARK: - Save New Scan

    func saveGeometryScan(
        title: String = "Untitled Scan",
        scanMode: ScanMode,
        badgeType: ScanBadgeType,
        positions: [SIMD3<Float>],
        colors: [UInt8],
        normals: [SIMD3<Float>] = [],
        faces: [UInt32] = [],
        imageCount: Int = 0,
        thumbnail: UIImage?,
        usdzSourceURL: URL? = nil,
        rawPositions: [SIMD3<Float>] = [],
        rawColors: [UInt8] = [],
        completion: ((ScanRecord?) -> Void)? = nil
    ) {
        let scanID = UUID()
        let dir = folderURL(for: scanID)

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.ensureRootDirectory()
            try? self.fileManager.createDirectory(at: dir, withIntermediateDirectories: true)

            if let thumb = thumbnail, let jpg = thumb.jpegData(compressionQuality: 0.78) {
                try? jpg.write(to: self.thumbnailURL(for: scanID), options: .atomic)
            }

            var hasPLY = false
            if !positions.isEmpty {
                let plyData = Self.encodeBinaryPLY(
                    positions: positions,
                    colors: colors,
                    normals: normals,
                    faces: faces
                )
                do {
                    try plyData.write(to: self.plyURL(for: scanID), options: .atomic)
                    hasPLY = true
                } catch {
                    hasPLY = false
                }
            }

            var hasUSDZ = false
            if let src = usdzSourceURL, self.fileManager.fileExists(atPath: src.path) {
                let dst = self.usdzURL(for: scanID)
                try? self.fileManager.removeItem(at: dst)
                do {
                    try self.fileManager.copyItem(at: src, to: dst)
                    hasUSDZ = true
                } catch {
                    hasUSDZ = false
                }
            }

            var hasRawPoints = false
            if !rawPositions.isEmpty {
                let rawData = Self.encodeBinaryPLY(
                    positions: rawPositions,
                    colors: rawColors,
                    normals: [],
                    faces: []
                )
                do {
                    try rawData.write(to: self.rawPointsPLYURL(for: scanID), options: .atomic)
                    hasRawPoints = true
                } catch {
                    hasRawPoints = false
                }
            }

            let sizeBytes = self.directorySizeBytes(dir)
            let record = ScanRecord(
                id: scanID,
                title: title,
                createdAt: Date(),
                badgeType: badgeType,
                scanMode: scanMode,
                vertexCount: positions.count,
                faceCount: faces.count / 3,
                imageCount: imageCount > 0 ? imageCount : max(1, positions.count / 1800),
                fileSizeBytes: sizeBytes,
                isFavorite: false,
                hasPointCloud: (hasPLY && faces.isEmpty) || hasRawPoints,
                hasMesh: hasPLY && !faces.isEmpty,
                hasUSDZ: hasUSDZ,
                hasPhotos: false
            )

            DispatchQueue.main.async {
                self.scans.insert(record, at: 0)
                let snapshot = self.scans
                self.ioQueue.async {
                    self.saveIndexSync(snapshot)
                }
                completion?(record)
            }
        }
    }

    func savePhotoScan(
        title: String = "Untitled Scan",
        photoImages: [UIImage],
        completion: ((ScanRecord?) -> Void)? = nil
    ) {
        guard !photoImages.isEmpty else {
            completion?(nil)
            return
        }
        let scanID = UUID()
        let dir = folderURL(for: scanID)
        let photosDir = photosDirectoryURL(for: scanID)

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.ensureRootDirectory()
            try? self.fileManager.createDirectory(at: photosDir, withIntermediateDirectories: true)

            if let first = photoImages.first, let thumbData = first.jpegData(compressionQuality: 0.72) {
                try? thumbData.write(to: self.thumbnailURL(for: scanID), options: .atomic)
            }

            for (idx, img) in photoImages.enumerated() {
                let fileURL = photosDir.appendingPathComponent(String(format: "photo_%04d.jpg", idx + 1))
                if let jpg = img.jpegData(compressionQuality: 0.90) {
                    try? jpg.write(to: fileURL, options: .atomic)
                }
            }

            let sizeBytes = self.directorySizeBytes(dir)
            let record = ScanRecord(
                id: scanID,
                title: title,
                createdAt: Date(),
                badgeType: .photos,
                scanMode: .photos,
                vertexCount: 0,
                faceCount: 0,
                imageCount: photoImages.count,
                fileSizeBytes: sizeBytes,
                isFavorite: false,
                hasPointCloud: false,
                hasMesh: false,
                hasUSDZ: false,
                hasPhotos: true
            )

            DispatchQueue.main.async {
                self.scans.insert(record, at: 0)
                let snapshot = self.scans
                self.ioQueue.async {
                    self.saveIndexSync(snapshot)
                }
                completion?(record)
            }
        }
    }

    // MARK: - Load Geometry

    func loadGeometry(for record: ScanRecord) -> LoadedScanGeometry? {
        let ply = plyURL(for: record.id)
        let usdz = usdzURL(for: record.id)
        let photosDir = photosDirectoryURL(for: record.id)

        var photoURLs: [URL] = []
        if let items = try? fileManager.contentsOfDirectory(at: photosDir, includingPropertiesForKeys: nil) {
            photoURLs = items.filter { $0.pathExtension.lowercased() == "jpg" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        if let data = try? Data(contentsOf: ply),
           var parsed = Self.decodeBinaryPLY(data) {
            parsed.usdzURL = fileManager.fileExists(atPath: usdz.path) ? usdz : nil
            parsed.photoURLs = photoURLs
            let rawPLY = rawPointsPLYURL(for: record.id)
            if let rawData = try? Data(contentsOf: rawPLY),
               let rawParsed = Self.decodeBinaryPLY(rawData) {
                parsed.rawPointPositions = rawParsed.positions
                parsed.rawPointColors = rawParsed.colors
            }
            return parsed
        }

        if fileManager.fileExists(atPath: usdz.path) || !photoURLs.isEmpty {
            return LoadedScanGeometry(
                positions: [],
                colors: [],
                normals: [],
                faces: [],
                usdzURL: fileManager.fileExists(atPath: usdz.path) ? usdz : nil,
                photoURLs: photoURLs
            )
        }

        return nil
    }

    // MARK: - Mutations

    func renameScan(id: UUID, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = scans.firstIndex(where: { $0.id == id }) {
            scans[idx].title = trimmed
            let snapshot = scans
            ioQueue.async { self.saveIndexSync(snapshot) }
        }
    }

    func toggleFavorite(id: UUID) {
        if let idx = scans.firstIndex(where: { $0.id == id }) {
            scans[idx].isFavorite.toggle()
            let snapshot = scans
            ioQueue.async { self.saveIndexSync(snapshot) }
        }
    }

    func deleteScans(ids: Set<UUID>) {
        scans.removeAll { ids.contains($0.id) }
        let snapshot = scans
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            for id in ids {
                try? self.fileManager.removeItem(at: self.folderURL(for: id))
            }
            self.saveIndexSync(snapshot)
        }
    }

    // MARK: - Helpers

    private func directorySizeBytes(_ url: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
               let sz = vals.fileSize {
                total += Int64(sz)
            }
        }
        return total
    }

    static func formatRelativeDate(_ date: Date) -> String {
        let cal = Calendar.current
        let tf = DateFormatter()
        tf.dateFormat = "HH:mm"
        let timePart = tf.string(from: date)

        if cal.isDateInToday(date) {
            return "\(timePart) Hôm nay"
        } else if cal.isDateInYesterday(date) {
            return "\(timePart) Hôm qua"
        } else {
            let df = DateFormatter()
            df.dateFormat = "HH:mm dd/MM"
            return df.string(from: date)
        }
    }

    // MARK: - Binary PLY Codec (Fast & Lossless)

    static func encodeBinaryPLY(
        positions: [SIMD3<Float>],
        colors: [UInt8],
        normals: [SIMD3<Float>],
        faces: [UInt32]
    ) -> Data {
        let nVerts = positions.count
        let nFaces = faces.count / 3
        let hasNormals = normals.count == nVerts && nVerts > 0

        var header = "ply\n"
        header += "format binary_little_endian 1.0\n"
        header += "comment HueHeritageScanner 3D Clone\n"
        header += "element vertex \(nVerts)\n"
        header += "property float x\n"
        header += "property float y\n"
        header += "property float z\n"
        if hasNormals {
            header += "property float nx\n"
            header += "property float ny\n"
            header += "property float nz\n"
        }
        header += "property uchar red\n"
        header += "property uchar green\n"
        header += "property uchar blue\n"
        if nFaces > 0 {
            header += "element face \(nFaces)\n"
            header += "property list uchar int vertex_indices\n"
        }
        header += "end_header\n"

        var data = Data(header.utf8)
        let vertStride = (hasNormals ? 24 : 12) + 3
        let faceStride = 13
        data.reserveCapacity(data.count + nVerts * vertStride + nFaces * faceStride)

        for i in 0..<nVerts {
            let p = positions[i]
            appendLE(p.x.bitPattern, to: &data)
            appendLE(p.y.bitPattern, to: &data)
            appendLE(p.z.bitPattern, to: &data)
            if hasNormals {
                let n = normals[i]
                appendLE(n.x.bitPattern, to: &data)
                appendLE(n.y.bitPattern, to: &data)
                appendLE(n.z.bitPattern, to: &data)
            }
            let cIdx = i * 3
            if cIdx + 2 < colors.count {
                data.append(colors[cIdx])
                data.append(colors[cIdx + 1])
                data.append(colors[cIdx + 2])
            } else {
                data.append(contentsOf: [200, 200, 200])
            }
        }

        if nFaces > 0 {
            for f in 0..<nFaces {
                let base = f * 3
                data.append(3)
                appendLE(Int32(bitPattern: faces[base]), to: &data)
                appendLE(Int32(bitPattern: faces[base + 1]), to: &data)
                appendLE(Int32(bitPattern: faces[base + 2]), to: &data)
            }
        }

        return data
    }

    static func decodeBinaryPLY(_ data: Data) -> LoadedScanGeometry? {
        let marker = Data("end_header\n".utf8)
        guard let range = data.range(of: marker),
              let headerStr = String(data: data[..<range.lowerBound], encoding: .utf8) else {
            return nil
        }

        var nVerts = 0
        var nFaces = 0
        var hasNormals = false
        var hasColors = false

        for rawLine in headerStr.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("element vertex ") {
                nVerts = Int(line.replacingOccurrences(of: "element vertex ", with: "")) ?? 0
            } else if line.hasPrefix("element face ") {
                nFaces = Int(line.replacingOccurrences(of: "element face ", with: "")) ?? 0
            } else if line == "property float nx" {
                hasNormals = true
            } else if line == "property uchar red" {
                hasColors = true
            }
        }

        var offset = range.upperBound
        var positions: [SIMD3<Float>] = []
        positions.reserveCapacity(nVerts)
        var normals: [SIMD3<Float>] = []
        if hasNormals { normals.reserveCapacity(nVerts) }
        var colors: [UInt8] = []
        colors.reserveCapacity(nVerts * 3)

        let vertSize = 12 + (hasNormals ? 12 : 0) + (hasColors ? 3 : 0)
        guard offset + nVerts * vertSize <= data.count else { return nil }

        data.withUnsafeBytes { rawBuf in
            let base = rawBuf.baseAddress!
            for _ in 0..<nVerts {
                let x = Float(bitPattern: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                let y = Float(bitPattern: base.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
                let z = Float(bitPattern: base.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self))
                positions.append(SIMD3<Float>(x, y, z))
                offset += 12

                if hasNormals {
                    let nx = Float(bitPattern: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                    let ny = Float(bitPattern: base.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
                    let nz = Float(bitPattern: base.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self))
                    normals.append(SIMD3<Float>(nx, ny, nz))
                    offset += 12
                }

                if hasColors {
                    colors.append(base.load(fromByteOffset: offset, as: UInt8.self))
                    colors.append(base.load(fromByteOffset: offset + 1, as: UInt8.self))
                    colors.append(base.load(fromByteOffset: offset + 2, as: UInt8.self))
                    offset += 3
                } else {
                    colors.append(contentsOf: [200, 200, 200])
                }
            }
        }

        var faces: [UInt32] = []
        if nFaces > 0 {
            faces.reserveCapacity(nFaces * 3)
            data.withUnsafeBytes { rawBuf in
                let base = rawBuf.baseAddress!
                for _ in 0..<nFaces {
                    guard offset + 1 <= data.count else { break }
                    let count = Int(base.load(fromByteOffset: offset, as: UInt8.self))
                    offset += 1
                    guard offset + count * 4 <= data.count else { break }
                    if count == 3 {
                        let i0 = UInt32(bitPattern: base.loadUnaligned(fromByteOffset: offset, as: Int32.self))
                        let i1 = UInt32(bitPattern: base.loadUnaligned(fromByteOffset: offset + 4, as: Int32.self))
                        let i2 = UInt32(bitPattern: base.loadUnaligned(fromByteOffset: offset + 8, as: Int32.self))
                        faces.append(i0)
                        faces.append(i1)
                        faces.append(i2)
                    }
                    offset += count * 4
                }
            }
        }

        return LoadedScanGeometry(
            positions: positions,
            colors: colors,
            normals: normals,
            faces: faces,
            usdzURL: nil,
            photoURLs: []
        )
    }

    private static func appendLE<T: FixedWidthInteger>(_ val: T, to data: inout Data) {
        var le = val.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

import Foundation
import SceneKit
import SceneKit.ModelIO
import ModelIO
import simd

enum ScanExporter {
    static func export(
        record: ScanRecord,
        geometry: LoadedScanGeometry,
        format: ExportFormat
    ) -> URL? {
        let safeName = sanitizedFileName(record.title)
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeName).\(format.fileExtension)")
        try? FileManager.default.removeItem(at: outURL)

        switch format {
        case .ply:
            let data = ScanStorageManager.encodeBinaryPLY(
                positions: geometry.positions,
                colors: geometry.colors,
                normals: geometry.normals,
                faces: geometry.faces
            )
            do {
                try data.write(to: outURL, options: .atomic)
                return outURL
            } catch {
                return nil
            }

        case .obj:
            return exportOBJ(geometry: geometry, to: outURL)

        case .stl:
            return exportBinarySTL(geometry: geometry, to: outURL)

        case .usdz:
            if let existing = geometry.usdzURL, FileManager.default.fileExists(atPath: existing.path) {
                do {
                    try FileManager.default.copyItem(at: existing, to: outURL)
                    return outURL
                } catch {
                    return nil
                }
            }
            return exportUSDZ(geometry: geometry, to: outURL)

        case .glb:
            return exportGLB(geometry: geometry, to: outURL)

        case .las:
            return exportLAS(geometry: geometry, to: outURL)

        case .e57:
            return exportE57(geometry: geometry, to: outURL)

        case .xyz:
            return exportXYZ(geometry: geometry, to: outURL)
        }
    }

    private static func sanitizedFileName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let mapped = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return s.isEmpty ? "Untitled_Scan" : s
    }

    // MARK: - OBJ

    private static func exportOBJ(geometry: LoadedScanGeometry, to url: URL) -> URL? {
        var lines: [String] = ["# HueHeritageScanner 3D Clone - Wavefront OBJ"]
        let nVerts = geometry.positions.count
        lines.reserveCapacity(nVerts + (geometry.faces.count / 3) + 4)

        for i in 0..<nVerts {
            let p = geometry.positions[i]
            let cIdx = i * 3
            if cIdx + 2 < geometry.colors.count {
                let r = Float(geometry.colors[cIdx]) / 255.0
                let g = Float(geometry.colors[cIdx + 1]) / 255.0
                let b = Float(geometry.colors[cIdx + 2]) / 255.0
                lines.append(String(format: "v %.5f %.5f %.5f %.4f %.4f %.4f", p.x, p.y, p.z, r, g, b))
            } else {
                lines.append(String(format: "v %.5f %.5f %.5f", p.x, p.y, p.z))
            }
        }

        let nFaces = geometry.faces.count / 3
        for f in 0..<nFaces {
            let base = f * 3
            lines.append("f \(geometry.faces[base] + 1) \(geometry.faces[base + 1] + 1) \(geometry.faces[base + 2] + 1)")
        }

        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Binary STL

    private static func exportBinarySTL(geometry: LoadedScanGeometry, to url: URL) -> URL? {
        let nFaces = geometry.faces.count / 3
        let triCount = nFaces > 0 ? nFaces : geometry.positions.count

        var data = Data(count: 80)
        let headerText = "HueHeritageScanner Binary STL".utf8
        data.replaceSubrange(0..<min(80, headerText.count), with: headerText)
        appendLE(UInt32(triCount), to: &data)

        if nFaces > 0 {
            data.reserveCapacity(84 + nFaces * 50)
            for f in 0..<nFaces {
                let b = f * 3
                let i0 = Int(geometry.faces[b])
                let i1 = Int(geometry.faces[b + 1])
                let i2 = Int(geometry.faces[b + 2])
                guard i0 < geometry.positions.count,
                      i1 < geometry.positions.count,
                      i2 < geometry.positions.count else { continue }
                let v0 = geometry.positions[i0]
                let v1 = geometry.positions[i1]
                let v2 = geometry.positions[i2]
                let n = simd_normalize(simd_cross(v1 - v0, v2 - v0))
                let safeN = n.x.isFinite ? n : SIMD3<Float>(0, 1, 0)
                appendVec3(safeN, to: &data)
                appendVec3(v0, to: &data)
                appendVec3(v1, to: &data)
                appendVec3(v2, to: &data)
                appendLE(UInt16(0), to: &data)
            }
        } else {
            // Micro-triangle splat per point so pure Point Cloud also exports valid STL
            let eps: Float = 0.004
            data.reserveCapacity(84 + geometry.positions.count * 50)
            for p in geometry.positions {
                appendVec3(SIMD3<Float>(0, 1, 0), to: &data)
                appendVec3(p, to: &data)
                appendVec3(p + SIMD3<Float>(eps, 0, 0), to: &data)
                appendVec3(p + SIMD3<Float>(0, 0, eps), to: &data)
                appendLE(UInt16(0), to: &data)
            }
        }

        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - USDZ via SceneKit + ModelIO

    private static func exportUSDZ(geometry: LoadedScanGeometry, to url: URL) -> URL? {
        guard !geometry.positions.isEmpty else { return nil }
        let scnGeom = buildSceneKitGeometry(geometry: geometry)
        let node = SCNNode(geometry: scnGeom)
        let scene = SCNScene()
        scene.rootNode.addChildNode(node)

        let asset = MDLAsset(scnScene: scene)
        do {
            try asset.export(to: url)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Binary glTF 2.0 (GLB)

    private static func exportGLB(geometry: LoadedScanGeometry, to url: URL) -> URL? {
        let nVerts = geometry.positions.count
        guard nVerts > 0 else { return nil }

        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in geometry.positions {
            minP = simd_min(minP, p)
            maxP = simd_max(maxP, p)
        }

        var binData = Data()
        let posBytesCount = nVerts * 12
        let colBytesCount = nVerts * 3
        let hasFaces = !geometry.faces.isEmpty
        let idxBytesCount = geometry.faces.count * 4

        binData.reserveCapacity(posBytesCount + colBytesCount + idxBytesCount + 8)

        for p in geometry.positions {
            appendVec3(p, to: &binData)
        }
        for i in 0..<nVerts {
            let cIdx = i * 3
            if cIdx + 2 < geometry.colors.count {
                binData.append(geometry.colors[cIdx])
                binData.append(geometry.colors[cIdx + 1])
                binData.append(geometry.colors[cIdx + 2])
            } else {
                binData.append(contentsOf: [200, 200, 200])
            }
        }
        while binData.count % 4 != 0 { binData.append(0) }
        let idxOffset = binData.count
        if hasFaces {
            for idx in geometry.faces {
                appendLE(idx, to: &binData)
            }
        }
        while binData.count % 4 != 0 { binData.append(0) }

        var bufferViews: [[String: Any]] = [
            ["buffer": 0, "byteOffset": 0, "byteLength": posBytesCount, "target": 34962],
            ["buffer": 0, "byteOffset": posBytesCount, "byteLength": colBytesCount, "target": 34962]
        ]
        var accessors: [[String: Any]] = [
            [
                "bufferView": 0,
                "componentType": 5126,
                "count": nVerts,
                "type": "VEC3",
                "min": [minP.x, minP.y, minP.z],
                "max": [maxP.x, maxP.y, maxP.z]
            ],
            [
                "bufferView": 1,
                "componentType": 5121,
                "normalized": true,
                "count": nVerts,
                "type": "VEC3"
            ]
        ]
        var primitive: [String: Any] = [
            "attributes": ["POSITION": 0, "COLOR_0": 1],
            "mode": hasFaces ? 4 : 0
        ]
        if hasFaces {
            bufferViews.append([
                "buffer": 0,
                "byteOffset": idxOffset,
                "byteLength": idxBytesCount,
                "target": 34963
            ])
            accessors.append([
                "bufferView": 2,
                "componentType": 5125,
                "count": geometry.faces.count,
                "type": "SCALAR"
            ])
            primitive["indices"] = 2
        }

        let gltf: [String: Any] = [
            "asset": ["version": "2.0", "generator": "HueHeritageScanner 3D Clone"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0]],
            "meshes": [["primitives": [primitive]]],
            "buffers": [["byteLength": binData.count]],
            "bufferViews": bufferViews,
            "accessors": accessors
        ]

        guard var jsonData = try? JSONSerialization.data(withJSONObject: gltf, options: []) else {
            return nil
        }
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }

        let totalLength = 12 + 8 + jsonData.count + 8 + binData.count
        var glb = Data()
        glb.reserveCapacity(totalLength)
        appendLE(UInt32(0x46546C67), to: &glb) // "glTF"
        appendLE(UInt32(2), to: &glb)
        appendLE(UInt32(totalLength), to: &glb)

        appendLE(UInt32(jsonData.count), to: &glb)
        appendLE(UInt32(0x4E4F534A), to: &glb) // "JSON"
        glb.append(jsonData)

        appendLE(UInt32(binData.count), to: &glb)
        appendLE(UInt32(0x004E4942), to: &glb) // "BIN\0"
        glb.append(binData)

        do {
            try glb.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private static func pointCloudSource(from geometry: LoadedScanGeometry) -> (positions: [SIMD3<Float>], colors: [UInt8]) {
        if !geometry.rawPointPositions.isEmpty {
            return (geometry.rawPointPositions, geometry.rawPointColors)
        }
        return (geometry.positions, geometry.colors)
    }

    // MARK: - ASPRS LAS 1.2 (Point Data Record Format 2 - RGB)

    private static func exportLAS(geometry: LoadedScanGeometry, to url: URL) -> URL? {
        let src = pointCloudSource(from: geometry)
        let nVerts = src.positions.count
        guard nVerts > 0 else { return nil }

        var minP = SIMD3<Double>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Double>(repeating: -.greatestFiniteMagnitude)
        for p in src.positions {
            // Convert ARKit Y-up to Z-up for GIS/HBIM LAS standard
            let x = Double(p.x)
            let y = Double(-p.z)
            let z = Double(p.y)
            minP.x = min(minP.x, x); minP.y = min(minP.y, y); minP.z = min(minP.z, z)
            maxP.x = max(maxP.x, x); maxP.y = max(maxP.y, y); maxP.z = max(maxP.z, z)
        }

        let headerSize: UInt16 = 227
        let recordLength: UInt16 = 26 // Format 2: 20B XYZ/intensity/flags + 6B RGB
        let scale: Double = 0.001

        var data = Data()
        data.reserveCapacity(Int(headerSize) + nVerts * Int(recordLength))

        data.append(contentsOf: "LASF".utf8)
        appendLE(UInt16(0), to: &data) // File Source ID
        appendLE(UInt16(0), to: &data) // Global Encoding
        appendLE(UInt32(0), to: &data); appendLE(UInt16(0), to: &data); appendLE(UInt16(0), to: &data)
        data.append(Data(count: 8)) // GUID-4
        data.append(1) // Version Major 1
        data.append(2) // Version Minor 2
        data.append(fixedASCII("HueHeritageScanner", length: 32))
        data.append(fixedASCII("iPhone LiDAR Clone", length: 32))
        let cal = Calendar.current
        let now = Date()
        let doy = UInt16(cal.ordinality(of: .day, in: .year, for: now) ?? 1)
        let yr = UInt16(cal.component(.year, from: now))
        appendLE(doy, to: &data)
        appendLE(yr, to: &data)
        appendLE(headerSize, to: &data)
        appendLE(UInt32(headerSize), to: &data) // Offset to point data
        appendLE(UInt32(0), to: &data) // Number of VLRs
        data.append(2) // Point Data Format ID = 2 (XYZ + RGB)
        appendLE(recordLength, to: &data)
        appendLE(UInt32(nVerts), to: &data)
        for _ in 0..<5 { appendLE(UInt32(0), to: &data) } // Return counts
        appendDoubleLE(scale, to: &data); appendDoubleLE(scale, to: &data); appendDoubleLE(scale, to: &data)
        appendDoubleLE(0.0, to: &data); appendDoubleLE(0.0, to: &data); appendDoubleLE(0.0, to: &data)
        appendDoubleLE(maxP.x, to: &data); appendDoubleLE(minP.x, to: &data)
        appendDoubleLE(maxP.y, to: &data); appendDoubleLE(minP.y, to: &data)
        appendDoubleLE(maxP.z, to: &data); appendDoubleLE(minP.z, to: &data)

        for i in 0..<nVerts {
            let p = src.positions[i]
            let x = Int32((Double(p.x) / scale).rounded())
            let y = Int32((Double(-p.z) / scale).rounded())
            let z = Int32((Double(p.y) / scale).rounded())
            appendLE(x, to: &data)
            appendLE(y, to: &data)
            appendLE(z, to: &data)
            appendLE(UInt16(0), to: &data) // Intensity
            data.append(0x11) // Return 1 of 1
            data.append(1)    // Classification: Unclassified
            data.append(0)    // Scan angle
            data.append(0)    // User data
            appendLE(UInt16(1), to: &data) // Point source ID

            let cIdx = i * 3
            if cIdx + 2 < src.colors.count {
                appendLE(UInt16(src.colors[cIdx]) << 8, to: &data)
                appendLE(UInt16(src.colors[cIdx + 1]) << 8, to: &data)
                appendLE(UInt16(src.colors[cIdx + 2]) << 8, to: &data)
            } else {
                appendLE(UInt16(51200), to: &data)
                appendLE(UInt16(51200), to: &data)
                appendLE(UInt16(51200), to: &data)
            }
        }

        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - ASTM E57 (XML + Binary Header)

    private static func exportE57(geometry: LoadedScanGeometry, to url: URL) -> URL? {
        let src = pointCloudSource(from: geometry)
        let nVerts = src.positions.count
        guard nVerts > 0 else { return nil }

        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in src.positions {
            minP = simd_min(minP, p)
            maxP = simd_max(maxP, p)
        }

        var binaryPoints = Data()
        binaryPoints.reserveCapacity(nVerts * 15)
        for i in 0..<nVerts {
            let p = src.positions[i]
            appendVec3(SIMD3<Float>(p.x, -p.z, p.y), to: &binaryPoints)
            let cIdx = i * 3
            if cIdx + 2 < src.colors.count {
                binaryPoints.append(src.colors[cIdx])
                binaryPoints.append(src.colors[cIdx + 1])
                binaryPoints.append(src.colors[cIdx + 2])
            } else {
                binaryPoints.append(contentsOf: [200, 200, 200])
            }
        }

        let xmlString = """
        <?xml version="1.0" encoding="UTF-8"?>
        <e57Root type="Structure" xmlns="http://www.astm.org/COMMIT/E57/2010-e57-v1.0">
          <formatName type="String"><![CDATA[ASTM E57 3D Imaging Data File]]></formatName>
          <guid type="String"><![CDATA[\(UUID().uuidString)]]></guid>
          <versionMajor type="Integer">1</versionMajor>
          <versionMinor type="Integer">0</versionMinor>
          <data3D type="Vector" allowHeterogeneousChildren="1">
            <vectorChild type="Structure">
              <guid type="String"><![CDATA[\(UUID().uuidString)]]></guid>
              <name type="String"><![CDATA[HueHeritage LiDAR Scan]]></name>
              <cartesianBounds type="Structure">
                <xMinimum type="Float">\(minP.x)</xMinimum>
                <xMaximum type="Float">\(maxP.x)</xMaximum>
                <yMinimum type="Float">\(-maxP.z)</yMinimum>
                <yMaximum type="Float">\(-minP.z)</yMaximum>
                <zMinimum type="Float">\(minP.y)</zMinimum>
                <zMaximum type="Float">\(maxP.y)</zMaximum>
              </cartesianBounds>
              <points type="CompressedVector" fileOffset="48" recordCount="\(nVerts)">
                <prototype type="Structure">
                  <cartesianX type="Float" precision="single"/>
                  <cartesianY type="Float" precision="single"/>
                  <cartesianZ type="Float" precision="single"/>
                  <colorRed type="Integer" minimum="0" maximum="255"/>
                  <colorGreen type="Integer" minimum="0" maximum="255"/>
                  <colorBlue type="Integer" minimum="0" maximum="255"/>
                </prototype>
              </points>
            </vectorChild>
          </data3D>
        </e57Root>
        """
        let xmlData = Data(xmlString.utf8)
        let xmlPhysicalOffset = UInt64(48 + binaryPoints.count)

        var e57 = Data()
        e57.reserveCapacity(48 + binaryPoints.count + xmlData.count)
        e57.append(contentsOf: "ASTM-E57".utf8)
        appendLE(UInt32(1), to: &e57)
        appendLE(UInt32(0), to: &e57)
        appendLE(UInt64(48 + binaryPoints.count + xmlData.count), to: &e57)
        appendLE(xmlPhysicalOffset, to: &e57)
        appendLE(UInt64(xmlData.count), to: &e57)
        appendLE(UInt64(1024), to: &e57)
        appendLE(UInt64(0), to: &e57)
        e57.append(binaryPoints)
        e57.append(xmlData)

        do {
            try e57.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - ASCII XYZ

    private static func exportXYZ(geometry: LoadedScanGeometry, to url: URL) -> URL? {
        let src = pointCloudSource(from: geometry)
        var lines: [String] = []
        lines.reserveCapacity(src.positions.count)
        for i in 0..<src.positions.count {
            let p = src.positions[i]
            let cIdx = i * 3
            if cIdx + 2 < src.colors.count {
                lines.append(String(format: "%.5f %.5f %.5f %d %d %d",
                                    p.x, p.y, p.z,
                                    src.colors[cIdx],
                                    src.colors[cIdx + 1],
                                    src.colors[cIdx + 2]))
            } else {
                lines.append(String(format: "%.5f %.5f %.5f 200 200 200", p.x, p.y, p.z))
            }
        }
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - SceneKit Geometry Builder

    static func buildSceneKitGeometry(geometry: LoadedScanGeometry) -> SCNGeometry {
        let vertexSource = SCNGeometrySource(vertices: geometry.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        var floatColors: [Float] = []
        floatColors.reserveCapacity(geometry.positions.count * 3)
        for i in 0..<geometry.positions.count {
            let cIdx = i * 3
            if cIdx + 2 < geometry.colors.count {
                floatColors.append(Float(geometry.colors[cIdx]) / 255.0)
                floatColors.append(Float(geometry.colors[cIdx + 1]) / 255.0)
                floatColors.append(Float(geometry.colors[cIdx + 2]) / 255.0)
            } else {
                floatColors.append(contentsOf: [0.8, 0.8, 0.8])
            }
        }
        let colorData = floatColors.withUnsafeBufferPointer { Data(buffer: $0) }
        let colorSource = SCNGeometrySource(
            data: colorData,
            semantic: .color,
            vectorCount: geometry.positions.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )

        let element: SCNGeometryElement
        if !geometry.faces.isEmpty {
            let faceData = geometry.faces.withUnsafeBufferPointer { Data(buffer: $0) }
            element = SCNGeometryElement(
                data: faceData,
                primitiveType: .triangles,
                primitiveCount: geometry.faces.count / 3,
                bytesPerIndex: MemoryLayout<UInt32>.size
            )
        } else {
            let indices = (0..<UInt32(geometry.positions.count)).map { $0 }
            let idxData = indices.withUnsafeBufferPointer { Data(buffer: $0) }
            element = SCNGeometryElement(
                data: idxData,
                primitiveType: .point,
                primitiveCount: geometry.positions.count,
                bytesPerIndex: MemoryLayout<UInt32>.size
            )
            element.pointSize = 3.5
            element.minimumPointScreenSpaceRadius = 2.0
            element.maximumPointScreenSpaceRadius = 8.0
        }

        let scnGeom = SCNGeometry(sources: [vertexSource, colorSource], elements: [element])
        let mat = SCNMaterial()
        mat.lightingModel = geometry.faces.isEmpty ? .constant : .lambert
        mat.isDoubleSided = true
        scnGeom.materials = [mat]
        return scnGeom
    }

    // MARK: - Binary Helpers

    private static func appendLE<T: FixedWidthInteger>(_ val: T, to data: inout Data) {
        var le = val.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendDoubleLE(_ val: Double, to data: inout Data) {
        appendLE(val.bitPattern, to: &data)
    }

    private static func appendVec3(_ v: SIMD3<Float>, to data: inout Data) {
        appendLE(v.x.bitPattern, to: &data)
        appendLE(v.y.bitPattern, to: &data)
        appendLE(v.z.bitPattern, to: &data)
    }

    private static func fixedASCII(_ string: String, length: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        let utf8 = Array(string.utf8)
        for i in 0..<min(length, utf8.count) {
            bytes[i] = utf8[i]
        }
        return Data(bytes)
    }
}

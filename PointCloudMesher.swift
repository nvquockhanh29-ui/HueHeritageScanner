import Foundation
import simd

/// Tái tạo bề mặt lưới 3D (Mesh) từ đám mây điểm mật độ cao bằng thuật toán Sparse TSDF + Surface Nets.
/// Giúp các bản quét hiện vật nhỏ (cự ly gần) xuất được cả file điểm (PLY, LAS, E57, XYZ)
/// lẫn file mô hình 3D có mặt tam giác hoàn chỉnh (OBJ, STL, USDZ, GLB).
enum PointCloudMesher {
    struct MeshResult {
        var positions: [SIMD3<Float>]
        var colors: [UInt8]
        var normals: [SIMD3<Float>]
        var faces: [UInt32]
    }

    private struct TSDFNode {
        var tsdfSum: Float = 0
        var weightSum: Float = 0
        var rSum: Float = 0
        var gSum: Float = 0
        var bSum: Float = 0

        var value: Float { weightSum > 0 ? tsdfSum / weightSum : 0 }
    }

    private static let gridBias: Int64 = 524_288 // 2^19 -> hỗ trợ ±524k voxel mỗi trục

    @inline(__always)
    private static func packKey(_ x: Int, _ y: Int, _ z: Int) -> Int64 {
        let kx = Int64(x) + gridBias
        let ky = Int64(y) + gridBias
        let kz = Int64(z) + gridBias
        return (kx << 42) | (ky << 21) | kz
    }

    @inline(__always)
    private static func unpackKey(_ key: Int64) -> (Int, Int, Int) {
        let mask: Int64 = (1 << 21) - 1
        let x = Int(((key >> 42) & mask) - gridBias)
        let y = Int(((key >> 21) & mask) - gridBias)
        let z = Int((key & mask) - gridBias)
        return (x, y, z)
    }

    static func reconstruct(
        positions: [SIMD3<Float>],
        colors: [UInt8],
        normals: [SIMD3<Float>]
    ) -> MeshResult? {
        let count = positions.count
        guard count >= 24, normals.count == count else { return nil }

        // 1. Tính bounding box để chọn kích thước voxel tối ưu theo kích thước hiện vật
        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in positions {
            minP = simd_min(minP, p)
            maxP = simd_max(maxP, p)
        }
        let extent = maxP - minP
        let maxDim = max(extent.x, max(extent.y, extent.z))
        guard maxDim.isFinite && maxDim > 0.01 else { return nil }

        let voxelSize: Float
        if maxDim <= 0.45 {
            voxelSize = 0.0035 // 3.5mm cho hiện vật rất nhỏ
        } else if maxDim <= 0.90 {
            voxelSize = 0.005  // 5mm cho hiện vật vừa
        } else {
            voxelSize = 0.007  // 7mm cho cụm vật thể lớn hơn
        }

        let invVoxel = 1.0 / voxelSize
        let trunc = voxelSize * 2.2
        let twoSigmaSq = 2.0 * voxelSize * voxelSize

        // 2. Tích hợp Sparse TSDF từ các điểm và pháp tuyến hướng về camera
        var tsdfGrid: [Int64: TSDFNode] = [:]
        tsdfGrid.reserveCapacity(min(count * 6, 650_000))

        for i in 0..<count {
            let p = positions[i]
            let n = normals[i]
            guard simd_length_squared(n) > 0.1 else { continue }

            let cIdx = i * 3
            let r: Float = (cIdx + 2 < colors.count) ? Float(colors[cIdx]) : 210
            let g: Float = (cIdx + 2 < colors.count) ? Float(colors[cIdx + 1]) : 190
            let b: Float = (cIdx + 2 < colors.count) ? Float(colors[cIdx + 2]) : 170

            let gx0 = Int(floor(p.x * invVoxel))
            let gy0 = Int(floor(p.y * invVoxel))
            let gz0 = Int(floor(p.z * invVoxel))

            for dz in -1...2 {
                for dy in -1...2 {
                    for dx in -1...2 {
                        let gx = gx0 + dx
                        let gy = gy0 + dy
                        let gz = gz0 + dz
                        let corner = SIMD3<Float>(Float(gx), Float(gy), Float(gz)) * voxelSize
                        let diff = corner - p
                        let distSq = simd_length_squared(diff)
                        if distSq > trunc * trunc * 1.5 { continue }

                        let sdf = simd_dot(diff, n)
                        if abs(sdf) > trunc { continue }

                        let w = exp(-distSq / twoSigmaSq)
                        let key = packKey(gx, gy, gz)
                        var node = tsdfGrid[key] ?? TSDFNode()
                        node.tsdfSum += w * (sdf / trunc)
                        node.weightSum += w
                        node.rSum += w * r
                        node.gSum += w * g
                        node.bSum += w * b
                        tsdfGrid[key] = node
                    }
                }
            }
        }

        guard !tsdfGrid.isEmpty else { return nil }

        // 3. Surface Nets: Tạo 1 đỉnh mượt cho mỗi ô lập phương cắt bề mặt (zero-crossing)
        let cornerOffsets: [(Int, Int, Int)] = [
            (0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0),
            (0, 0, 1), (1, 0, 1), (1, 1, 1), (0, 1, 1)
        ]
        let cubeEdges: [(Int, Int)] = [
            (0, 1), (1, 2), (2, 3), (3, 0),
            (4, 5), (5, 6), (6, 7), (7, 4),
            (0, 4), (1, 5), (2, 6), (3, 7)
        ]

        var candidateCells: Set<Int64> = []
        candidateCells.reserveCapacity(tsdfGrid.count)
        for key in tsdfGrid.keys {
            let (gx, gy, gz) = unpackKey(key)
            for dz in -1...0 {
                for dy in -1...0 {
                    for dx in -1...0 {
                        candidateCells.insert(packKey(gx + dx, gy + dy, gz + dz))
                    }
                }
            }
        }

        var cellToVertexIndex: [Int64: UInt32] = [:]
        cellToVertexIndex.reserveCapacity(candidateCells.count / 2)
        var outPositions: [SIMD3<Float>] = []
        var outColors: [UInt8] = []

        var cornerNodes = [TSDFNode?](repeating: nil, count: 8)
        var cornerVals = [Float](repeating: 0, count: 8)

        for cellKey in candidateCells {
            let (cx, cy, cz) = unpackKey(cellKey)
            var allValid = true
            var mask = 0

            for k in 0..<8 {
                let off = cornerOffsets[k]
                let nKey = packKey(cx + off.0, cy + off.1, cz + off.2)
                guard let node = tsdfGrid[nKey], node.weightSum > 0.05 else {
                    allValid = false
                    break
                }
                cornerNodes[k] = node
                let val = node.value
                cornerVals[k] = val
                if val < 0 { mask |= (1 << k) }
            }

            if !allValid || mask == 0 || mask == 255 { continue }

            var posSum = SIMD3<Float>(repeating: 0)
            var rSum: Float = 0
            var gSum: Float = 0
            var bSum: Float = 0
            var edgeCrossings: Float = 0

            for (a, b) in cubeEdges {
                let va = cornerVals[a]
                let vb = cornerVals[b]
                if (va < 0) == (vb < 0) { continue }

                let denom = va - vb
                let t: Float = abs(denom) > 1e-6 ? max(0.0, min(1.0, va / denom)) : 0.5

                let oa = cornerOffsets[a]
                let ob = cornerOffsets[b]
                let pa = SIMD3<Float>(Float(cx + oa.0), Float(cy + oa.1), Float(cz + oa.2)) * voxelSize
                let pb = SIMD3<Float>(Float(cx + ob.0), Float(cy + ob.1), Float(cz + ob.2)) * voxelSize
                posSum += pa + (pb - pa) * t

                if let na = cornerNodes[a], let nb = cornerNodes[b] {
                    let ra = na.rSum / na.weightSum
                    let ga = na.gSum / na.weightSum
                    let ba = na.bSum / na.weightSum
                    let rb = nb.rSum / nb.weightSum
                    let gb = nb.gSum / nb.weightSum
                    let bb = nb.bSum / nb.weightSum
                    rSum += ra + (rb - ra) * t
                    gSum += ga + (gb - ga) * t
                    bSum += ba + (bb - ba) * t
                }
                edgeCrossings += 1.0
            }

            guard edgeCrossings > 0 else { continue }
            let vIdx = UInt32(outPositions.count)
            cellToVertexIndex[cellKey] = vIdx
            outPositions.append(posSum / edgeCrossings)
            outColors.append(UInt8(clamping: Int((rSum / edgeCrossings).rounded())))
            outColors.append(UInt8(clamping: Int((gSum / edgeCrossings).rounded())))
            outColors.append(UInt8(clamping: Int((bSum / edgeCrossings).rounded())))
        }

        guard outPositions.count >= 3 else { return nil }

        // 4. Nối Quad -> 2 Tam giác cho mỗi cạnh lưới đổi dấu
        var outFaces: [UInt32] = []
        outFaces.reserveCapacity(outPositions.count * 6)

        @inline(__always)
        func emitQuad(_ k0: Int64, _ k1: Int64, _ k2: Int64, _ k3: Int64, flip: Bool) {
            guard let i0 = cellToVertexIndex[k0],
                  let i1 = cellToVertexIndex[k1],
                  let i2 = cellToVertexIndex[k2],
                  let i3 = cellToVertexIndex[k3] else {
                return
            }
            if flip {
                outFaces.append(i0); outFaces.append(i3); outFaces.append(i2)
                outFaces.append(i0); outFaces.append(i2); outFaces.append(i1)
            } else {
                outFaces.append(i0); outFaces.append(i1); outFaces.append(i2)
                outFaces.append(i0); outFaces.append(i2); outFaces.append(i3)
            }
        }

        for (key, nodeA) in tsdfGrid {
            guard nodeA.weightSum > 0.05 else { continue }
            let valA = nodeA.value
            let (gx, gy, gz) = unpackKey(key)

            // Cạnh trục X
            if let nodeX = tsdfGrid[packKey(gx + 1, gy, gz)], nodeX.weightSum > 0.05 {
                let valB = nodeX.value
                if (valA < 0) != (valB < 0) {
                    emitQuad(
                        packKey(gx, gy - 1, gz - 1),
                        packKey(gx, gy, gz - 1),
                        packKey(gx, gy, gz),
                        packKey(gx, gy - 1, gz),
                        flip: valA >= 0
                    )
                }
            }

            // Cạnh trục Y
            if let nodeY = tsdfGrid[packKey(gx, gy + 1, gz)], nodeY.weightSum > 0.05 {
                let valB = nodeY.value
                if (valA < 0) != (valB < 0) {
                    emitQuad(
                        packKey(gx - 1, gy, gz - 1),
                        packKey(gx - 1, gy, gz),
                        packKey(gx, gy, gz),
                        packKey(gx, gy, gz - 1),
                        flip: valA >= 0
                    )
                }
            }

            // Cạnh trục Z
            if let nodeZ = tsdfGrid[packKey(gx, gy, gz + 1)], nodeZ.weightSum > 0.05 {
                let valB = nodeZ.value
                if (valA < 0) != (valB < 0) {
                    emitQuad(
                        packKey(gx - 1, gy - 1, gz),
                        packKey(gx, gy - 1, gz),
                        packKey(gx, gy, gz),
                        packKey(gx - 1, gy, gz),
                        flip: valA >= 0
                    )
                }
            }
        }

        guard !outFaces.isEmpty else { return nil }

        // 5. Tính vertex normals mượt mà từ các tam giác
        var normAccum = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, 0), count: outPositions.count)
        let triCount = outFaces.count / 3
        for t in 0..<triCount {
            let i0 = Int(outFaces[t * 3])
            let i1 = Int(outFaces[t * 3 + 1])
            let i2 = Int(outFaces[t * 3 + 2])
            let p0 = outPositions[i0]
            let p1 = outPositions[i1]
            let p2 = outPositions[i2]
            let fn = simd_cross(p1 - p0, p2 - p0)
            normAccum[i0] += fn
            normAccum[i1] += fn
            normAccum[i2] += fn
        }

        let outNormals: [SIMD3<Float>] = normAccum.map { v in
            let lenSq = simd_length_squared(v)
            return lenSq > 1e-12 ? simd_normalize(v) : SIMD3<Float>(0, 1, 0)
        }

        return MeshResult(
            positions: outPositions,
            colors: outColors,
            normals: outNormals,
            faces: outFaces
        )
    }
}

// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if os(visionOS)
import RealityKit
import VRLinkCore
import simd

/// Deformable per-eye `LowLevelMesh` warped to `DepthField` for the RealityKit renderer.
///
/// Standard `RealityKitDisplay` planes sit at a fixed distance, so RealityKit
/// reprojects head translation since the frame was rendered as if the entire
/// scene were far away. `BentPlane` places each grid vertex in world space along
/// its rendering eye ray at the estimated scene depth every frame, allowing
/// RealityKit's display-time rendering to shift nearby geometry more than distant geometry.
///
/// RealityKit interpolates vertex attributes linearly across each triangle in 3D space.
/// When a triangle's vertices sit at different depths, standard UVs shift within the
/// triangle relative to the rendering eye's projection (by up to a quarter of the depth
/// step across the triangle), causing straight lines near depth discontinuities such as
/// the floor boundary to look jagged and shimmer with depth noise. When `projected` is
/// enabled, each vertex stores `uv * depth` in `uv0` and `depth` in `uv1.x`, and
/// `SBSMaterialBilinearProjected` divides `uv0` by `uv1.x` per pixel to recover
/// perspective-correct UVs from the rendering eye. Across an offscreen test quad
/// spanning 1 m to 4 m in depth, 16 evenly spaced stripes rendered 16 to 186 pixels
/// apart with standard UVs versus 55 to 56 pixels apart with projected UVs.
@MainActor
final class BentPlane {
    let resource: MeshResource
    private let mesh: LowLevelMesh
    /// Vertex counts horizontally and vertically (`cells + 1`).
    private let across: Int, down: Int
    private let uvs: [SIMD2<Float>]
    /// When true, stores `uv * depth` in `uv0` for perspective-correct division in the shader.
    private let projected: Bool

    private struct Vertex {
        var x: Float = 0, y: Float = 0, z: Float = 0
        var uv: SIMD2<Float> = .zero
        /// Stores vertex depth in `x` (`uv1.x`) for perspective-correct UV division; `y` is unused.
        var depth: SIMD2<Float> = .zero
    }

    /// Large static bounding box so RealityKit frustum culling never drops the mesh when vertices move in world space.
    private static let bounds = BoundingBox(min: [-500, -500, -500], max: [500, 500, 500])

    /// - Parameters:
    ///   - across, down: Grid cell counts horizontally and vertically.
    ///   - uv: Maps normalized view coordinates (`0...1` from top-left) to the
    ///     atlas UV expected by the RealityKit stereo material.
    ///   - projected: When true, pre-multiplies `uv0` by vertex depth so the material can divide `uv0` by `uv1.x` per pixel.
    init?(across cellsAcross: Int, down cellsDown: Int, projected: Bool, uv: (Float, Float) -> SIMD2<Float>) {
        self.projected = projected
        across = cellsAcross + 1
        down = cellsDown + 1
        var descriptor = LowLevelMesh.Descriptor()
        descriptor.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.x)!),
            .init(semantic: .uv0, format: .float2, offset: MemoryLayout<Vertex>.offset(of: \.uv)!),
            .init(semantic: .uv1, format: .float2, offset: MemoryLayout<Vertex>.offset(of: \.depth)!),
        ]
        descriptor.vertexLayouts = [.init(bufferIndex: 0, bufferStride: MemoryLayout<Vertex>.stride)]
        descriptor.indexType = .uint16
        descriptor.vertexCapacity = across * down
        descriptor.indexCapacity = cellsAcross * cellsDown * 6
        var uvs: [SIMD2<Float>] = []
        for row in 0..<down {
            for column in 0..<across { uvs.append(uv(Float(column) / Float(cellsAcross), Float(row) / Float(cellsDown))) }
        }
        self.uvs = uvs
        guard let mesh = try? LowLevelMesh(descriptor: descriptor) else { return nil }
        self.mesh = mesh
        let across = across
        mesh.withUnsafeMutableIndices { bytes in
            let generated: [UInt16] = QuadMesh.gridIndices(columns: cellsAcross, rows: cellsDown, topRightFirst: false)
            generated.withUnsafeBytes { src in
                if let srcBase = src.baseAddress, let dstBase = bytes.baseAddress {
                    dstBase.copyMemory(from: srcBase, byteCount: src.count)
                }
            }
        }
        mesh.parts.replaceAll([
            LowLevelMesh.Part(indexOffset: 0, indexCount: descriptor.indexCapacity, topology: .triangle, bounds: BentPlane.bounds),
        ])
        guard let resource = try? MeshResource(from: mesh) else { return nil }
        self.resource = resource
        place(eye: Pose(position: Vec3(0, 0, 0), right: Vec3(1, 0, 0), up: Vec3(0, 1, 0), forward: Vec3(0, 0, -1)),
              frustum: Frustum(left: -1, right: 1, down: -1, up: 1), depth: nil, flatAt: 10)
    }

    /// Updates vertex positions in world space along `eye`'s rays across `frustum`
    /// using per-eye `depth` (`DepthField.seen(by:)`), or places a flat plane at
    /// `flatAt` meters when `depth` is `nil`.
    func place(eye: Pose, frustum: Frustum, depth: DepthField?, flatAt: Float) {
        let origin = SIMD3(eye.position.x, eye.position.y, eye.position.z)
        let right = SIMD3(eye.right.x, eye.right.y, eye.right.z), up = SIMD3(eye.up.x, eye.up.y, eye.up.z)
        let forward = SIMD3(eye.forward.x, eye.forward.y, eye.forward.z)
        let wide = frustum.right - frustum.left, tall = frustum.up - frustum.down
        let across = across, down = down, uvs = uvs, projected = projected
        mesh.withUnsafeMutableBytes(bufferIndex: 0) { bytes in
            let vertices = bytes.bindMemory(to: Vertex.self)
            for row in 0..<down {
                let y = frustum.up - tall * Float(row) / Float(down - 1)
                for column in 0..<across {
                    let x = frustum.left + wide * Float(column) / Float(across - 1)
                    var ahead = flatAt
                    if let depth {
                        ahead = 1 / max(DepthField.range.lowerBound, min(DepthField.range.upperBound, depth.nearness(across: x, up: y)))
                    }
                    let index = row * across + column
                    let pos = origin + (forward + right * x + up * y) * ahead
                    vertices[index] = Vertex(x: pos.x, y: pos.y, z: pos.z,
                                             uv: projected ? uvs[index] * ahead : uvs[index], depth: [ahead, 0])
                }
            }
        }
    }
}
#endif

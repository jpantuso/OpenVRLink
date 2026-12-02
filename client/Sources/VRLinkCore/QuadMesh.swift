// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Projects one eye's world-space quads into a clip-space triangle mesh so graphics backends only need a
/// pass-through vertex shader.
///
/// Note: `VRLinkMetal.QuadRenderer` predates `QuadMesh` and packs stereo vertex pairs directly for
/// single-pass rendering on visionOS.
public struct QuadMesh {
    /// Vertex stride in floats: clip-space position (4), color UV (2), alpha UV (2), quad-local UV (2), and
    /// forward distance from the rendered eye in meters (1).
    public static let floatsPerVertex = 11

    /// Index range and shading parameters for a single quad draw call.
    public struct Draw {
        public var firstIndex: Int, indexCount: Int
        /// Base vertex offset added to each index in this draw.
        public var firstVertex: Int
        /// Edge feather width as a fraction of the quad's size.
        public var feather: Float
        /// Solid linear RGBA color used when drawing an untextured quad.
        public var fill: [Float]?
        /// Indices of the color and optional alpha textures in the decoded frame.
        public var picture: Int
        public var alphaPicture: Int?
        /// Normalized bounds and feather width of an overlapping feathered quad (see `Quad.covered`).
        public var covered: (left: Float, top: Float, right: Float, bottom: Float, feather: Float)?
    }

    /// Generates two-triangle cell indices for a `(columns + 1) x (rows + 1)` row-major vertex grid.
    /// Set `topRightFirst` to `true` for `(topLeft, topRight, bottomLeft, topRight, bottomRight, bottomLeft)` winding,
    /// or `false` for `(topLeft, bottomLeft, topRight, topRight, bottomLeft, bottomRight)`.
    public static func gridIndices<Index: FixedWidthInteger & UnsignedInteger>(
        columns: Int, rows: Int, topRightFirst: Bool = false
    ) -> [Index] {
        let count = columns * rows * 6
        return [Index](unsafeUninitializedCapacity: count) { buf, outCount in
            guard let dst = buf.baseAddress else { return }
            var write = 0
            let stride = Index(columns + 1)
            for row in 0..<rows {
                let rowStart = Index(row) * stride
                for column in 0..<columns {
                    let topLeft = rowStart + Index(column)
                    let topRight = topLeft + 1
                    let bottomLeft = topLeft + stride
                    let bottomRight = bottomLeft + 1
                    if topRightFirst {
                        dst[write] = topLeft; dst[write + 1] = topRight; dst[write + 2] = bottomLeft
                        dst[write + 3] = topRight; dst[write + 4] = bottomRight; dst[write + 5] = bottomLeft
                    } else {
                        dst[write] = topLeft; dst[write + 1] = bottomLeft; dst[write + 2] = topRight
                        dst[write + 3] = topRight; dst[write + 4] = bottomLeft; dst[write + 5] = bottomRight
                    }
                    write += 6
                }
            }
            outCount = write
        }
    }

    public private(set) var vertices: [Float] = []
    public private(set) var indices: [UInt16] = []
    public private(set) var draws: [Draw] = []

    /// Projects `quads` from `view` into clip space. Set `yDown` to `true` for APIs where clip-space +Y
    /// points downward (such as Vulkan) and `false` when +Y points upward (such as Metal).
    ///
    /// When a quad uses a depth-warped mesh (`quad.grid`), the display eye may have translated away from the
    /// eye pose the host rendered from. To preserve projective texturing from the host eye, texture coordinates
    /// are pre-multiplied by each vertex's forward distance (`ahead`), and the fragment shader divides the
    /// interpolated UVs by the interpolated `ahead` value. Flat quads use `ahead = 1` at every vertex.
    public init(_ quads: [Quad], from view: EyeView, near: Float = 0.05, far: Float = 100, yDown: Bool) {
        var totalFloats = 0, totalIndices = 0
        for quad in quads {
            let columns = quad.grid?.columns ?? 1, rows = quad.grid?.rows ?? 1
            totalFloats += (columns + 1) * (rows + 1) * QuadMesh.floatsPerVertex
            totalIndices += columns * rows * 6
        }
        vertices.reserveCapacity(totalFloats)
        indices.reserveCapacity(totalIndices)
        draws.reserveCapacity(quads.count)
        for quad in quads {
            let columns = quad.grid?.columns ?? 1, rows = quad.grid?.rows ?? 1
            let firstVertex = vertices.count / QuadMesh.floatsPerVertex
            let vertexCount = (columns + 1) * (rows + 1)
            let invCols = 1 / Float(columns), invRows = 1 / Float(rows)
            let atlasWide = quad.atlasRight - quad.atlasLeft, atlasTall = quad.atlasBottom - quad.atlasTop
            let alphaLeft = quad.alpha?.left ?? 0, alphaTop = quad.alpha?.top ?? 0
            let alphaWide = (quad.alpha?.right ?? 0) - alphaLeft, alphaTall = (quad.alpha?.bottom ?? 0) - alphaTop
            let quadVertices = [Float](unsafeUninitializedCapacity: vertexCount * QuadMesh.floatsPerVertex) { buf, outCount in
                guard let dst = buf.baseAddress else { return }
                var write = 0
                @inline(__always) func emit(_ point: Vec3, _ ahead: Float, _ across: Float, _ down: Float) {
                    let clip = view.frustum.project(point, from: view.eye, near: near, far: far)
                    dst[write] = clip.x
                    dst[write + 1] = yDown ? -clip.y : clip.y
                    dst[write + 2] = clip.z
                    dst[write + 3] = clip.w
                    dst[write + 4] = (quad.atlasLeft + atlasWide * across) * ahead
                    dst[write + 5] = (quad.atlasTop + atlasTall * down) * ahead
                    dst[write + 6] = (alphaLeft + alphaWide * across) * ahead
                    dst[write + 7] = (alphaTop + alphaTall * down) * ahead
                    dst[write + 8] = across * ahead
                    dst[write + 9] = down * ahead
                    dst[write + 10] = ahead
                    write += 11
                }
                if let grid = quad.grid {
                    grid.points.withUnsafeBufferPointer { pts in
                        grid.ahead.withUnsafeBufferPointer { ahs in
                            guard let p = pts.baseAddress, let a = ahs.baseAddress else { return }
                            var idx = 0
                            for row in 0...rows {
                                let down = Float(row) * invRows
                                for column in 0...columns {
                                    emit(p[idx], a[idx], Float(column) * invCols, down)
                                    idx += 1
                                }
                            }
                        }
                    }
                } else {
                    let c0 = quad.corners[0], c1 = quad.corners[1], c2 = quad.corners[2], c3 = quad.corners[3]
                    for row in 0...rows {
                        let down = Float(row) * invRows
                        for column in 0...columns {
                            let across = Float(column) * invCols
                            let top = c0 * (1 - across) + c1 * across
                            let bottom = c2 * (1 - across) + c3 * across
                            emit(top * (1 - down) + bottom * down, 1, across, down)
                        }
                    }
                }
                outCount = write
            }
            vertices.append(contentsOf: quadVertices)
            let firstIndex = indices.count
            let quadIndices: [UInt16] = QuadMesh.gridIndices(columns: columns, rows: rows, topRightFirst: false)
            indices.append(contentsOf: quadIndices)
            draws.append(Draw(firstIndex: firstIndex, indexCount: quadIndices.count, firstVertex: firstVertex,
                              feather: quad.feather, fill: quad.fill, picture: quad.picture, alphaPicture: quad.alpha?.picture,
                              covered: quad.covered))
        }
    }
}

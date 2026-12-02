// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CoreVideo
import Foundation
import Metal
import VRLinkCore
import VRLinkVideoToolbox

/// Renders textured or solid-color quads from an eye view by sampling a VideoToolbox frame.
///
/// `VRLinkCore` provides quad positions in world space and the caller supplies
/// the eye pose and frustum. `QuadRenderer` projects the quads into clip-space
/// vertices and issues draw calls into the caller's render pass (a window on
/// macOS or a compositor drawable on visionOS).
public final class QuadRenderer {
    /// Specialization key for `Quad.metal`'s `fragmentMain` function constants. `QuadRenderer` compiles and caches
    /// a pipeline for each combination used by the stream so unused shader branches are eliminated at compile time.
    private struct PipelineKind: Hashable {
        /// True when client HSV chroma keying is enabled.
        var keyed = false
        var gamma: Float = 1
        /// True when the decoded texture uses an sRGB pixel format, causing the hardware sampler to return linear light.
        var sampledLinear = false
        var hasAlpha = false, hostKey = false, feathered = false
    }
    /// Cached render pipelines keyed by function-constant configuration, compiled on demand.
    private var pipelines: [PipelineKind: MTLRenderPipelineState] = [:]
    private let device: MTLDevice
    private let library: MTLLibrary
    private let colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat
    /// Current passthrough dimming opacity behind host-keyed frames, updated on the render thread.
    private var dimmer = FrameLayout.HostKeyDimmer()
    private let eyeCount: Int
    private let sampler: MTLSamplerState
    private var textureCache: CVMetalTextureCache!
    private var reportedFormat: OSType = 0
    private var placeholder: MTLTexture?
    private var reportedTextureFailure = false

    /// Number of `Float` elements per `Vertex` in `Quad.metal`.
    private static let floatsPerVertex = 20

    private var triangleBuffers: [Int: MTLBuffer] = [:]
    /// Triple-buffered vertex ring for depth-warped meshes larger than Metal's 4 KB `setVertexBytes` limit.
    private var vertexRing: [MTLBuffer?] = [nil, nil, nil]
    private var vertexRingSlot = 0

    /// Fixed-layout uniform buffer matching `QuadStyle` in `Quad.metal` (64 bytes, zero heap allocation).
    private struct StyleUniform {
        var feather: Float
        var keyH: Float
        var keyS: Float
        var keyV: Float
        var fill: SIMD4<Float>
        var keyColor: SIMD4<Float>
        var keyRange: SIMD2<Float>
        var pad: SIMD2<Float> = .zero
    }

    /// Converts an RGB color to HSV matching `rgb2hsv` in `Quad.metal` so the fragment shader skips it per pixel.
    private static func rgbToHSV(_ rgb: [Float]) -> (Float, Float, Float) {
        let r = rgb[0], g = rgb[1], b = rgb[2]
        let p = g < b ? (b, g, Float(-1), Float(2.0 / 3.0)) : (g, b, Float(0), Float(-1.0 / 3.0))
        let q = r < p.0 ? (p.0, p.1, p.3, r) : (r, p.1, p.2, p.0)
        let d = q.0 - min(q.3, q.1)
        let e: Float = 1e-4
        let h = abs(q.2 + (q.3 - q.1) / (6 * d + e))
        let s = d / (q.0 + e)
        return (h, s, q.0)
    }

    private let depthState: MTLDepthStencilState?
    private let linearOutput: Bool
    private let reversedDepth: Bool

    /// - Parameters:
    ///   - eyeCount: `1` for a single-view window, or `2` to render both eyes in
    ///     one pass using vertex amplification for a layered compositor drawable.
    ///   - depthFormat: When set to a valid format, quads write reversed depth
    ///     (`1` near, `0` far) for visionOS reprojection, which treats unwritten
    ///     depth pixels as passthrough.
    ///   - linearOutput: Set to `true` when the render target expects linear
    ///     light (an sRGB or floating-point attachment, as on visionOS). Decoded
    ///     frames are then wrapped in the sRGB variant of the YCbCr pixel format
    ///     so the hardware sampler linearizes the encoded transfer curve. Set to
    ///     `false` to pass encoded values straight through to a standard 8-bit window.
    public init?(device: MTLDevice, colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat = .invalid,
                 eyeCount: Int = 1, linearOutput: Bool = false) {
        self.linearOutput = linearOutput
        reversedDepth = depthFormat != .invalid
        if depthFormat != .invalid {
            let depth = MTLDepthStencilDescriptor()
            depth.depthCompareFunction = .always      // quads are drawn back to front
            depth.isDepthWriteEnabled = true
            depthState = device.makeDepthStencilState(descriptor: depth)
        } else {
            depthState = nil
        }
        self.device = device
        self.colorFormat = colorFormat
        self.depthFormat = depthFormat
        self.eyeCount = eyeCount
        do {
            // Compile Quad.metal from bundled source at runtime because `swift build`
            // from the command line does not compile Metal shaders.
            guard let url = Bundle.module.url(forResource: "Quad", withExtension: "metal") else {
                Log.note("renderer: Quad.metal is missing from the bundle")
                return nil
            }
            library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
            let plain = PipelineKind()
            pipelines[plain] = try QuadRenderer.makePipeline(device: device, library: library, colorFormat: colorFormat,
                                                             depthFormat: depthFormat, eyeCount: eyeCount,
                                                             kind: plain, linearOutput: linearOutput)
        } catch {
            Log.note("renderer: \(error)")
            return nil
        }
        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
        self.sampler = sampler
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        // Bound when no frame is available yet so fragment texture slots are always valid.
        placeholder = device.makeTexture(descriptor: MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false))
    }

    /// Optional chroma-key settings for making a target color transparent.
    /// Toggling chroma keying on or off switches to another render pipeline, whereas
    /// updating the key color or thresholds takes effect on the next frame at no cost.
    public var chromaKey: ChromaKey?

    /// Returns the cached render pipeline for `kind`, compiling it if needed.
    private func pipeline(_ kind: PipelineKind) -> MTLRenderPipelineState? {
        if let made = pipelines[kind] { return made }
        do {
            let began = Uptime.nanoseconds
            let made = try QuadRenderer.makePipeline(device: device, library: library, colorFormat: colorFormat,
                                                     depthFormat: depthFormat, eyeCount: eyeCount,
                                                     kind: kind, linearOutput: linearOutput)
            pipelines[kind] = made
            Log.note(String(format: "renderer: built pipeline (gamma %.2f%@%@%@%@%@) in %.1f ms", kind.gamma,
                            kind.keyed ? ", chroma key" : "", kind.hostKey ? ", host key" : "",
                            kind.sampledLinear ? ", sampled as linear light" : "", kind.hasAlpha ? ", alpha plane" : "",
                            kind.feathered ? ", feathered" : "", Double(Uptime.nanoseconds &- began) / 1e6))
            // Prewarm the corresponding host chroma-key pipeline alongside the initial stream pipelines so
            // enabling room view does not stall rendering.
            if !kind.hostKey, !kind.hasAlpha {
                var host = kind
                host.hostKey = true
                host.keyed = false
                host.sampledLinear = false
                _ = pipeline(host)
            }
            return made
        } catch {
            Log.note("renderer: \(error)")
            return nil
        }
    }

    private static func makePipeline(device: MTLDevice, library: MTLLibrary, colorFormat: MTLPixelFormat,
                                     depthFormat: MTLPixelFormat, eyeCount: Int,
                                     kind: PipelineKind, linearOutput: Bool) throws -> MTLRenderPipelineState {
        // Populate function constants 0...6 matching Quad.metal.
        let constants = MTLFunctionConstantValues()
        var gamma = kind.gamma
        constants.setConstantValue(&gamma, type: .float, index: 1)
        for (index, flag) in [(0, kind.keyed), (2, kind.sampledLinear), (3, linearOutput), (4, kind.hasAlpha), (5, kind.hostKey),
                              (6, kind.feathered)] {
            var value = flag
            constants.setConstantValue(&value, type: .bool, index: index)
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.maxVertexAmplificationCount = eyeCount
        descriptor.vertexFunction = library.makeFunction(name: "vertexMain")
        descriptor.fragmentFunction = try library.makeFunction(name: "fragmentMain", constantValues: constants)
        descriptor.depthAttachmentPixelFormat = depthFormat
        let target = descriptor.colorAttachments[0]!
        target.pixelFormat = colorFormat
        // Dual-source blending: source 0 outputs premultiplied color/alpha to add,
        // and source 1 outputs coverage (`source1Alpha`). Blending RGB and alpha
        // identically produces the premultiplied alpha expected by mixed-immersion
        // compositors on visionOS: feathered fovea-to-base transitions stay opaque,
        // and only chroma-keyed or alpha-masked regions become transparent.
        target.isBlendingEnabled = true
        target.sourceRGBBlendFactor = .one
        target.destinationRGBBlendFactor = .oneMinusSource1Alpha
        target.sourceAlphaBlendFactor = .one
        target.destinationAlphaBlendFactor = .oneMinusSource1Alpha
        return try device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// Returns Metal's combined biplanar YCbCr pixel format for hardware
    /// YUV-to-RGB conversion in the sampler, if supported for `pixelFormat`.
    /// See also: https://github.com/WebKit/WebKit/blob/f86d3400c875519b3f3c368f1ea9a37ed8a1d11b/Source/WebGPU/WebGPU/BindGroup.mm#L43
    static func samplerConvertedFormat(for pixelFormat: OSType) -> MTLPixelFormat? {
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_Lossy_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_Lossy_420YpCbCr8BiPlanarFullRange:
            return MTLPixelFormat(rawValue: 500)     // YCBCR8_420_2P
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return MTLPixelFormat(rawValue: 505)     // YCBCR10_420_2P
        case kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange,
             kCVPixelFormatType_Lossy_420YpCbCr10PackedBiPlanarVideoRange:
            return MTLPixelFormat(rawValue: 508)     // YCBCR10_420_2P_PACKED
        default:
            return nil
        }
    }

    /// Wraps a decoded pixel buffer in a Metal texture. When `linear` is true, this selects the sRGB variant of
    /// the YCbCr format so the hardware sampler converts to linear light automatically; otherwise the sampler
    /// returns raw sRGB-encoded values.
    private func texture(for image: CVPixelBuffer, linear: Bool) -> CVMetalTexture? {
        let pixelFormat = CVPixelBufferGetPixelFormatType(image)
        if pixelFormat != reportedFormat {
            reportedFormat = pixelFormat
            let fourcc = String(bytes: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: pixelFormat >> $0) }, encoding: .ascii) ?? "?"
            Log.note("decoder output: '\(fourcc)' \(CVPixelBufferGetWidth(image))x\(CVPixelBufferGetHeight(image))")
        }
        guard var format = QuadRenderer.samplerConvertedFormat(for: pixelFormat) else {
            // The shader-conversion fallback is not written yet.
            return nil
        }
        // Each of these formats has an sRGB variant at rawValue + 20 that returns linear light.
        if linear, let variant = MTLPixelFormat(rawValue: format.rawValue + 20) { format = variant }
        var texture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, image, nil, format,
            CVPixelBufferGetWidthOfPlane(image, 0), CVPixelBufferGetHeightOfPlane(image, 0), 0, &texture)
        if texture == nil, !reportedTextureFailure {
            reportedTextureFailure = true
            Log.note("renderer: could not wrap the decoded frame as Metal format \(format.rawValue) (status \(status))")
        }
        return texture
    }

    /// Returns a cached 16-bit triangle index buffer for a `columns` x `rows` vertex grid.
    private func triangles(columns: Int, rows: Int) -> MTLBuffer? {
        let key = columns << 16 | rows
        if let made = triangleBuffers[key] { return made }
        let indices: [UInt16] = QuadMesh.gridIndices(columns: columns, rows: rows, topRightFirst: true)
        let made = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt16>.size, options: .storageModeShared)
        triangleBuffers[key] = made
        return made
    }

    /// Draw one eye's quads, in order, as seen from `view`.
    public func draw(_ quads: [Quad], of frame: DecodedFrame, from view: EyeView,
                     with encoder: MTLRenderCommandEncoder, commands: MTLCommandBuffer) {
        draw(eyes: [(quads, view)], of: frame, near: 0.05, far: 100, with: encoder, commands: commands)
    }

    /// Draws each eye's quads in a single render pass, pairing quad `i` across
    /// eyes in each draw call. The caller must configure viewports and vertex
    /// amplification on `encoder` beforehand. Pixel buffers from `frame` are
    /// retained until `commands` completes on the GPU. Solid-color quads render
    /// even when `frame` is `nil`, while textured quads are skipped without a frame.
    public func draw(eyes: [(quads: [Quad], view: EyeView)], of frame: DecodedFrame?, near: Float, far: Float,
                     with encoder: MTLRenderCommandEncoder, commands: MTLCommandBuffer) {
        guard !eyes.isEmpty, eyes.count <= 2 else { return }
        let encodingGamma = frame?.layout.encodingGamma ?? 1
        let hostKey = frame?.layout.hostKey
        // Only let the hardware sampler linearize the texture when the shader does not need the sRGB-encoded
        // values first. Host encoding gamma and host chroma keying both operate in sRGB space, so for those
        // frames we sample sRGB-encoded values and convert to linear light once in the fragment shader rather
        // than round-tripping between linear and sRGB.
        let sampledLinear = linearOutput && encodingGamma <= 1 && hostKey == nil
        let cvTextures = (frame?.images ?? []).map { texture(for: $0, linear: sampledLinear) }
        let pictures = cvTextures.map { $0.flatMap(CVMetalTextureGetTexture) }
        func picture(_ index: Int) -> MTLTexture? { pictures.indices.contains(index) ? pictures[index] : nil }
        if let depthState { encoder.setDepthStencilState(depthState) }
        encoder.setFragmentSamplerState(sampler, index: 0)
        // Match the chroma-key color space to the sampled texture values:
        // linear light when linearOutput is enabled, or encoded sRGB values otherwise.
        let keyColor = (linearOutput ? chromaKey?.linearColor : chromaKey?.color) ?? [0, 0, 0]
        let keyHSV = QuadRenderer.rgbToHSV(keyColor)
        let clientKeyColor = SIMD4<Float>(keyColor[0], keyColor[1], keyColor[2], 0)
        let clientKeyRange = SIMD2<Float>(chromaKey?.near ?? 0, chromaKey?.far ?? 1)
        // Host chroma keying overrides the client's chroma key for this frame.
        let dimNow = dimmer.step(dimming: hostKey?.dim == true)
        let hostKeyColor = hostKey.map { SIMD4<Float>($0.rgb[0], $0.rgb[1], $0.rgb[2], 2) }
        let hostKeyRange = hostKey.map { SIMD2<Float>($0.effectiveNoiseFloor, dimNow) }
        // Each eye can have a different quad layout or count (for example, when
        // eye-tracked foveation splits each eye's tiles differently). Each draw
        // call pairs one quad slot per eye; if one eye has fewer quads, its
        // remaining slots emit degenerate triangles.
        func quad(_ slot: Int, _ index: Int) -> Quad? {
            let quads = eyes[min(slot, eyes.count - 1)].quads
            return quads.indices.contains(index) ? quads[index] : nil
        }
        // Batch all quad vertices into a single buffer and record per-quad draw calls.
        struct Draw {
            var first: Int, columns: Int, rows: Int
            var style: StyleUniform
            var shown: [MTLTexture?], alphas: [MTLTexture?]
            var kind: PipelineKind
        }
        var vertices: [Float] = [], draws: [Draw] = []
        for index in 0..<(eyes.map { $0.quads.count }.max() ?? 0) {
            let pair = (0..<2).map { quad($0, index) }
            guard let style = pair[0] ?? pair[1] else { continue }
            // Color texture for each eye's quad at this index.
            let shown = pair.map { $0.flatMap { picture($0.picture) } }
            if style.fill == nil, zip(pair, shown).contains(where: { $0 != nil && $1 == nil }) { continue }
            // Optional alpha texture for each eye's quad when the frame carries separate alpha.
            let alphas = pair.map { $0?.alpha.flatMap { picture($0.picture) } }
            let hasAlpha = style.fill == nil && !zip(pair, alphas).contains(where: { $0 != nil && $1 == nil })
            // If either eye's quad has a depth grid, subdivide both eyes to the same grid
            // dimensions; any flat quad in the pair is bilinearly interpolated across its corners.
            let columns = pair.compactMap { $0?.grid?.columns }.max() ?? 1, rows = pair.compactMap { $0?.grid?.rows }.max() ?? 1
            let first = vertices.count / QuadRenderer.floatsPerVertex
            let vertexCount = (columns + 1) * (rows + 1)
            let invCols = 1 / Float(columns), invRows = 1 / Float(rows)
            let q0 = pair[0], q1 = pair[1]
            let eye0 = eyes[0], eye1 = eyes[min(1, eyes.count - 1)]
            let g0 = (q0?.grid?.columns == columns && q0?.grid?.rows == rows) ? q0?.grid : nil
            let g1 = (q1?.grid?.columns == columns && q1?.grid?.rows == rows) ? q1?.grid : nil
            let packed = [Float](unsafeUninitializedCapacity: vertexCount * QuadRenderer.floatsPerVertex) { buf, outCount in
                guard let dst = buf.baseAddress else { return }
                var write = 0
                var idx = 0
                for row in 0...rows {
                    let down = Float(row) * invRows
                    for column in 0...columns {
                        let across = Float(column) * invCols
                        var ahead0: Float = 1, ahead1: Float = 1
                        if let q0 {
                            let point: Vec3
                            if let g0 {
                                point = g0.points[idx]
                                ahead0 = g0.ahead[idx]
                            } else {
                                let top = q0.corners[0] * (1 - across) + q0.corners[1] * across
                                let bottom = q0.corners[2] * (1 - across) + q0.corners[3] * across
                                point = top * (1 - down) + bottom * down
                            }
                            let clip = eye0.view.frustum.project(point, from: eye0.view.eye, near: near, far: far, reversed: reversedDepth)
                            dst[write] = clip.x; dst[write + 1] = clip.y; dst[write + 2] = clip.z; dst[write + 3] = clip.w
                        } else {
                            dst[write] = 0; dst[write + 1] = 0; dst[write + 2] = 0; dst[write + 3] = 1
                        }
                        if let q1 {
                            let point: Vec3
                            if let g1 {
                                point = g1.points[idx]
                                ahead1 = g1.ahead[idx]
                            } else {
                                let top = q1.corners[0] * (1 - across) + q1.corners[1] * across
                                let bottom = q1.corners[2] * (1 - across) + q1.corners[3] * across
                                point = top * (1 - down) + bottom * down
                            }
                            let clip = eye1.view.frustum.project(point, from: eye1.view.eye, near: near, far: far, reversed: reversedDepth)
                            dst[write + 4] = clip.x; dst[write + 5] = clip.y; dst[write + 6] = clip.z; dst[write + 7] = clip.w
                        } else {
                            dst[write + 4] = 0; dst[write + 5] = 0; dst[write + 6] = 0; dst[write + 7] = 1
                        }
                        dst[write + 8] = q0.map { $0.atlasLeft + ($0.atlasRight - $0.atlasLeft) * across } ?? 0
                        dst[write + 9] = q0.map { $0.atlasTop + ($0.atlasBottom - $0.atlasTop) * down } ?? 0
                        dst[write + 10] = q1.map { $0.atlasLeft + ($0.atlasRight - $0.atlasLeft) * across } ?? 0
                        dst[write + 11] = q1.map { $0.atlasTop + ($0.atlasBottom - $0.atlasTop) * down } ?? 0
                        dst[write + 12] = q0?.alpha.map { $0.left + ($0.right - $0.left) * across } ?? 0
                        dst[write + 13] = q0?.alpha.map { $0.top + ($0.bottom - $0.top) * down } ?? 0
                        dst[write + 14] = q1?.alpha.map { $0.left + ($0.right - $0.left) * across } ?? 0
                        dst[write + 15] = q1?.alpha.map { $0.top + ($0.bottom - $0.top) * down } ?? 0
                        dst[write + 16] = across
                        dst[write + 17] = down
                        dst[write + 18] = ahead0
                        dst[write + 19] = ahead1
                        write += 20
                        idx += 1
                    }
                }
                outCount = write
            }
            vertices.append(contentsOf: packed)
            let fill = style.fill.map { SIMD4<Float>($0[0], $0[1], $0[2], $0[3]) } ?? .zero
            let uniform = StyleUniform(
                feather: style.feather, keyH: keyHSV.0, keyS: keyHSV.1, keyV: keyHSV.2,
                fill: fill,
                keyColor: style.fill == nil ? (hostKeyColor ?? clientKeyColor) : clientKeyColor,
                keyRange: style.fill == nil ? (hostKeyRange ?? clientKeyRange) : clientKeyRange
            )
            draws.append(Draw(first: first, columns: columns, rows: rows,
                              style: uniform,
                              shown: shown, alphas: alphas,
                              kind: PipelineKind(keyed: chromaKey != nil && hostKey == nil, gamma: encodingGamma,
                                                 sampledLinear: sampledLinear, hasAlpha: hasAlpha,
                                                 hostKey: hostKey != nil && style.fill == nil,
                                                 feathered: style.fill == nil && style.feather > 0)))
        }
        guard !vertices.isEmpty else { return }
        let vertexBytes = vertices.count * MemoryLayout<Float>.size
        var retainedBuffer: MTLBuffer?
        if vertexBytes <= 4096 {
            encoder.setVertexBytes(vertices, length: vertexBytes, index: 0)
        } else {
            let slot = vertexRingSlot
            vertexRingSlot = (vertexRingSlot + 1) % vertexRing.count
            if vertexRing[slot] == nil || vertexRing[slot]!.length < vertexBytes {
                vertexRing[slot] = device.makeBuffer(length: vertexBytes, options: .storageModeShared)
            }
            guard let buffer = vertexRing[slot] else { return }
            vertices.withUnsafeBytes { src in
                if let base = src.baseAddress { buffer.contents().copyMemory(from: base, byteCount: vertexBytes) }
            }
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            retainedBuffer = buffer
        }
        var bound: PipelineKind?
        for var draw in draws {
            guard let triangles = triangles(columns: draw.columns, rows: draw.rows) else { continue }
            if draw.kind != bound {
                guard let pipeline = pipeline(draw.kind) else { continue }
                encoder.setRenderPipelineState(pipeline)
                bound = draw.kind
            }
            encoder.setFragmentTexture(draw.shown[0] ?? placeholder, index: 0)
            encoder.setFragmentTexture(draw.shown[1] ?? placeholder, index: 1)
            encoder.setFragmentTexture(draw.alphas[0] ?? placeholder, index: 2)
            encoder.setFragmentTexture(draw.alphas[1] ?? placeholder, index: 3)
            encoder.setFragmentBytes(&draw.style, length: MemoryLayout<StyleUniform>.size, index: 0)
            // Metal offsets `vertex_id` by `baseVertex`, so every quad reuses 0-based grid indices.
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: draw.columns * draw.rows * 6, indexType: .uint16,
                                          indexBuffer: triangles, indexBufferOffset: 0, instanceCount: 1,
                                          baseVertex: draw.first, baseInstance: 0)
        }
        let images = frame?.images
        commands.addCompletedHandler { _ in _ = cvTextures; _ = images; _ = retainedBuffer }
    }
}

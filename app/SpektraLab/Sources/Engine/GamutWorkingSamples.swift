#if SPK_ENGINE
import Foundation
import Metal

extension GamutSampleGrid {
    /// The caller supplies the current full-render request, never a stamp inferred from the file.
    /// This reads the unadjusted working space only. Layer 2 needs its own pre-output signal.
    static func workingSamples(frameID: UUID, ask: FullRender.Ask, crop: Geometry) throws
        -> (width: Int, height: Int, values: [SIMD4<Float>], grid: GamutSampleGrid, turns: Int)? {
        guard !ask.stamp.isEmpty,
              ask.url.lastPathComponent == FullRender.fileName(frame: frameID, stamp: ask.stamp),
              let reader = FullRender.Reader(ask.url, stamp: ask.stamp) else { return nil }
        let h = reader.header
        guard h.tile == FullRender.tile,
              let grid = GamutSampleGrid(width: h.width, height: h.height, turnsAfter: h.turnsAfter, crop: crop)
        else { return nil }
        let side = h.tile
        let across = h.across(level: 0)
        var groups: [Int: [Int]] = [:]
        for (index, offset) in grid.offsets.enumerated() {
            let tile = (offset / h.width / side) * across + (offset % h.width / side)
            groups[tile, default: []].append(index)
        }
        var buffer = [UInt16](repeating: 0, count: side * side * 4)
        var values = [SIMD4<Float>](repeating: .zero, count: grid.offsets.count)
        for tile in groups.keys.sorted() {
            try Task.checkCancellation()
            let x = (tile % across) * side, y = (tile / across) * side
            try reader.region(level: 0, x: x, y: y, width: min(side, h.width - x), height: min(side, h.height - y),
                              into: &buffer, rowStride: side)
            for index in groups[tile, default: []] {
                let p = grid.offsets[index]
                let k = 4 * ((p / h.width - y) * side + (p % h.width - x))
                values[index] = SIMD4(Float(buffer[k]) / 65535, Float(buffer[k+1]) / 65535, Float(buffer[k+2]) / 65535, 1)
            }
        }
        return (grid.width, grid.height, values, grid, h.turnsAfter)
    }
}

enum GamutEditedSamples {
    // Sample the real export pass at the source coordinates, preserving the
    // full image's UVs for spatial controls. Stop before the file transform.
    static func page(_ values: [SIMD4<Float>], positions: [SIMD2<UInt32>], size: SIMD2<UInt32>,
                     device: MTLDevice, transform: SpkEngine.OutputTransformData,
                     edit: Adjustments, layers: FinishedLayers?, turns: Int) throws -> [SIMD4<Float>]? {
        guard !values.isEmpty, positions.count == values.count else { return nil }
        let lut = Layer2LUTPass.resolve(edit, device: device)
        if edit.lut?.acts == true && lut == nil { return nil }
        let local = try layers.map { l in
            Layer2LocalPass(l, planes: try l.planesBlocking(device: device), adjustments: edit,
                            matrix: l.matrix(turnsAfter: turns))
        }
        guard !Task.isCancelled,
              let state = try pipeline(device, lut: lut != nil, local: local != nil) else { return nil }
        let page = try OutputTransformer(device: device).setup(transform)
        let tables = edit.curves.tables()
        let bytes = values.count * MemoryLayout<SIMD4<Float>>.stride
        guard let input = device.makeBuffer(bytes: values, length: bytes),
              let points = device.makeBuffer(bytes: positions, length: positions.count * MemoryLayout<SIMD2<UInt32>>.stride),
              let curves = device.makeBuffer(bytes: tables, length: tables.count * 4),
              let output = device.makeBuffer(length: bytes, options: .storageModeShared),
              let queue = device.makeCommandQueue(), let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { return nil }
        var u = edit.uniforms()
        var dimensions = size
        encoder.setComputePipelineState(state)
        encoder.setBytes(page.uniforms, length: page.uniforms.count, index: 0)
        encoder.setBuffer(page.cmax, offset: 0, index: 1)
        encoder.setBuffer(output, offset: 0, index: 2)
        encoder.setBuffer(input, offset: 0, index: 3)
        encoder.setBuffer(points, offset: 0, index: 4)
        encoder.setBytes(&u, length: MemoryLayout<Layer2Uniforms>.stride, index: 5)
        encoder.setBuffer(curves, offset: 0, index: 6)
        encoder.setBytes(&dimensions, length: 8, index: 7)
        local?.bind(encoder, at: 8)
        lut?.bind(encoder, at: Layer2Export.lutIndex)
        encoder.dispatchThreads(MTLSize(width: values.count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: state.threadExecutionWidth, height: 1, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return nil }
        return Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: SIMD4<Float>.self), count: values.count))
    }

    private final class Pipelines: @unchecked Sendable {
        let cache = NSCache<NSString, AnyObject>()
    }
    private static let pipelines = Pipelines()

    private static func pipeline(_ device: MTLDevice, lut: Bool, local: Bool) throws -> MTLComputePipelineState? {
        let key = "\(device.registryID)-\(lut)-\(local)" as NSString
        if let state = pipelines.cache.object(forKey: key) as? MTLComputePipelineState { return state }
        var text = lut ? Layer2Kernel.lutDefine : ""
        text += OutputTransformer.source + "\n" + Layer2Kernel.functions
        if local { text += "\n" + Layer2Local.functions }
        text += "\n" + Layer2Export.kernels
        if local { text += "\n" + Layer2Export.localKernels + "\n#define SPK_GAMUT_LOCAL 1" }
        let library = try device.makeLibrary(source: text + "\n" + probe, options: Layer2Kernel.options())
        guard let function = library.makeFunction(name: "spkGamutPage") else { return nil }
        let state = try device.makeComputePipelineState(function: function)
        pipelines.cache.setObject(state, forKey: key)
        return state
    }

    static let probe = #"""
    kernel void spkGamutPage(constant OutputTransformUniforms &page [[buffer(0)]],
                            device const float *cmax [[buffer(1)]],
                            device float4 *out [[buffer(2)]],
                            device const float4 *src [[buffer(3)]],
                            device const uint2 *points [[buffer(4)]],
                            constant Layer2Uniforms &u [[buffer(5)]],
                            device const float *curves [[buffer(6)]],
                            constant uint2 &size [[buffer(7)]],
    #ifdef SPK_GAMUT_LOCAL
                            constant Layer2LocalBlock &L [[buffer(8)]],
                            L2_PLANE_PARAMS(9, 10, 11, 12, 13, 14, 15, 16),
    #endif
                            L2_LUT_ARGS(17, 18)
                            uint i [[thread_position_in_grid]]) {
    #ifdef SPK_GAMUT_LOCAL
        float3 p = l2ExportedLocal(src[i].rgb, points[i], size, page, cmax, page, cmax, u, curves, 1u, L, L2_PLANES L2_LUT_PASS);
    #else
        float3 p = l2Exported(src[i].rgb, points[i], size, page, cmax, page, cmax, u, curves, 1u L2_LUT_PASS);
    #endif
        out[i] = float4(p, 1);
    }
    """#
}
#endif

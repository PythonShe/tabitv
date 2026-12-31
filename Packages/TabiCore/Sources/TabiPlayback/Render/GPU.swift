import CoreVideo
import Foundation
import Metal

/// The Metal objects every stage shares.
final class GPU: @unchecked Sendable {
    static let shared = GPU()

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let library: any MTLLibrary
    private let textureCache: CVMetalTextureCache

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeDefaultLibrary(bundle: .module) else { return nil }
        self.device = device
        self.queue = queue
        self.library = library
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { return nil }
        textureCache = cache
    }

    func computePipeline(_ name: String) -> (any MTLComputePipelineState)? {
        library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
    }

    /// Luma and chroma planes as textures. Keep the returned planes alive
    /// until the GPU is done with them.
    func planes(of buffer: CVPixelBuffer, usage: MTLTextureUsage = .shaderRead) -> PlaneTextures? {
        guard CVPixelBufferGetPlaneCount(buffer) == 2 else { return nil }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let wide = PixelBufferPool.isTenBit(format) || PixelBufferPool.isCompressedTenBit(format)
        let attributes = [kCVMetalTextureUsage: usage.rawValue] as CFDictionary
        var made: [CVMetalTexture] = []
        for plane in 0 ..< 2 {
            var texture: CVMetalTexture?
            let pixel: MTLPixelFormat = plane == 0 ? (wide ? .r16Unorm : .r8Unorm) : (wide ? .rg16Unorm : .rg8Unorm)
            CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, buffer, attributes, pixel,
                CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &texture
            )
            guard let texture else { return nil }
            made.append(texture)
        }
        guard let luma = CVMetalTextureGetTexture(made[0]), let chroma = CVMetalTextureGetTexture(made[1]) else { return nil }
        return PlaneTextures(luma: luma, chroma: chroma, owners: made, buffer: buffer)
    }
}

final class PlaneTextures: @unchecked Sendable {
    let luma: any MTLTexture
    let chroma: any MTLTexture
    private let owners: [CVMetalTexture]
    private let buffer: CVPixelBuffer

    init(luma: any MTLTexture, chroma: any MTLTexture, owners: [CVMetalTexture], buffer: CVPixelBuffer) {
        self.luma = luma
        self.chroma = chroma
        self.owners = owners
        self.buffer = buffer
    }
}

extension PixelBufferPool {
    static func isCompressedTenBit(_ format: OSType) -> Bool {
        [kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange].contains(format)
    }
}

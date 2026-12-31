import CoreMedia
import CoreVideo
import CTabiFFmpeg

/// How to turn the samples of a frame into light.
struct ColorInfo: Sendable, Hashable {
    enum Matrix: UInt32, Sendable { case bt601, bt709, bt2020 }
    enum Transfer: UInt32, Sendable { case sdr, hlg, pq }

    var matrix = Matrix.bt709
    var wideGamut = false
    var transfer = Transfer.sdr
    var fullRange = false

    static let hd = ColorInfo()

    /// Broadcasts often leave the colour description out; the picture size
    /// then says which standard applies.
    init(matrix: Matrix = .bt709, wideGamut: Bool = false, transfer: Transfer = .sdr, fullRange: Bool = false) {
        self.matrix = matrix
        self.wideGamut = wideGamut
        self.transfer = transfer
        self.fullRange = fullRange
    }

    init(frame: UnsafePointer<AVFrame>) {
        let f = frame.pointee
        matrix = switch f.colorspace {
        case AVCOL_SPC_BT709: .bt709
        case AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M, AVCOL_SPC_SMPTE240M, AVCOL_SPC_FCC: .bt601
        case AVCOL_SPC_BT2020_NCL, AVCOL_SPC_BT2020_CL: .bt2020
        default: f.height <= 576 ? .bt601 : .bt709
        }
        wideGamut = f.color_primaries == AVCOL_PRI_BT2020
        transfer = switch f.color_trc {
        case AVCOL_TRC_ARIB_STD_B67: .hlg
        case AVCOL_TRC_SMPTE2084: .pq
        default: .sdr
        }
        fullRange = f.color_range == AVCOL_RANGE_JPEG
    }

    init(pixelBuffer: CVPixelBuffer) {
        func attachment(_ key: CFString) -> String? { CVBufferCopyAttachment(pixelBuffer, key, nil) as? String }
        matrix = switch attachment(kCVImageBufferYCbCrMatrixKey) {
        case String(kCVImageBufferYCbCrMatrix_ITU_R_601_4): .bt601
        case String(kCVImageBufferYCbCrMatrix_ITU_R_2020): .bt2020
        case .some: .bt709
        case nil: CVPixelBufferGetHeight(pixelBuffer) <= 576 ? .bt601 : .bt709
        }
        wideGamut = attachment(kCVImageBufferColorPrimariesKey) == String(kCVImageBufferColorPrimaries_ITU_R_2020)
        transfer = switch attachment(kCVImageBufferTransferFunctionKey) {
        case String(kCVImageBufferTransferFunction_ITU_R_2100_HLG): .hlg
        case String(kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ): .pq
        default: .sdr
        }
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    }

    /// Writes the description back so that PiP and VideoToolbox agree with us.
    func attach(to buffer: CVPixelBuffer) {
        let matrix: CFString = switch matrix {
        case .bt601: kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case .bt709: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case .bt2020: kCVImageBufferYCbCrMatrix_ITU_R_2020
        }
        let transfer: CFString = switch transfer {
        case .sdr: kCVImageBufferTransferFunction_ITU_R_709_2
        case .hlg: kCVImageBufferTransferFunction_ITU_R_2100_HLG
        case .pq: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        }
        let primaries = wideGamut ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
    }
}

/// A decoded picture. Interlaced pictures hold both fields, woven.
struct VideoFrame: @unchecked Sendable {
    var pixelBuffer: CVPixelBuffer
    var pts: TimeInterval
    var duration: TimeInterval
    var isInterlaced = false
    var isTopFieldFirst = true
    /// Width over height of the picture as it should be seen. Japanese
    /// terrestrial video is 1440x1080 shown as 16:9.
    var displayAspect: Double
    var color: ColorInfo
    /// Went through super resolution, which leaves nothing for another scaler
    /// to sharpen.
    var isEnlarged = false

    var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
    var height: Int { CVPixelBufferGetHeight(pixelBuffer) }
    var isTenBit: Bool {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        return PixelBufferPool.isTenBit(format) || PixelBufferPool.isCompressedTenBit(format)
    }
}

/// Reuses pixel buffers of one size at a time.
final class PixelBufferPool: @unchecked Sendable {
    private struct Key: Equatable { var width, height: Int; var format: OSType }
    private let lock = NSLock()
    private var key: Key?
    private var pool: CVPixelBufferPool?

    static func isTenBit(_ format: OSType) -> Bool {
        [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange].contains(format)
    }

    static func format(tenBit: Bool, fullRange: Bool) -> OSType {
        switch (tenBit, fullRange) {
        case (false, false): kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case (false, true): kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case (true, false): kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case (true, true): kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        }
    }

    func make(width: Int, height: Int, format: OSType, extra: [String: Any] = [:]) -> CVPixelBuffer? {
        lock.withLock {
            let wanted = Key(width: width, height: height, format: format)
            if key != wanted {
                var attributes: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: format,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                ]
                attributes.merge(extra) { _, new in new }
                pool = nil
                CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
                key = wanted
            }
            guard let pool else { return nil }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            return buffer
        }
    }
}

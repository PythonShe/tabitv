import CoreGraphics
import CTabiFFmpeg
import Foundation

/// Japanese broadcast captions (ARIB STD-B24): placed where the broadcaster
/// put them, with colours, furigana and custom glyphs.
final class ARIBCaptions {
    private let context: OpaquePointer
    private let decoder: OpaquePointer
    private let renderer: OpaquePointer
    private var size = CGSize.zero
    private var shownPTS: Int64?

    init?() {
        guard let context = aribcc_context_alloc() else { return nil }
        guard let decoder = aribcc_decoder_alloc(context), let renderer = aribcc_renderer_alloc(context) else {
            aribcc_context_free(context)
            return nil
        }
        self.context = context
        self.decoder = decoder
        self.renderer = renderer
        guard aribcc_decoder_initialize(decoder, ARIBCC_ENCODING_SCHEME_AUTO, ARIBCC_CAPTIONTYPE_CAPTION,
                                        ARIBCC_PROFILE_A, ARIBCC_LANGUAGEID_FIRST),
              aribcc_renderer_initialize(renderer, ARIBCC_CAPTIONTYPE_CAPTION, ARIBCC_FONTPROVIDER_TYPE_AUTO,
                                         ARIBCC_TEXTRENDERER_TYPE_AUTO) else { return nil }
        // The rounded gothic every Japanese television uses.
        let fonts: [String] = ["Hiragino Maru Gothic ProN", "Hiragino Sans"]
        let names = fonts.map { strdup($0)! }
        defer { names.forEach { free($0) } }
        var families: [UnsafePointer<CChar>?] = names.map { UnsafePointer($0) }
        _ = aribcc_renderer_set_default_font_family(renderer, &families, families.count, true)
        aribcc_renderer_set_stroke_width(renderer, 1.5)
        aribcc_renderer_set_merge_region_images(renderer, true)
        aribcc_renderer_set_storage_policy(renderer, ARIBCC_CAPTION_STORAGE_POLICY_MINIMUM, 0)
    }

    deinit {
        aribcc_renderer_free(renderer)
        aribcc_decoder_free(decoder)
        aribcc_context_free(context)
    }

    func flush() {
        aribcc_decoder_flush(decoder)
        aribcc_renderer_flush(renderer)
        shownPTS = nil
    }

    /// Draws at the size of the picture on screen, so text stays sharp.
    /// Returns true when what is showing must be drawn again.
    func setSize(_ new: CGSize) -> Bool {
        guard new != size, new.width >= 16, new.height >= 16 else { return false }
        size = new
        _ = aribcc_renderer_set_frame_size(renderer, Int32(new.width), Int32(new.height))
        return shownPTS != nil
    }

    struct Output {
        var overlays: [Overlay]
        var start: TimeInterval
        /// Nil until the broadcaster clears it.
        var duration: TimeInterval?
    }

    func decode(_ packet: MediaPacket) -> Output? {
        guard size != .zero, let data = packet.raw.pointee.data else { return nil }
        let pts = Int64(packet.pts * 1000)
        var caption = aribcc_caption_t()
        guard aribcc_decoder_decode(decoder, data, packet.size, pts, &caption) == ARIBCC_DECODE_STATUS_GOT_CAPTION else { return nil }
        defer { aribcc_caption_cleanup(&caption) }
        guard aribcc_renderer_append_caption(renderer, &caption) else { return nil }
        shownPTS = pts
        return render()
    }

    func render() -> Output? {
        guard let pts = shownPTS else { return nil }
        var result = aribcc_render_result_t()
        let status = aribcc_renderer_render(renderer, pts, &result)
        guard status != ARIBCC_RENDER_STATUS_ERROR else { return nil }
        defer { aribcc_render_result_cleanup(&result) }
        var overlays: [Overlay] = []
        for i in 0 ..< Int(result.image_count) {
            let image = result.images[i]
            guard let bitmap = image.bitmap, let picture = Self.image(bitmap, Int(image.width), Int(image.height), Int(image.stride)) else { continue }
            overlays.append(Overlay(image: picture, rect: CGRect(
                x: Double(image.dst_x) / size.width, y: Double(image.dst_y) / size.height,
                width: Double(image.width) / size.width, height: Double(image.height) / size.height
            )))
        }
        let endless = result.duration == Int64.max || result.duration <= 0
        return Output(overlays: overlays, start: TimeInterval(pts) / 1000,
                      duration: endless ? nil : TimeInterval(result.duration) / 1000)
    }

    static func image(_ bitmap: UnsafePointer<UInt8>, _ width: Int, _ height: Int, _ stride: Int) -> CGImage? {
        guard width > 0, height > 0, let provider = CGDataProvider(data: Data(bytes: bitmap, count: stride * height) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

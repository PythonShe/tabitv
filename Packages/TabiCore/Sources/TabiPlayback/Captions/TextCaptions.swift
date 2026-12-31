import CoreGraphics
import CoreText
import CTabiFFmpeg
import Foundation
import MediaAccessibility

/// Draws plain caption text the way the user set captions up in System
/// Settings.
enum CaptionText {
    static func overlay(_ text: String, size: CGSize) -> Overlay? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, size.width >= 16, size.height >= 16 else { return nil }
        let relative = MACaptionAppearanceGetRelativeCharacterSize(.user, nil)
        let points = size.height * 0.052 * max(0.5, min(2, relative))
        let base = MACaptionAppearanceCopyFontDescriptorForStyle(.user, nil, .default).takeRetainedValue()
        let font = CTFontCreateWithFontDescriptor(base, points, nil)
        let color = MACaptionAppearanceCopyForegroundColor(.user, nil).takeRetainedValue()

        var alignment = CTTextAlignment.center
        let paragraph = withUnsafeBytes(of: &alignment) { bytes in
            CTParagraphStyleCreate([CTParagraphStyleSetting(spec: .alignment, valueSize: bytes.count, value: bytes.baseAddress!)], 1)
        }
        func string(stroke: Bool) -> CFAttributedString {
            var attributes: [CFString: Any] = [
                kCTFontAttributeName: font, kCTForegroundColorAttributeName: color, kCTParagraphStyleAttributeName: paragraph,
            ]
            if stroke {
                attributes[kCTStrokeWidthAttributeName] = 14
                attributes[kCTStrokeColorAttributeName] = CGColor(gray: 0, alpha: 0.9)
            }
            return CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)
        }
        let setter = CTFramesetterCreateWithAttributedString(string(stroke: false))
        let limit = CGSize(width: size.width * 0.84, height: size.height * 0.5)
        var fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, limit, nil)
        fit.width = ceil(fit.width) + 2
        fit.height = ceil(fit.height) + 2
        let pad = ceil(points * 0.35)
        let width = Int(fit.width + pad * 2), height = Int(fit.height + pad * 2)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setLineJoin(.round)
        let path = CGPath(rect: CGRect(x: pad, y: pad, width: fit.width, height: fit.height), transform: nil)
        for stroke in [true, false] {
            let setter = CTFramesetterCreateWithAttributedString(string(stroke: stroke))
            CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), path, nil), context)
        }
        guard let image = context.makeImage() else { return nil }
        let rect = CGRect(x: (size.width - Double(width)) / 2 / size.width,
                          y: 1 - (Double(height) - pad) / size.height - 0.06,
                          width: Double(width) / size.width, height: Double(height) / size.height)
        return Overlay(image: image, rect: rect)
    }

    /// The words of the cues in one sample of a WebVTT track, which is a row
    /// of `vttc` boxes with the text in their `payl`.
    static func cues(inWebVTTSample data: Data) -> [String] {
        func boxes(_ data: Data) -> [(type: String, body: Data)] {
            var result: [(String, Data)] = [], rest = data
            while rest.count >= 8 {
                let size = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard size >= 8, size <= rest.count else { break }
                result.append((String(decoding: rest.dropFirst(4).prefix(4), as: UTF8.self), rest.prefix(size).dropFirst(8)))
                rest = rest.dropFirst(size)
            }
            return result
        }
        return boxes(data).filter { $0.type == "vttc" }.compactMap { cue in
            guard let text = boxes(cue.body).first(where: { $0.type == "payl" }) else { return nil }
            return plain(webVTT: String(decoding: text.body, as: UTF8.self))
        }.filter { !$0.isEmpty }
    }

    /// Without tags for voices, rubies and colors. The reading in a ruby
    /// goes with its tag, or it would follow the word it belongs over.
    static func plain(webVTT text: String) -> String {
        var text = text.replacing(/<rt[^>]*>.*?<\/rt>/.dotMatchesNewlines(), with: "").replacing(/<[^>]*>/, with: "")
        for (name, character) in [("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", "\u{A0}"), ("&lrm;", ""), ("&rlm;", ""), ("&amp;", "&")] { text = text.replacing(name, with: character) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The words of an ASS event line, without its nine fields and styling.
    static func plain(ass line: String) -> String {
        let fields = line.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
        var text = fields.count == 9 ? String(fields[8]) : line
        text = text.replacing(/\{[^}]*\}/, with: "")
        return text.replacing("\\N", with: "\n").replacing("\\n", with: "\n").replacing("\\h", with: " ")
    }
}

/// Every caption format FFmpeg decodes: SubRip, WebVTT, ASS, DVB, PGS.
final class SubtitleDecoder {
    struct Output {
        var overlays: [Overlay]
        var start: TimeInterval
        var duration: TimeInterval?
        var isBitmap: Bool
    }

    private var context: UnsafeMutablePointer<AVCodecContext>?
    private var parameters: CodecParameters?

    deinit { avcodec_free_context(&context) }

    func flush() { if let context { avcodec_flush_buffers(context) } }

    func decode(_ packet: MediaPacket, size: CGSize) -> Output? {
        if packet.parameters !== parameters {
            parameters = packet.parameters
            avcodec_free_context(&context)
            guard let codec = avcodec_find_decoder(packet.parameters.raw.pointee.codec_id), let made = avcodec_alloc_context3(codec) else { return nil }
            context = made
            avcodec_parameters_to_context(made, packet.parameters.raw)
            made.pointee.pkt_timebase = packet.parameters.timeBase
            if avcodec_open2(made, codec, nil) < 0 { avcodec_free_context(&context) }
        }
        guard let context else { return nil }
        var subtitle = AVSubtitle()
        var got: Int32 = 0
        guard avcodec_decode_subtitle2(context, &subtitle, &got, packet.raw) >= 0, got != 0 else { return nil }
        defer { avsubtitle_free(&subtitle) }
        var overlays: [Overlay] = []
        var lines: [String] = []
        var isBitmap = false
        for i in 0 ..< Int(subtitle.num_rects) {
            guard let rect = subtitle.rects[i]?.pointee else { continue }
            if rect.type == SUBTITLE_BITMAP {
                isBitmap = true
                let plane = CGSize(width: Double(context.pointee.width > 0 ? context.pointee.width : 720),
                                   height: Double(context.pointee.height > 0 ? context.pointee.height : 576))
                if let overlay = bitmap(rect, plane: plane) { overlays.append(overlay) }
            } else if let ass = rect.ass {
                lines.append(CaptionText.plain(ass: String(cString: ass)))
            } else if let text = rect.text {
                lines.append(String(cString: text))
            }
        }
        if subtitle.num_rects == 0 { isBitmap = true }
        if let text = CaptionText.overlay(lines.joined(separator: "\n"), size: size) { overlays.append(text) }
        let shown = subtitle.end_display_time > 0 && subtitle.end_display_time < 60_000 ? TimeInterval(subtitle.end_display_time) / 1000 : nil
        return Output(overlays: overlays, start: packet.pts + TimeInterval(subtitle.start_display_time) / 1000,
                      duration: shown ?? (packet.duration > 0 ? packet.duration : nil), isBitmap: isBitmap)
    }

    private func bitmap(_ rect: AVSubtitleRect, plane: CGSize) -> Overlay? {
        guard rect.w > 0, rect.h > 0, let indexes = rect.data.0, let palette = rect.data.1 else { return nil }
        let width = Int(rect.w), height = Int(rect.h), stride = Int(rect.linesize.0)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width {
                // Palette entries are native-endian ARGB.
                let p = Int(indexes[y * stride + x]) * 4, o = (y * width + x) * 4
                pixels[o] = palette[p + 2]
                pixels[o + 1] = palette[p + 1]
                pixels[o + 2] = palette[p]
                pixels[o + 3] = palette[p + 3]
            }
        }
        guard let image = ARIBCaptions.image(pixels, width, height, width * 4) else { return nil }
        return Overlay(image: image, rect: CGRect(x: Double(rect.x) / plane.width, y: Double(rect.y) / plane.height,
                                                  width: Double(width) / plane.width, height: Double(height) / plane.height))
    }
}

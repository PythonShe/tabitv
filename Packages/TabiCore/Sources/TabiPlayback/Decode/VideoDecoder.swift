import CTabiFFmpeg
import CoreVideo
import Foundation

/// Decodes video in hardware where the Mac can, in software elsewhere.
///
/// MPEG-2 and interlaced H.264, which is most Japanese broadcast video,
/// always take the software path: Apple silicon has no decoder for either,
/// and 1080i costs a few percent of one core.
final class VideoDecoder {
    private var context: UnsafeMutablePointer<AVCodecContext>?
    private var parameters: CodecParameters?
    private let frame = av_frame_alloc()!
    private var scaler: UnsafeMutablePointer<SwsContext>?
    private let pool = PixelBufferPool()
    private var hardwareFailures = 0
    private var usesHardware = true
    private var hasCleanFrame = false
    private var lastPTS: TimeInterval?

    /// Hardware was asked for; `decodesInHardware` says whether it took it.
    private var isHardware = false
    private(set) var decodesInHardware = false
    /// Japanese broadcasts leave the colour description out and mean BT.709
    /// at every size.
    var assumesHDColor = false

    init() {}

    deinit {
        avcodec_free_context(&context)
        var f: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&f)
        sws_freeContext(scaler)
    }

    func flush() {
        if let context { avcodec_flush_buffers(context) }
        hasCleanFrame = false
        lastPTS = nil
    }

    /// Decodes one packet; nil drains what the decoder still holds.
    func decode(_ packet: MediaPacket?, output: (VideoFrame) -> Void) throws(StreamError) {
        if let new = packet?.parameters, new !== parameters {
            if context == nil || parameters.map(new.needsNewDecoder(comparedTo:)) ?? true {
                if context != nil { drain(output) }
                parameters = new
                try open()
            }
        }
        if let packet, isHardware, packet.isKey, isInterlacedH264(packet) {
            drain(output)
            usesHardware = false
            try open()
        }
        guard let context else { return }
        guard let packet else {
            drain(output)
            return
        }
        // The decoder reorders pictures, so timeline times ride along on the
        // packet in microseconds.
        packet.raw.pointee.pts = Int64(packet.pts * 1e6)
        packet.raw.pointee.dts = Int64(packet.dts * 1e6)
        packet.raw.pointee.duration = Int64(packet.duration * 1e6)
        var status = avcodec_send_packet(context, packet.raw)
        if status == TABI_ERROR_AGAIN {
            receive(output)
            status = avcodec_send_packet(context, packet.raw)
        }
        if status < 0, status != TABI_ERROR_INVALID { try noteFailure() }
        if receive(output) < 0 { try noteFailure() }
    }

    private func open() throws(StreamError) {
        avcodec_free_context(&context)
        guard let parameters, let codec = avcodec_find_decoder(parameters.raw.pointee.codec_id),
              let made = avcodec_alloc_context3(codec) else { throw .unsupported }
        context = made
        avcodec_parameters_to_context(made, parameters.raw)
        made.pointee.pkt_timebase = AVRational(num: 1, den: 1_000_000)
        made.pointee.framerate = parameters.frameRate
        isHardware = usesHardware && tabi_enable_videotoolbox(made) >= 0
        // Frame threads add a frame of delay each; four keep 4K HEVC in
        // software watchable without making channel changes slow.
        made.pointee.thread_count = 4
        made.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
        if avcodec_open2(made, codec, nil) < 0 { throw .unsupported }
    }

    private func isInterlacedH264(_ packet: MediaPacket) -> Bool {
        guard let parameters, parameters.raw.pointee.codec_id == AV_CODEC_ID_H264 else { return false }
        if let data = packet.raw.pointee.data,
           let answer = H264SPS.allowsInterlace(in: UnsafeRawBufferPointer(start: data, count: packet.size)) { return answer }
        guard let extra = parameters.raw.pointee.extradata else { return false }
        return H264SPS.allowsInterlace(avcC: UnsafeRawBufferPointer(start: extra, count: Int(parameters.raw.pointee.extradata_size))) ?? false
    }

    private func noteFailure() throws(StreamError) {
        hardwareFailures += 1
        if usesHardware, isHardware, hardwareFailures > 8 {
            usesHardware = false
            hasCleanFrame = false
            try open()
        }
    }

    private func drain(_ output: (VideoFrame) -> Void) {
        guard let context else { return }
        avcodec_send_packet(context, nil)
        receive(output)
        avcodec_flush_buffers(context)
    }

    @discardableResult
    private func receive(_ output: (VideoFrame) -> Void) -> Int32 {
        guard let context else { return 0 }
        while true {
            let status = avcodec_receive_frame(context, frame)
            if status == TABI_ERROR_AGAIN || status == TABI_ERROR_EOF { return 0 }
            if status < 0 { return status }
            defer { av_frame_unref(frame) }
            hardwareFailures = 0
            let corrupt = frame.pointee.flags & AV_FRAME_FLAG_CORRUPT != 0
            // Joining mid-broadcast gives pictures with missing references.
            // Hide those, but once playing prefer a damaged picture to a gap.
            if corrupt, !hasCleanFrame { continue }
            hasCleanFrame = true
            if let made = makeFrame() { output(made) }
        }
    }

    private func makeFrame() -> VideoFrame? {
        let f = frame.pointee
        let buffer: CVPixelBuffer
        if let hardware = tabi_frame_pixel_buffer(frame) {
            buffer = hardware.takeUnretainedValue()
            decodesInHardware = true
        } else {
            guard let copied = copyToPixelBuffer() else { return nil }
            buffer = copied
            decodesInHardware = false
        }
        var color = ColorInfo(frame: frame)
        if assumesHDColor, f.colorspace == AVCOL_SPC_UNSPECIFIED { color.matrix = .bt709 }
        color.attach(to: buffer)
        if color.transfer == .pq { attachLightLevels(to: buffer) }

        let rate = context.map { av_q2d($0.pointee.framerate) } ?? 0
        var duration = TimeInterval(f.duration) / 1e6
        if duration <= 0 || duration > 0.2 { duration = rate > 1 && rate < 121 ? 1 / rate : 1 / 29.97 }
        let stamp = f.best_effort_timestamp
        let pts = stamp != TABI_NOPTS ? TimeInterval(stamp) / 1e6 : (lastPTS ?? 0) + duration
        lastPTS = pts

        let sar = f.sample_aspect_ratio
        let ratio = sar.num > 0 && sar.den > 0 ? av_q2d(sar) : 1
        return VideoFrame(
            pixelBuffer: buffer, pts: pts, duration: duration,
            isInterlaced: f.flags & AV_FRAME_FLAG_INTERLACED != 0,
            isTopFieldFirst: f.flags & AV_FRAME_FLAG_TOP_FIELD_FIRST != 0,
            displayAspect: Double(f.width) * ratio / Double(max(1, f.height)),
            color: color
        )
    }

    /// What the picture was mastered for, in the layout of the video standards
    /// that CoreVideo expects: big-endian, green before blue before red.
    private func attachLightLevels(to buffer: CVPixelBuffer) {
        func bytes<T: FixedWidthInteger>(_ values: [T]) -> Data { values.reduce(into: Data()) { d, v in withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) } } }
        func units(_ r: AVRational, _ per: Double) -> Double { r.den == 0 ? 0 : (av_q2d(r) * per).rounded() }
        if let data = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA)?.pointee.data {
            let m = UnsafeRawPointer(data).load(as: AVMasteringDisplayMetadata.self), p = m.display_primaries
            if m.has_primaries != 0, m.has_luminance != 0 {
                let points = [p.1.0, p.1.1, p.2.0, p.2.1, p.0.0, p.0.1, m.white_point.0, m.white_point.1].map { UInt16(clamping: Int(units($0, 50_000))) }
                let light = [m.max_luminance, m.min_luminance].map { UInt32(clamping: Int(units($0, 10_000))) }
                CVBufferSetAttachment(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, (bytes(points) + bytes(light)) as CFData, .shouldPropagate)
            }
        }
        if let data = av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL)?.pointee.data {
            let l = UnsafeRawPointer(data).load(as: AVContentLightMetadata.self)
            CVBufferSetAttachment(buffer, kCVImageBufferContentLightLevelInfoKey, bytes([UInt16(clamping: l.MaxCLL), UInt16(clamping: l.MaxFALL)]) as CFData, .shouldPropagate)
        }
    }

    private func copyToPixelBuffer() -> CVPixelBuffer? {
        let f = frame.pointee
        let source = AVPixelFormat(f.format)
        guard let description = av_pix_fmt_desc_get(source) else { return nil }
        let tenBit = description.pointee.comp.0.depth > 8
        let format = PixelBufferPool.format(tenBit: tenBit, fullRange: f.color_range == AVCOL_RANGE_JPEG)
        guard let buffer = pool.make(width: Int(f.width), height: Int(f.height), format: format) else { return nil }
        let target = tenBit ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12
        scaler = sws_getCachedContext(scaler, f.width, f.height, source, f.width, f.height, target,
                                      Int32(SWS_POINT.rawValue), nil, nil, nil)
        guard let scaler else { return nil }
        // Same range in and out; the shader does all colour conversion.
        let coefficients = sws_getCoefficients(Int32(SWS_CS_ITU709))
        let range: Int32 = f.color_range == AVCOL_RANGE_JPEG ? 1 : 0
        sws_setColorspaceDetails(scaler, coefficients, range, coefficients, range, 0, 1 << 16, 1 << 16)

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        var planes: [UnsafeMutablePointer<UInt8>?] = [nil, nil, nil, nil]
        var strides: [Int32] = [0, 0, 0, 0]
        for i in 0 ..< 2 {
            planes[i] = CVPixelBufferGetBaseAddressOfPlane(buffer, i)?.assumingMemoryBound(to: UInt8.self)
            strides[i] = Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, i))
        }
        let status = withUnsafeBytes(of: f.data) { data in
            withUnsafeBytes(of: f.linesize) { lines in
                data.withMemoryRebound(to: UnsafePointer<UInt8>?.self) { data in
                    sws_scale(scaler, data.baseAddress!, lines.assumingMemoryBound(to: Int32.self).baseAddress!,
                              0, f.height, planes, strides)
                }
            }
        }
        return status > 0 ? buffer : nil
    }
}

import CoreMedia
import CTabiFFmpeg
import Foundation

/// Decoded sound: interleaved 32-bit float in Core Audio channel order.
struct AudioChunk: @unchecked Sendable {
    var samples: [Float]
    var channels: Int
    var sampleRate: Int
    var pts: TimeInterval
    /// Left and right are two separate programmes, not stereo.
    var isDualMono = false
    var frames: Int { samples.count / max(1, channels) }
    var duration: TimeInterval { TimeInterval(frames) / TimeInterval(sampleRate) }
}

final class AudioDecoder {
    private var context: UnsafeMutablePointer<AVCodecContext>?
    private var parameters: CodecParameters?
    private var resampler: OpaquePointer?
    private var inputLayout = AVChannelLayout()
    private var inputFormat: Int32 = -1
    private var inputRate: Int32 = 0
    private var outputChannels = 0
    private let frame = av_frame_alloc()!
    private var nextPTS: TimeInterval?
    private var isUnmappedADTS = false
    /// Which half of a bilingual track to play. Read per frame, so switching
    /// needs no decoder restart.
    var dualMono = MediaTrack.DualMono.main

    init() {}

    deinit {
        avcodec_free_context(&context)
        swr_free(&resampler)
        av_channel_layout_uninit(&inputLayout)
        var f: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&f)
    }

    func flush() {
        if let context { avcodec_flush_buffers(context) }
        nextPTS = nil
    }

    func decode(_ packet: MediaPacket?, output: (AudioChunk) -> Void) throws(StreamError) {
        if let new = packet?.parameters, new !== parameters, context == nil || parameters.map(new.needsNewDecoder(comparedTo:)) ?? true {
            parameters = new
            try open()
        }
        guard let context else { return }
        if let packet {
            if parameters?.raw.pointee.codec_id == AV_CODEC_ID_AAC, av_packet_make_writable(packet.raw) >= 0,
               let data = packet.raw.pointee.data, packet.size > 9 {
                let bytes = UnsafeMutableRawBufferPointer(start: data, count: packet.size)
                if bytes[0] == 0xFF, bytes[1] & 0xF0 == 0xF0 {
                    isUnmappedADTS = DualMono.channelConfiguration(bytes) == 0
                    DualMono.repair(bytes)
                }
            }
            packet.raw.pointee.pts = Int64(packet.pts * 1e6)
            packet.raw.pointee.dts = packet.raw.pointee.pts
        }
        avcodec_send_packet(context, packet?.raw)
        while avcodec_receive_frame(context, frame) >= 0 {
            if let chunk = convert() { output(chunk) }
            av_frame_unref(frame)
        }
        if packet == nil { avcodec_flush_buffers(context) }
    }

    private func open() throws(StreamError) {
        avcodec_free_context(&context)
        guard let parameters, let codec = avcodec_find_decoder(parameters.raw.pointee.codec_id),
              let made = avcodec_alloc_context3(codec) else { throw .unsupported }
        context = made
        avcodec_parameters_to_context(made, parameters.raw)
        made.pointee.pkt_timebase = AVRational(num: 1, den: 1_000_000)
        made.pointee.thread_count = 1
        var options: OpaquePointer?
        av_dict_set(&options, "dual_mono_mode", "both", 0)
        defer { av_dict_free(&options) }
        if avcodec_open2(made, codec, &options) < 0 { throw .unsupported }
    }

    private func convert() -> AudioChunk? {
        let f = frame.pointee
        let channels = Int(f.ch_layout.nb_channels)
        guard f.nb_samples > 0, f.sample_rate > 0, channels > 0 else { return nil }
        // A programme can switch between stereo and 5.1 without warning.
        let changed = inputFormat != f.format || inputRate != f.sample_rate
            || av_channel_layout_compare(&inputLayout, &frame.pointee.ch_layout) != 0
        if changed || resampler == nil {
            outputChannels = channels == 1 ? 1 : channels >= 6 ? 6 : 2
            var layout = AVChannelLayout()
            av_channel_layout_default(&layout, Int32(outputChannels))
            swr_free(&resampler)
            let status = swr_alloc_set_opts2(&resampler, &layout, AV_SAMPLE_FMT_FLT, f.sample_rate,
                                             &frame.pointee.ch_layout, AVSampleFormat(f.format), f.sample_rate, 0, nil)
            guard status >= 0, swr_init(resampler) >= 0 else {
                swr_free(&resampler)
                return nil
            }
            av_channel_layout_copy(&inputLayout, &frame.pointee.ch_layout)
            inputFormat = f.format
            inputRate = f.sample_rate
        }
        let count = Int(f.nb_samples)
        var samples = [Float](unsafeUninitializedCapacity: count * outputChannels) { buffer, initialized in
            var out: UnsafeMutablePointer<UInt8>? = UnsafeMutableRawPointer(buffer.baseAddress!).assumingMemoryBound(to: UInt8.self)
            let made = frame.pointee.extended_data.withMemoryRebound(to: UnsafePointer<UInt8>?.self, capacity: channels) {
                swr_convert(resampler, &out, Int32(count), $0, Int32(count))
            }
            initialized = Int(max(0, made)) * outputChannels
        }
        guard !samples.isEmpty else { return nil }
        let isDualMono = isUnmappedADTS && channels == 2
        if isDualMono { pickDualMono(&samples) }
        let duration = TimeInterval(samples.count / outputChannels) / TimeInterval(f.sample_rate)
        let stamp = f.best_effort_timestamp
        var pts = stamp != TABI_NOPTS ? TimeInterval(stamp) / 1e6 : nextPTS ?? 0
        // Broadcast timestamps are rounded; following each one exactly would
        // leave tiny gaps that click.
        if let next = nextPTS, abs(next - pts) < 0.04 { pts = next }
        nextPTS = pts + duration
        return AudioChunk(samples: samples, channels: outputChannels, sampleRate: Int(f.sample_rate), pts: pts,
                          isDualMono: isDualMono)
    }

    private func pickDualMono(_ samples: inout [Float]) {
        guard dualMono != .both else { return }
        let keep = dualMono == .main ? 0 : 1
        for i in stride(from: 0, to: samples.count - 1, by: 2) {
            samples[i + 1 - keep] = samples[i + keep]
        }
    }
}

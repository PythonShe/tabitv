import CTabiFFmpeg
import Foundation

/// A compressed packet with its place on the playback timeline.
final class MediaPacket: @unchecked Sendable {
    let raw: UnsafeMutablePointer<AVPacket>
    let track: Int
    let pts: TimeInterval
    let dts: TimeInterval
    let duration: TimeInterval
    /// Codec setup belonging to this packet, shared until it changes.
    let parameters: CodecParameters

    var isKey: Bool { raw.pointee.flags & AV_PKT_FLAG_KEY != 0 }
    var size: Int { Int(raw.pointee.size) }

    init(taking raw: UnsafeMutablePointer<AVPacket>, track: Int, pts: TimeInterval, dts: TimeInterval,
         duration: TimeInterval, parameters: CodecParameters) {
        self.raw = raw
        self.track = track
        self.pts = pts
        self.dts = dts
        self.duration = duration
        self.parameters = parameters
    }

    deinit {
        var packet: UnsafeMutablePointer<AVPacket>? = raw
        av_packet_free(&packet)
    }
}

/// An owned copy of a stream's codec parameters, safe to hand to a decoder
/// on another thread.
final class CodecParameters: @unchecked Sendable {
    let raw: UnsafeMutablePointer<AVCodecParameters>
    let timeBase: AVRational
    let frameRate: AVRational

    init(copying stream: UnsafeMutablePointer<AVStream>) {
        raw = avcodec_parameters_alloc()
        avcodec_parameters_copy(raw, stream.pointee.codecpar)
        timeBase = stream.pointee.time_base
        frameRate = stream.pointee.avg_frame_rate.num > 0 ? stream.pointee.avg_frame_rate : stream.pointee.r_frame_rate
    }

    deinit {
        var parameters: UnsafeMutablePointer<AVCodecParameters>? = raw
        avcodec_parameters_free(&parameters)
    }

    /// True when a decoder set up for `other` cannot simply carry on. Size
    /// and layout changes travel inside the stream and do not count.
    func needsNewDecoder(comparedTo other: CodecParameters) -> Bool {
        let a = raw.pointee, b = other.raw.pointee
        guard a.codec_id == b.codec_id, a.extradata_size == b.extradata_size else { return true }
        guard a.extradata_size > 0, let x = a.extradata, let y = b.extradata else { return false }
        return memcmp(x, y, Int(a.extradata_size)) != 0
    }
}

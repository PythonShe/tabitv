import CTabiFFmpeg
import Foundation

/// Reads one source and hands out packets on the playback timeline.
///
/// Confined to the engine's demux thread, except for `cancel`, `retryNow`
/// and `isReconnecting`.
final class Demuxer: @unchecked Sendable {
    enum Event {
        case packet(MediaPacket)
        /// Tracks appeared or changed, as they do at programme borders.
        case tracks([MediaTrack])
        case end
    }

    struct Info: Sendable {
        var isLive: Bool
        var duration: TimeInterval?
        var isSeekable: Bool
        var format: String
        /// Japanese digital broadcast, recognised by its captions or its
        /// phone-sized service.
        var isISDB = false
    }

    private let request: StreamRequest
    private let wantsLive: Bool
    private let pool = IOBridge.Pool()
    private let limits: HTTPByteReader.Limits
    private var format: UnsafeMutablePointer<AVFormatContext>?
    private var main: IOBridge?
    private var nested: [UnsafeMutablePointer<AVIOContext>: IOBridge] = [:]
    private var defaultOpen: (@convention(c) (UnsafeMutablePointer<AVFormatContext>?, UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?, UnsafePointer<CChar>?, Int32, UnsafeMutablePointer<OpaquePointer?>?) -> Int32)?
    private var defaultClose: (@convention(c) (UnsafeMutablePointer<AVFormatContext>?, UnsafeMutablePointer<AVIOContext>?) -> Int32)?

    private(set) var info = Info(isLive: false, duration: nil, isSeekable: false, format: "")
    private(set) var tracks: [MediaTrack] = []
    private var mapper = TimelineMapper()
    /// Since when the live playlist has brought nothing new, in all and
    /// since it was last opened. Counts only while somebody reads.
    private var stuckSince: TimeInterval?
    private var staleSince: TimeInterval?
    /// How long to look for a live playlist that went away.
    private let patience: TimeInterval
    /// FFmpeg reads a playlist that no longer moves for many minutes. Opened
    /// again it sometimes does move, so there are a few goes at it.
    private var isStale: Bool { staleSince.map { ProcessInfo.processInfo.systemUptime - $0 > round } ?? false }
    private var round: TimeInterval { max(patience / 3, segmentLength * 1.5) }
    /// The longest a playlist says its segments are. A healthy channel is
    /// silent for that long, and opened again it repeats three of them.
    private var segmentLength: TimeInterval = 0 {
        didSet { mapper.limits.replayWindow = max(TimelineMapper.Limits().replayWindow, segmentLength * 4) }
    }

    private func noteSegments(_ playlist: Data) {
        guard let found = String(decoding: playlist, as: UTF8.self).firstMatch(of: /#EXT-X-TARGETDURATION:(\d+)/), let length = TimeInterval(found.1) else { return }
        segmentLength = max(segmentLength, min(length, 120))
    }
    private var seenReconnects = 0
    private var fileStart: TimeInterval = 0
    private var hasPacket = false
    private var streams: [Int: StreamState] = [:]
    private var signature: [Int] = []
    /// How many streams there were when the phone service first showed up.
    /// What the broadcast adds later belongs to the main one.
    private var settledCount: Int?
    private let stateLock = NSLock()
    private var isReopening = false
    private var wantsRetry = false
    /// A track change and the packet that brought it arrive together.
    private var pending: [Event] = []

    private struct StreamState {
        var parameters: CodecParameters
        var codec: AVCodecID
        var extradataSize: Int32
        var nextDTS: TimeInterval?
    }

    init(request: StreamRequest, isLive: Bool, limits: HTTPByteReader.Limits = .init(), patience: TimeInterval = 60) {
        tabi_silence_logs()
        self.patience = patience
        self.request = request
        self.limits = limits
        wantsLive = isLive
    }

    deinit { close() }

    // MARK: From any thread

    func cancel() { pool.closeAll() }
    func retryNow() {
        stateLock.withLock { wantsRetry = isReopening }
        pool.retryNow()
    }

    var isReconnecting: Bool { stateLock.withLock { isReopening } || pool.isReconnecting }
    var bytesReceived: Int64 { pool.bytes }

    // MARK: Opening

    /// - Parameter opened: a connection the caller already made while finding
    ///   out what the source is. A provider may allow only one.
    func open(using opened: (reader: HTTPByteReader, response: HTTPByteReader.Response)? = nil) throws(StreamError) {
        // FFmpeg also looks for a first picture in a playlist whose segments
        // are gone, for minutes.
        staleSince = wantsLive ? ProcessInfo.processInfo.systemUptime : nil
        defer { staleSince = nil }
        guard let context = avformat_alloc_context() else { throw .unsupported }
        format = context
        context.pointee.interrupt_callback = AVIOInterruptCB(callback: { opaque in
            let demuxer = Unmanaged<Demuxer>.fromOpaque(opaque!).takeUnretainedValue()
            return demuxer.pool.isClosed || demuxer.isStale ? 1 : 0
        }, opaque: Unmanaged.passUnretained(self).toOpaque())
        context.pointee.opaque = Unmanaged.passUnretained(self).toOpaque()
        defaultOpen = context.pointee.io_open
        defaultClose = context.pointee.io_close2
        context.pointee.io_open = { context, out, url, flags, options in
            Unmanaged<Demuxer>.fromOpaque(context!.pointee.opaque).takeUnretainedValue()
                .openNested(context, out, url, flags, options)
        }
        context.pointee.io_close2 = { context, io in
            Unmanaged<Demuxer>.fromOpaque(context!.pointee.opaque).takeUnretainedValue().closeNested(context, io)
        }

        let scheme = request.url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" {
            let reader: HTTPByteReader, response: HTTPByteReader.Response
            if let opened {
                (reader, response) = opened
            } else {
                reader = HTTPByteReader(request: request, kind: wantsLive ? nil : .finite, limits: limits)
                response = try pool.open(reader)
            }
            guard let bridge = IOBridge(reader: reader, response: response, pool: pool) else { throw .cancelled }
            main = bridge
            context.pointee.pb = bridge.context
            // From here on FFmpeg would close the reader as one of its own.
            // The flag also stops the HLS demuxer from looking for FFmpeg's
            // HTTP options on our streams.
            context.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
            if wantsLive {
                // Servers send lengths and range headers with endless
                // streams too, and playlists without a length.
                let head = try reader.peek(2048)
                noteSegments(head)
                switch SourceSniffer.kind(of: head) {
                case .transportStream, .scrambled: bridge.treatAsLive()
                case .hls: reader.treat(as: .finite)
                case .webPage, .other: break
                }
            }
        }
        context.pointee.flags |= AVFMT_FLAG_GENPTS
        context.pointee.probesize = 2 << 20
        context.pointee.max_analyze_duration = 2_000_000

        var options: OpaquePointer?
        av_dict_set(&options, "merge_pmt_versions", "1", 0)
        av_dict_set(&options, "allowed_extensions", "ALL", 0)
        av_dict_set(&options, "extension_picky", "0", 0)
        av_dict_set(&options, "seg_max_retry", "3", 0)
        av_dict_set(&options, "rtsp_transport", "tcp", 0)
        defer { av_dict_free(&options) }

        // avformat_open_input frees the context itself when it fails.
        var opening: UnsafeMutablePointer<AVFormatContext>? = context
        let target = request.url.isFileURL ? request.url.path(percentEncoded: false) : request.url.absoluteString
        let status = avformat_open_input(&opening, target, nil, &options)
        guard status >= 0, let ready = opening else {
            format = nil
            throw error(for: status, fallback: .notAStream)
        }
        let name = String(cString: ready.pointee.iformat.pointee.name)
        // Only a finished playlist has a length.
        let live = wantsLive && (name == "hls" ? Self.duration(of: ready) == nil : main?.reader.isLive ?? !request.url.isFileURL)
        // MPEG-TS, HLS, MP4 and Matroska name their codecs up front and
        // everything else travels in the stream. Skipping the analysis is
        // what makes changing channel fast.
        let describesItself = ["mpegts", "hls", "mov,mp4,m4a,3gp,3g2,mj2", "matroska,webm"].contains(name)
        if !describesItself || (!live && name == "mpegts") || ready.pointee.nb_streams == 0 {
            let status = avformat_find_stream_info(ready, nil)
            if status < 0 { throw error(for: status, fallback: .unsupported) }
        }
        let duration = live ? nil : Self.duration(of: ready)
        let start = ready.pointee.start_time
        fileStart = start == TABI_NOPTS ? 0 : TimeInterval(start) / 1e6
        let seekable = duration != nil && (name == "hls" || ready.pointee.pb?.pointee.seekable ?? 0 != 0)
        info = Info(isLive: live && duration == nil, duration: duration, isSeekable: seekable, format: name)
        refreshTracks()
        pending.removeAll()
        if tracks.isEmpty, !info.isLive { throw .unsupported }
    }

    /// FFmpeg gives a live playlist up after a few failures, where a single
    /// stream reconnects inside its reader. Starts over until the playlist
    /// is back; the timeline goes on where it was.
    ///
    /// A server whose source died can serve its last playlist for ever, so
    /// the patience counts from the last new packet.
    ///
    /// - Returns: false when the broadcast is over for good.
    func reopen() throws(StreamError) -> Bool {
        stateLock.withLock { isReopening = true; wantsRetry = false }
        defer { stateLock.withLock { isReopening = false } }
        let now = ProcessInfo.processInfo.systemUptime, begin = stuckSince ?? now, before = (info: info, tracks: tracks)
        stuckSince = begin
        staleSince = nil
        let patience = max(patience, round * 2)
        guard now - begin <= patience else { return false }
        var pause: TimeInterval = 0.5
        while true {
            avformat_close_input(&format)
            nested.values.forEach { $0.close() }
            nested.removeAll()
            main?.close()
            main = nil
            streams = [:]
            settledCount = nil
            seenReconnects = 0
            var problem: StreamError?
            do throws(StreamError) {
                try open()
                // The same address without an end is still the broadcast.
                guard info.isLive else { info = before.info; return false }
                info.isISDB = info.isISDB || before.info.isISDB
                mapper.sourceReconnected()
                if tracks != before.tracks { pending.append(.tracks(tracks)) }
                return true
            } catch { problem = error }
            info = before.info
            tracks = before.tracks
            guard !pool.isClosed else { throw .cancelled }
            // It worked a moment ago, so even a missing playlist may return.
            let isFinal = switch problem { case .denied, .protected: true; default: false }
            if let problem, isFinal || ProcessInfo.processInfo.systemUptime - begin > patience { throw problem }
            let until = ProcessInfo.processInfo.systemUptime + pause
            while ProcessInfo.processInfo.systemUptime < until, !pool.isClosed, !stateLock.withLock({ wantsRetry }) { Thread.sleep(forTimeInterval: 0.05) }
            stateLock.withLock { wantsRetry = false }
            pause = min(pause * 2, 5)
        }
    }

    private static func duration(of format: UnsafeMutablePointer<AVFormatContext>) -> TimeInterval? {
        if format.pointee.duration != TABI_NOPTS { return TimeInterval(format.pointee.duration) / 1e6 }
        // Without the analysis only the streams know their length.
        return (0 ..< Int(format.pointee.nb_streams)).compactMap { i -> TimeInterval? in
            guard let stream = format.pointee.streams[i]?.pointee, stream.duration != TABI_NOPTS, stream.duration > 0 else { return nil }
            return TimeInterval(stream.duration) * av_q2d(stream.time_base)
        }.max()
    }

    func close() {
        cancel()
        avformat_close_input(&format)
        nested.values.forEach { $0.close() }
        nested.removeAll()
        main?.close()
        main = nil
    }

    // MARK: Reading

    func next() throws(StreamError) -> Event {
        guard let format else { throw .cancelled }
        if !pending.isEmpty { return pending.removeFirst() }
        while true {
            if info.isLive, info.format == "hls", staleSince == nil {
                staleSince = ProcessInfo.processInfo.systemUptime
                stuckSince = stuckSince ?? staleSince
            }
            guard let packet = av_packet_alloc() else { throw .unsupported }
            let status = av_read_frame(format, packet)
            if status < 0 {
                var p: UnsafeMutablePointer<AVPacket>? = packet
                av_packet_free(&p)
                if status == TABI_ERROR_AGAIN { continue }
                if isStale, !pool.isClosed { return .end }
                if status == TABI_ERROR_EOF, main?.lastError == nil, !pool.isClosed { return .end }
                throw error(for: status, fallback: .ended)
            }
            let reconnects = main?.reader.reconnects ?? 0
            if reconnects != seenReconnects {
                seenReconnects = reconnects
                mapper.sourceReconnected()
            }
            if signature != currentSignature() { refreshTracks() }
            if let wrapped = wrap(packet) { pending.append(.packet(wrapped)) }
            if !pending.isEmpty { return pending.removeFirst() }
        }
    }

    /// Moves to `time` in a finite source.
    func seek(to time: TimeInterval) -> Bool {
        guard let format, info.isSeekable else { return false }
        // Errors stick to FFmpeg's reader, but a new position may work.
        main?.lastError = nil
        format.pointee.pb?.pointee.error = 0
        format.pointee.pb?.pointee.eof_reached = 0
        let target = Int64((time + fileStart) * 1e6)
        let status = avformat_seek_file(format, -1, .min, target, target, 0)
        guard status >= 0 else { return false }
        pending.removeAll()
        hasPacket = true
        streams = streams.mapValues { var s = $0; s.nextDTS = nil; return s }
        return true
    }

    private func wrap(_ packet: UnsafeMutablePointer<AVPacket>) -> MediaPacket? {
        func drop() -> MediaPacket? {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&p)
            return nil
        }
        let index = Int(packet.pointee.stream_index)
        guard let format, let track = tracks.first(where: { $0.id == index }),
              let stream = format.pointee.streams[index] else { return drop() }
        updateParameters(index, stream)
        guard var state = streams[index] else { return drop() }

        let base = av_q2d(stream.pointee.time_base)
        let rawDTS = packet.pointee.dts, rawPTS = packet.pointee.pts
        var duration = TimeInterval(packet.pointee.duration) * base
        if duration <= 0, track.kind == .video {
            let rate = av_q2d(state.parameters.frameRate)
            duration = rate > 1 && rate < 121 ? 1 / rate : 1 / 29.97
        }
        let raw: TimeInterval
        if rawDTS != TABI_NOPTS {
            raw = TimeInterval(rawDTS) * base
        } else if rawPTS != TABI_NOPTS {
            raw = TimeInterval(rawPTS) * base
        } else if let next = state.nextDTS {
            raw = next
        } else {
            return drop()
        }
        let lead = rawPTS != TABI_NOPTS && rawDTS != TABI_NOPTS ? TimeInterval(rawPTS - rawDTS) * base : 0
        state.nextDTS = raw + duration

        let dts: TimeInterval
        if !info.isLive {
            // Some recordings declare a start hours away from their packets.
            if !hasPacket, abs(raw - fileStart) > 60 { fileStart = raw }
            hasPacket = true
            dts = raw - fileStart
        } else if track.kind == .subtitle {
            // Captions are sparse; they follow the segment of the media
            // around them and never move the timeline.
            guard let offset = mapper.offset(forTrack: tracks.first { $0.kind != .subtitle }?.id ?? index) else { return drop() }
            dts = raw + offset
        } else {
            switch mapper.map(track: index, raw: raw, duration: duration) {
            case .time(let time):
                dts = time
                stuckSince = nil
                staleSince = nil
            case .duplicate: return drop()
            }
        }
        streams[index] = state
        return MediaPacket(taking: packet, track: index, pts: dts + lead, dts: dts, duration: duration, parameters: state.parameters)
    }

    private func updateParameters(_ index: Int, _ stream: UnsafeMutablePointer<AVStream>) {
        let current = stream.pointee.codecpar.pointee
        if let state = streams[index], state.codec == current.codec_id, state.extradataSize == current.extradata_size { return }
        var state = StreamState(parameters: CodecParameters(copying: stream), codec: current.codec_id,
                                extradataSize: current.extradata_size)
        state.nextDTS = streams[index]?.nextDTS
        streams[index] = state
    }

    // MARK: Tracks

    /// Cheap to compare per packet; differs when the track list may.
    private func currentSignature() -> [Int] {
        guard let format else { return [] }
        var result = [Int(format.pointee.nb_streams), Int(format.pointee.nb_programs)]
        for i in 0 ..< Int(format.pointee.nb_programs) {
            guard let program = format.pointee.programs[i] else { continue }
            result.append(Int(program.pointee.nb_stream_indexes))
            result.append(Int(program.pointee.pmt_version))
        }
        return result
    }

    private func refreshTracks() {
        guard let format else { return }
        signature = currentSignature()
        let indexes = withoutOneSeg(chosenProgram() ?? Array(0 ..< Int(format.pointee.nb_streams)))
        let chosen = Set(indexes)
        for i in 0 ..< Int(format.pointee.nb_streams) {
            format.pointee.streams[i]?.pointee.discard = chosen.contains(i) ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
        let new = indexes.compactMap(track(at:))
        info.isISDB = info.isISDB || new.contains(where: \.isARIBCaption) || (0 ..< Int(format.pointee.nb_programs)).contains {
            Self.oneSegPIDs.contains(format.pointee.programs[$0]?.pointee.pmt_pid ?? 0)
        }
        if new != tracks {
            tracks = new
            pending.append(.tracks(new))
        }
    }

    private func track(at index: Int) -> MediaTrack? {
        guard let stream = format?.pointee.streams[index] else { return nil }
        let codec = stream.pointee.codecpar.pointee
        let isCaption = codec.codec_id == AV_CODEC_ID_ARIB_CAPTION
        guard isCaption || avcodec_find_decoder(codec.codec_id) != nil,
              stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 else { return nil }
        let kind: MediaTrack.Kind
        switch codec.codec_type {
        case AVMEDIA_TYPE_VIDEO: kind = .video
        case AVMEDIA_TYPE_AUDIO: kind = .audio
        case AVMEDIA_TYPE_SUBTITLE: kind = .subtitle
        default: return nil
        }
        func tag(_ key: String) -> String? {
            av_dict_get(stream.pointee.metadata, key, nil, 0).map { String(cString: $0.pointee.value) }
        }
        return MediaTrack(
            id: index, kind: kind, language: tag("language"), title: tag("title"),
            codec: String(cString: avcodec_get_name(codec.codec_id)),
            channels: Int(codec.ch_layout.nb_channels),
            isARIBCaption: isCaption,
            isDefault: stream.pointee.disposition & AV_DISPOSITION_DEFAULT != 0
        )
    }

    /// ISDB-T reserves these PMT PIDs for partial reception (one-seg).
    private static let oneSegPIDs: ClosedRange<Int32> = 0x1FC8 ... 0x1FCF

    /// The streams of the programme to play. A Japanese multiplex carries
    /// several services, and the phone-sized one-seg service among them must
    /// never win.
    private func chosenProgram() -> [Int]? {
        guard let format, format.pointee.nb_programs > 0 else { return nil }
        var best: (score: Int, indexes: [Int])?
        for i in 0 ..< Int(format.pointee.nb_programs) {
            guard let program = format.pointee.programs[i], program.pointee.nb_stream_indexes > 0 else { continue }
            let indexes = (0 ..< Int(program.pointee.nb_stream_indexes)).map { Int(program.pointee.stream_index[$0]) }
            var score = 0
            for index in indexes {
                guard let codec = format.pointee.streams[index]?.pointee.codecpar.pointee else { continue }
                if codec.codec_type == AVMEDIA_TYPE_VIDEO { score = max(score, 1000 + Int(codec.height)) }
                if codec.codec_type == AVMEDIA_TYPE_AUDIO { score = max(score, 10) }
            }
            if Self.oneSegPIDs.contains(program.pointee.pmt_pid) { score = min(score, 1) }
            if let variant = av_dict_get(program.pointee.metadata, "variant_bitrate", nil, 0) {
                score = 2000 + (Int(String(cString: variant.pointee.value)) ?? 0) / 1000
            }
            if score > best?.score ?? 0 { best = (score, indexes) }
        }
        return best?.indexes
    }

    /// Inside HLS the services of a multiplex arrive as one flat list, in
    /// the order of their tables, each led by its video.
    private func withoutOneSeg(_ indexes: [Int]) -> [Int] {
        guard let format else { return indexes }
        let streams = indexes.map { index -> Listed in
            guard let codec = format.pointee.streams[index]?.pointee.codecpar.pointee, codec.codec_type == AVMEDIA_TYPE_VIDEO else { return .other }
            // Before its first picture a stream has no size yet, but only
            // the main service is MPEG-2.
            return .video(height: codec.height > 0 ? Int(codec.height) : codec.codec_id == AV_CODEC_ID_MPEG2VIDEO ? 1080 : 0)
        }
        return Self.mainStreams(streams, settled: &settledCount).map { indexes[$0] }
    }

    static func mainStreams(_ streams: [Listed], settled: inout Int?) -> [Int] {
        let count = min(settled ?? streams.count, streams.count)
        let main = mainService(Array(streams[..<count]))
        guard main.count < count else { return Array(streams.indices) }
        settled = count
        return Array(main) + (count ..< streams.count).filter { if case .video(let height) = streams[$0] { height > 240 } else { true } }
    }

    enum Listed: Equatable { case video(height: Int), other }

    static func mainService(_ streams: [Listed]) -> Range<Int> {
        let starts = streams.indices.filter { streams[$0] != .other }
        func height(_ start: Int) -> Int { if case .video(let height) = streams[start] { height } else { 0 } }
        guard starts.count > 1, let main = starts.max(by: { height($0) < height($1) }), height(main) > 240,
              starts.allSatisfy({ $0 == main || height($0) <= 240 }) else { return streams.indices }
        // What comes before the first video belongs to it.
        return (main == starts[0] ? 0 : main) ..< (starts.first { $0 > main } ?? streams.count)
    }

    // MARK: Nested IO (HLS playlists, segments, keys)

    private func openNested(_ context: UnsafeMutablePointer<AVFormatContext>?,
                            _ out: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?,
                            _ url: UnsafePointer<CChar>?, _ flags: Int32,
                            _ options: UnsafeMutablePointer<OpaquePointer?>?) -> Int32 {
        guard let url, let out else { return TABI_ERROR_INVALID }
        var target = String(cString: url)
        var decryptor: CBCDecryptor?
        func option(_ key: String) -> String? {
            guard let options else { return nil }
            return av_dict_get(options.pointee, key, nil, 0).map { String(cString: $0.pointee.value) }
        }
        if target.hasPrefix("crypto") {
            target = String(target.dropFirst("crypto+".count))
            guard let key = option("key").flatMap(Data.init(hex:)), let iv = option("iv").flatMap(Data.init(hex:)),
                  let made = CBCDecryptor(key: key, iv: iv) else { return TABI_ERROR_INVALID }
            decryptor = made
        }
        guard target.hasPrefix("http"), let parsed = URL(string: target) else {
            return defaultOpen?(context, out, url, flags, options) ?? TABI_ERROR_INVALID
        }
        let start = option("offset").flatMap(Int64.init) ?? 0
        let end = option("end_offset").flatMap(Int64.init)
        var limits = limits
        // The next segment is worth more than a stubborn retry of this one.
        limits.openGiveUp = 6
        limits.retry.giveUpAfter = 6
        let reader = HTTPByteReader(request: StreamRequest(url: parsed, headers: request.headers), kind: .finite,
                                    startingAt: start, limits: limits)
        do throws(StreamError) {
            let response = try pool.open(reader)
            guard let bridge = IOBridge(reader: reader, response: response, pool: pool, end: end.map { $0 - start },
                                        decryptor: decryptor), let io = bridge.context else { return TABI_ERROR_EXIT }
            nested[io] = bridge
            if wantsLive, parsed.pathExtension.lowercased().hasPrefix("m3u") || response.mimeType?.lowercased().contains("mpegurl") == true, let head = try? reader.peek(2048) { noteSegments(head) }
            out.pointee = io
            return 0
        } catch {
            return error == .cancelled ? TABI_ERROR_EXIT : TABI_ERROR_IO
        }
    }

    private func closeNested(_ context: UnsafeMutablePointer<AVFormatContext>?, _ io: UnsafeMutablePointer<AVIOContext>?) -> Int32 {
        guard let io else { return 0 }
        guard let bridge = nested.removeValue(forKey: io) else { return defaultClose?(context, io) ?? 0 }
        bridge.close()
        return 0
    }

    private func error(for status: Int32, fallback: StreamError) -> StreamError {
        if pool.isClosed { return .cancelled }
        if isStale { return .timedOut }
        if status == TABI_ERROR_EXIT { return .cancelled }
        return main?.lastError ?? fallback
    }
}

import CTabiFFmpeg
import CoreVideo
import Foundation
import Testing
@testable import TabiPlayback

/// Listens to what the decoder hands to the speakers.
@Suite struct SoundTests {
    /// Everything in a stream, decoded.
    private func decode(_ url: URL, language: MediaTrack.DualMono = .main) throws -> (sound: [AudioChunk], pictures: [VideoFrame], tracks: [MediaTrack]) {
        let demuxer = Demuxer(request: StreamRequest(url: url), isLive: false)
        try demuxer.open()
        let audio = AudioDecoder(), video = VideoDecoder()
        audio.dualMono = language
        var sound: [AudioChunk] = [], pictures: [VideoFrame] = []
        loop: while true {
            switch try demuxer.next() {
            case .packet(let packet):
                switch demuxer.tracks.first(where: { $0.id == packet.track })?.kind {
                case .audio: try audio.decode(packet) { sound.append($0) }
                case .video: try video.decode(packet) { pictures.append($0) }
                default: break
                }
            case .tracks: break
            case .end: break loop
            }
        }
        try video.decode(nil) { pictures.append($0) }
        return (sound, pictures, demuxer.tracks)
    }

    /// The strength of one tone in one channel, by Goertzel's method.
    private func strength(of tone: Double, in channel: Int, _ chunks: [AudioChunk]) -> Double {
        // The first blocks of a codec fade in.
        let samples = chunks.dropFirst(10).flatMap { chunk in stride(from: channel, to: chunk.samples.count, by: chunk.channels).map { Double(chunk.samples[$0]) } }
        let k = 2 * cos(2 * .pi * tone / Double(chunks[0].sampleRate))
        var a = 0.0, b = 0.0
        for x in samples { (a, b) = (x + k * a - b, a) }
        return (a * a + b * b - k * a * b).squareRoot() * 2 / Double(samples.count)
    }

    private func loudest(of tones: [Double], in channel: Int, _ chunks: [AudioChunk]) -> Double? {
        let all = tones.map { ($0, strength(of: $0, in: channel, chunks)) }
        guard let best = all.max(by: { $0.1 < $1.1 }), best.1 > 0.02, all.allSatisfy({ $0.0 == best.0 || $0.1 < best.1 / 10 }) else { return nil }
        return best.0
    }

    /// Each speaker gets its own channel, or voices come from behind.
    @Test(arguments: ["aac", "ac3"]) func surroundReachesTheRightSpeakers(codec: String) throws {
        // Left, right, centre, bass, left behind, right behind.
        let tones = [500.0, 700, 900, 60, 1300, 1500]
        let url = try Fixtures.make("surround-\(codec).ts", ["-f", "lavfi", "-i", "aevalsrc=" + tones.map { "0.3*sin(2*PI*\(Int($0))*t)" }.joined(separator: "|") + ":c=5.1:s=48000:d=3",
                                                              "-c:a", codec, "-b:a", "448k", "-f", "mpegts"])
        let sound = try decode(url).sound
        #expect(sound.allSatisfy { $0.channels == 6 })
        for (channel, tone) in tones.enumerated() { #expect(loudest(of: tones, in: channel, sound) == tone, "channel \(channel)") }
    }

    /// AAC frames as one programme with one track. FFmpeg refuses to write
    /// sound that does not name its channels.
    private func transportStream(_ frames: [Data], step: Double) -> Data {
        var out = Data(), counters: [Int: UInt8] = [:]
        func send(_ payload: Data, on pid: Int) {
            var rest = payload[...], isFirst = true
            while !rest.isEmpty {
                let count = min(184, rest.count), fill = 184 - count
                let counter = counters[pid, default: 0]
                counters[pid] = (counter + 1) & 15
                out += [0x47, UInt8(pid >> 8) | (isFirst ? 0x40 : 0), UInt8(pid & 255), (fill > 0 ? 0x30 : 0x10) | counter]
                if fill > 0 { out.append(UInt8(fill - 1)) }
                if fill > 1 { out += [0] + [UInt8](repeating: 0xFF, count: fill - 2) }
                out += rest.prefix(count)
                rest = rest.dropFirst(count)
                isFirst = false
            }
        }
        func table(_ id: UInt8, _ body: [UInt8]) -> Data {
            let size = body.count + 9
            let section = [id, 0xB0, UInt8(size), 0, 1, 0xC1, 0, 0] + body
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in section {
                crc ^= UInt32(byte) << 24
                for _ in 0 ..< 8 { crc = crc & 0x8000_0000 != 0 ? crc << 1 ^ 0x04C1_1DB7 : crc << 1 }
            }
            let whole = [0] + section + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: crc >> $0) }
            return Data(whole + [UInt8](repeating: 0xFF, count: 184 - whole.count))
        }
        for (i, frame) in frames.enumerated() {
            if i % 20 == 0 {
                send(table(0, [0, 1, 0xF0, 0]), on: 0)
                send(table(2, [0xE1, 0, 0xF0, 0, 0x0F, 0xE1, 0, 0xF0, 0]), on: 0x1000)
            }
            let pts = 90_000 + Int(Double(i) * step * 90_000), size = frame.count + 8
            send(Data([0, 0, 1, 0xC0, UInt8(size >> 8), UInt8(size & 255), 0x80, 0x80, 5, 0x21 | UInt8(pts >> 29 & 14), UInt8(pts >> 22 & 255),
                       1 | UInt8(pts >> 14 & 254), UInt8(pts >> 7 & 255), 1 | UInt8(pts << 1 & 254)]) + frame, on: 0x100)
        }
        return out
    }

    /// Two languages in one track, the way Japanese television sends films
    /// and news. No encoder makes this, so it is put together here.
    @Test(arguments: [(MediaTrack.DualMono.main, [300.0, 300]), (.sub, [600, 600]), (.both, [300, 600])])
    func bilingualSoundPlaysTheChosenLanguage(language: MediaTrack.DualMono, heard: [Double]) throws {
        func frames(_ tone: Int) throws -> [Data] {
            let data = try Data(contentsOf: Fixtures.make("mono-\(tone).aac", ["-f", "lavfi", "-i", "sine=frequency=\(tone):sample_rate=48000:duration=3", "-af", "volume=4", "-ac", "1",
                                                                                "-c:a", "aac", "-b:a", "96k", "-f", "adts"]))
            var out: [Data] = [], i = 0
            while i + 7 <= data.count {
                let size = Int(data[i + 3] & 3) << 11 | Int(data[i + 4]) << 3 | Int(data[i + 5]) >> 5
                out.append(data[i ..< i + size])
                i += size
            }
            return out
        }
        /// The one channel in a frame, without fill, end mark and padding.
        func element(_ frame: Data, tag: UInt8) -> [UInt8] {
            var bits = frame.dropFirst(7).flatMap { byte in (0 ..< 8).map { byte >> (7 - $0) & 1 } }
            while bits.last == 0 { bits.removeLast() }
            bits.removeLast(3)
            // A fill element (110) in front says who the encoder was.
            if bits.prefix(3) == [1, 1, 0] {
                var count = bits[3 ..< 7].reduce(0) { $0 << 1 | Int($1) }, head = 7
                if count == 15 { count += bits[7 ..< 15].reduce(0) { $0 << 1 | Int($1) } - 1; head = 15 }
                bits.removeFirst(head + count * 8)
            }
            for i in 0 ..< 4 { bits[3 + i] = tag >> (3 - i) & 1 }
            return bits
        }
        var packed: [Data] = []
        for (a, b) in zip(try frames(300), try frames(600)) {
            var bits = element(a, tag: 0) + element(b, tag: 1) + [1, 1, 1]
            while bits.count % 8 != 0 { bits.append(0) }
            let size = bits.count / 8 + 7
            var header = [UInt8](a.prefix(7))
            // No channel configuration, as broadcast.
            header[2] &= 0xFE
            header[3] = UInt8(size >> 11 & 3)
            header[4] = UInt8(size >> 3 & 0xFF)
            header[5] = UInt8(size & 7) << 5 | header[5] & 0x1F
            packed.append(Data(header) + stride(from: 0, to: bits.count, by: 8).map { bits[$0 ..< $0 + 8].reduce(0) { $0 << 1 | $1 } })
        }
        let url = Fixtures.directory.appending(path: "bilingual-\(language).ts")
        try transportStream(packed, step: 1024 / 48000).write(to: url)
        let sound = try decode(url, language: language).sound
        try #require(sound.count > 100)
        #expect(sound.allSatisfy { $0.isDualMono && $0.channels == 2 })
        #expect((0 ..< 2).map { loudest(of: [300, 600], in: $0, sound) } == heard)
    }

    /// A flash and a beep every second leave the decoders together. The
    /// clock is the sound's own, so this is the lip sync.
    @Test(arguments: ["libx264", "mpeg2video"]) func flashAndBeepStayTogether(codec: String) throws {
        let url = try Fixtures.make("sync-\(codec).ts", ["-f", "lavfi", "-i", "color=black:size=640x360:rate=30000/1001,geq=lum='if(lt(mod(T,1),0.1),235,16)':cb=128:cr=128",
                                                          "-f", "lavfi", "-i", "aevalsrc='if(lt(mod(t,1),0.1),0.8*sin(2*PI*1000*t),0)':s=48000", "-t", "8",
                                                          "-c:v", codec, "-bf", "2", "-g", "15", "-b:v", "2M", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k", "-f", "mpegts"])
        let (sound, pictures, _) = try decode(url)
        var flashes: [TimeInterval] = [], beeps: [TimeInterval] = [], wasLight = false, quietSince = -1.0
        for picture in pictures.sorted(by: { $0.pts < $1.pts }) {
            CVPixelBufferLockBaseAddress(picture.pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(picture.pixelBuffer, .readOnly) }
            let y = CVPixelBufferGetBaseAddressOfPlane(picture.pixelBuffer, 0)!.load(fromByteOffset: 100 * CVPixelBufferGetBytesPerRowOfPlane(picture.pixelBuffer, 0) + 100, as: UInt8.self)
            if y > 120, !wasLight { flashes.append(picture.pts) }
            wasLight = y > 120
        }
        for chunk in sound {
            for i in 0 ..< chunk.frames where abs(chunk.samples[i * chunk.channels]) > 0.2 {
                let time = chunk.pts + Double(i) / Double(chunk.sampleRate)
                if time - quietSince > 0.5 { beeps.append(time) }
                quietSince = time
            }
        }
        #expect(flashes.count >= 7)
        for flash in flashes.dropFirst() {
            let nearest = beeps.map { $0 - flash }.min { abs($0) < abs($1) }
            // The flash falls on the first picture of its second, up to one
            // picture late. People notice from about 45 ms.
            #expect(abs(nearest ?? 1) < 0.035, "\(nearest ?? 1) at \(flash)")
        }
    }
}

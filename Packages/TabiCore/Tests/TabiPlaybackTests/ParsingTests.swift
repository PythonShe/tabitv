import CommonCrypto
import Foundation
import Testing
@testable import TabiPlayback

@Suite struct SnifferTests {
    private func packets(_ count: Int, pid: Int, scrambled: Bool) -> Data {
        var data = Data()
        for _ in 0 ..< count {
            var packet = Data([0x47, UInt8(pid >> 8), UInt8(pid & 0xFF), scrambled ? 0xD0 : 0x10])
            packet.append(Data(count: 184))
            data.append(packet)
        }
        return data
    }

    @Test func tellsSourcesApart() {
        #expect(SourceSniffer.kind(of: Data("#EXTM3U\r\n#EXT-X-VERSION:3".utf8)) == .hls)
        #expect(SourceSniffer.kind(of: Data("\u{FEFF}#EXTM3U\n".utf8)) == .hls)
        #expect(SourceSniffer.kind(of: Data("<!DOCTYPE html><html>".utf8)) == .webPage)
        #expect(SourceSniffer.kind(of: packets(20, pid: 256, scrambled: false)) == .transportStream)
        #expect(SourceSniffer.kind(of: Data([0, 0, 0, 0x20]) + Data("ftypisom".utf8)) == .other)
    }

    @Test func findsPacketsAfterGarbage() {
        #expect(SourceSniffer.kind(of: Data([1, 2, 3, 4, 5]) + packets(20, pid: 256, scrambled: false)) == .transportStream)
    }

    @Test func seesEncryptionDespiteAClearPhoneService() {
        let mixed = packets(60, pid: 0x111, scrambled: true) + packets(10, pid: 0x1C8, scrambled: false)
        #expect(SourceSniffer.kind(of: mixed) == .scrambled)
        let mostlyClear = packets(20, pid: 0x111, scrambled: true) + packets(60, pid: 0x200, scrambled: false)
        #expect(SourceSniffer.kind(of: mostlyClear) == .transportStream)
    }

    @Test func thePhoneServiceNeverWins() {
        let phone = Demuxer.Listed.video(height: 180), main = Demuxer.Listed.video(height: 1080), fresh = Demuxer.Listed.video(height: 0)
        #expect(Demuxer.mainService([phone, .other, .other, main, .other, .other]) == 3 ..< 6)
        #expect(Demuxer.mainService([main, .other, .other, phone, .other]) == 0 ..< 3)
        #expect(Demuxer.mainService([.other, main, .other, fresh, .other]) == 0 ..< 3)
        // Alone it is all there is, and two full pictures are a choice.
        #expect(Demuxer.mainService([phone, .other]) == 0 ..< 2)
        #expect(Demuxer.mainService([main, .other, main, .other]) == 0 ..< 4)
        #expect(Demuxer.mainService([.other]) == 0 ..< 1)

        // A second sound that comes with the next programme is appended.
        var settled: Int?
        #expect(Demuxer.mainStreams([main, .other], settled: &settled) == [0, 1])
        #expect(Demuxer.mainStreams([main, .other, .other, phone, .other], settled: &settled) == [0, 1, 2])
        #expect(Demuxer.mainStreams([main, .other, .other, phone, .other, .other], settled: &settled) == [0, 1, 2, 5])
    }

    @Test func findsTheBroadcastInAMasterPlaylist() throws {
        let base = try #require(URL(string: "http://h/ch/index.m3u8?key=1"))
        func find(_ text: String) -> (url: URL, hasOther: Bool)? { SourceSniffer.broadcast(in: text, at: base) }
        let mixed = find("#EXTM3U\r\n#EXT-X-STREAM-INF:BANDWIDTH=14,CODECS=\"hvc1\"\r\na.m3u8\r\n#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=99,BANDWIDTH=20,CODECS=\"mp2v.61\"\r\nmpeg2/b.m3u8\r\n")
        #expect(mixed?.url.absoluteString == "http://h/ch/mpeg2/b.m3u8" && mixed?.hasOther == true)
        let only = find("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=9,CODECS=\"mp2v.61\"\na\n#EXT-X-STREAM-INF:BANDWIDTH=20,CODECS=\"mp2v.61\"\n/b\n")
        #expect(only?.url.absoluteString == "http://h/b" && only?.hasOther == false)
        #expect(find("#EXTM3U\n#EXTINF:4,\na.ts\n") == nil)
        #expect(find("#EXTM3U\n#EXT-X-STREAM-INF:CODECS=\"hvc1\"\na\n") == nil)
        #expect(find("#EXTM3U\n#EXT-X-STREAM-INF:CODECS=\"mp2v.61\",AUDIO=\"a\"\na\n") == nil)
        #expect(find("#EXTM3U\n#EXT-X-STREAM-INF:CODECS=\"mp2v.61\"") == nil)
    }
}

@Suite struct DualMonoTests {
    private func frame(config: Int, element: UInt8) -> [UInt8] {
        [0xFF, 0xF9, 0x4C | UInt8(config >> 2), UInt8(config & 3) << 6 | 0x01, 0x20, 0x1F, 0xFC, element << 5 | 0x02, 1, 2, 3]
    }

    private func repaired(_ bytes: [UInt8]) -> [UInt8] {
        var bytes = bytes
        bytes.withUnsafeMutableBytes { DualMono.repair($0) }
        return bytes
    }

    @Test func marksTwoSinglesAsTwoChannels() {
        let out = repaired(frame(config: 0, element: 0))
        #expect(out[2] & 1 == 0 && out[3] >> 6 == 2)
        // Everything else in the header stays.
        #expect(out[2] == 0x4C && out[3] & 0x3F == 0x01)
    }

    @Test func leavesEverythingElseAlone() {
        for bytes in [frame(config: 0, element: 5), frame(config: 2, element: 1), frame(config: 6, element: 0), [0xFF, 0xF9]] {
            #expect(repaired(bytes) == bytes)
        }
    }
}

@Suite struct SPSTests {
    @Test func readsInterlaceFromEncodedStreams() throws {
        let progressive = try Fixtures.make("sps-p.h264", ["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25", "-frames:v", "2",
                                                          "-c:v", "libx264", "-pix_fmt", "yuv420p", "-f", "h264"])
        let interlaced = try Fixtures.make("sps-i.h264", ["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=25", "-frames:v", "2",
                                                         "-c:v", "libx264", "-pix_fmt", "yuv420p", "-flags", "+ildct+ilme", "-f", "h264"])
        func check(_ url: URL) throws -> Bool? { try Data(contentsOf: url).withUnsafeBytes { H264SPS.allowsInterlace(in: $0) } }
        #expect(try check(progressive) == false)
        #expect(try check(interlaced) == true)
    }

    @Test func survivesGarbage() {
        for count in 0 ..< 40 {
            let bytes = [0, 0, 1, 0x67] + (0 ..< count).map { UInt8(truncatingIfNeeded: $0 &* 73) }
            _ = bytes.withUnsafeBytes { H264SPS.allowsInterlace(in: $0) }
        }
        #expect([UInt8](repeating: 0, count: 64).withUnsafeBytes { H264SPS.allowsInterlace(in: $0) } == nil)
    }
}

@Suite struct DecryptorTests {
    @Test func decryptsInPieces() throws {
        let key = Data(0 ..< 16), iv = Data(repeating: 7, count: 16)
        let plain = Data((0 ..< 5000).map { UInt8(truncatingIfNeeded: $0) })
        var cipher = Data(count: plain.count + 16)
        var moved = 0
        let size = cipher.count
        cipher.withUnsafeMutableBytes { out in
            plain.withUnsafeBytes { input in key.withUnsafeBytes { key in iv.withUnsafeBytes { iv in
                _ = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            key.baseAddress, 16, iv.baseAddress, input.baseAddress, plain.count, out.baseAddress, size, &moved)
            } } }
        }
        cipher = cipher.prefix(moved)
        let decryptor = try #require(CBCDecryptor(key: key, iv: iv))
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        var offset = 0
        while offset < cipher.count {
            let n = min(777, cipher.count - offset)
            cipher.copyBytes(to: &buffer, from: offset ..< offset + n)
            let made = decryptor.update(&buffer, count: n, capacity: 1024)
            out.append(contentsOf: buffer.prefix(made))
            offset += n
        }
        let made = decryptor.finish(into: &buffer, capacity: 1024)
        out.append(contentsOf: buffer.prefix(made))
        #expect(out == plain)
    }
}

@Suite struct PrivacyTests {
    @Test func requestsNeverPrintTheirURL() {
        let request = StreamRequest(url: URL(string: "http://host/live/user/secret/1.ts")!, headers: ["Authorization": "secret"])
        for text in ["\(request)", String(describing: request), String(reflecting: request), "\(Player.Item(request))"] {
            #expect(!text.contains("secret") && !text.contains("host"))
        }
        var dumped = ""
        dump(request, to: &dumped)
        #expect(!dumped.contains("secret"))
    }
}

@Suite struct CaptionTextTests {
    @Test func stripsASSMarkup() {
        #expect(CaptionText.plain(ass: "0,0,Default,,0,0,0,,{\\i1}Hello,{\\i0} you\\Nthere") == "Hello, you\nthere")
    }

    @Test func drawsInsideThePicture() throws {
        let overlay = try #require(CaptionText.overlay("字幕のテスト\nsecond line", size: CGSize(width: 1920, height: 1080)))
        #expect(CGRect(x: 0, y: 0, width: 1, height: 1).contains(overlay.rect))
        #expect(overlay.rect.midX > 0.49 && overlay.rect.midX < 0.51)
        #expect(overlay.rect.minY > 0.7)
        #expect(CaptionText.overlay("  \n ", size: CGSize(width: 1920, height: 1080)) == nil)
    }
}

@Suite struct CaptionStoreTests {
    @Test func readsWebVTTSamples() {
        func box(_ type: String, _ body: Data) -> Data {
            let size = UInt32(body.count + 8)
            return Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: size >> $0) }) + Data(type.utf8) + body
        }
        func cue(_ text: String) -> Data { box("vttc", box("vsid", Data([0, 0, 0, 1])) + box("sttg", Data("line:5%".utf8)) + box("payl", Data(text.utf8))) }
        let sample = cue("<v 花子>こんにちは &amp; <ruby>漢字<rt>かんじ</rt></ruby>") + cue("二行\n目")
        #expect(CaptionText.cues(inWebVTTSample: sample) == ["こんにちは & 漢字", "二行\n目"])
        #expect(CaptionText.cues(inWebVTTSample: box("vtte", Data())).isEmpty)
        #expect(CaptionText.cues(inWebVTTSample: sample.prefix(20)).isEmpty)
        #expect(CaptionText.cues(inWebVTTSample: Data([0, 0, 0, 0, 0, 0, 0, 0])).isEmpty)
    }

    @Test func whatIsOverLeavesTheStore() throws {
        let store = CaptionStore(), overlay = try #require(CaptionText.overlay("字幕", size: CGSize(width: 1920, height: 1080)))
        for i in 0 ..< 20 { store.add([overlay], start: Double(i) * 2, end: .infinity, replaces: true) }
        let first = store.current(at: 1), second = store.current(at: 3)
        #expect(first.items.count == 1 && second.items.count == 1 && first.version != second.version)
        #expect(store.count == 20)
        #expect(store.current(at: 30).items.count == 1)
        #expect(store.count < 9)
        // The last one stays until something replaces it.
        #expect(store.current(at: 600).items.count == 1)
        #expect(store.count == 1)
    }
}

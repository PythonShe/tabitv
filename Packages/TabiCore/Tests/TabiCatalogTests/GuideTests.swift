import Foundation
import Testing
@testable import TabiCatalog

@Suite struct GuideParserTests {
    private func parse(_ data: Data) throws -> (channels: [GuideChannel], programmes: [GuideProgramme], ok: Bool) {
        let parser = XMLTVParser()
        var channels: [GuideChannel] = [], programmes: [GuideProgramme] = []
        parser.onChannel = { channels.append($0) }
        parser.onProgramme = { programmes.append($0) }
        let ok = try parser.parse(data)
        return (channels, programmes, ok)
    }

    private let sample = """
    <?xml version="1.0" encoding="UTF-8"?><!DOCTYPE tv SYSTEM "xmltv.dtd"><tv>
    <channel id="3273601024"><display-name>ＮＨＫ総合１・東京</display-name><display-name>1.1</display-name><icon src="http://l/1"/></channel>
    <programme start="20261231053000 +0900" stop="20261231060000 +0900" channel="3273601024">
      <title lang="en">News &amp; Weather</title><title lang="ja">[字]ニュース</title><desc>a &lt;b&gt;</desc><category>ニュース／報道 - 定時</category></programme>
    <programme start="20261230210000 +0000" stop="20261230210000 +0000" channel="3273601024"><title>野球</title></programme>
    <programme start="202612312200" channel="3273601024"><title>No seconds</title><previously-shown/></programme>
    <programme start="19700101000000 +0000" stop="19700101010000 +0000" channel="x"><title>Broken</title></programme>
    <programme start="20261231060000 +0900" stop="20261231070000 +0900" channel="x"><title/></programme>
    """

    @Test func readsChannelsAndProgrammes() throws {
        let r = try parse(Data((sample + "</tv>").utf8))
        #expect(r.ok)
        #expect(r.channels == [GuideChannel(id: "3273601024", names: ["ＮＨＫ総合１・東京", "1.1"], icon: "http://l/1")])
        #expect(r.programmes.count == 3)
        let first = r.programmes[0]
        #expect(first.start == Date(timeIntervalSince1970: 1_798_662_600))
        #expect(first.stop == first.start.addingTimeInterval(1800))
        #expect(first.title == "ニュース")
        #expect(first.marks == .captions)
        #expect(first.genre == .news)
        #expect(first.summary == "a <b>")
        #expect(r.programmes[1].stop == nil)
        #expect(r.programmes[1].start == first.start.addingTimeInterval(1800))
        #expect(r.programmes[2].marks == .rerun)
        #expect(r.programmes[2].start == Date(timeIntervalSince1970: 1_798_754_400))
    }

    @Test func aGuideThatBreaksOffKeepsWhatItHad() throws {
        let r = try parse(Data((sample + "<programme start=").utf8))
        #expect(r.ok && r.programmes.count == 3)
    }

    @Test func readsGzip() throws {
        let plain = Data((sample + "</tv>").utf8)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try plain.write(to: folder)
        defer { try? FileManager.default.removeItem(at: folder.appendingPathExtension("gz")) }
        let gzip = Process()
        gzip.executableURL = URL(filePath: "/usr/bin/gzip")
        gzip.arguments = [folder.path]
        try gzip.run()
        gzip.waitUntilExit()
        let packed = try Data(contentsOf: folder.appendingPathExtension("gz"))
        #expect(try parse(packed).programmes.count == 3)
        #expect(try XMLTVParser.unpacked(packed) == plain)
        // Half a playlist would delete the other half of the channels.
        #expect(throws: (any Error).self) { try XMLTVParser.unpacked(packed.prefix(packed.count / 2)) }
        _ = try? parse(packed.prefix(packed.count / 2))
        #expect(try XMLTVParser.unpacked(Data([0x1F, 0x8B, 8])) == Data([0x1F, 0x8B, 8]))
        _ = try? XMLTVParser.unpacked(Data([0x1F, 0x8B, 8, 0xFF] + [UInt8](repeating: 0xFF, count: 40)))
    }

    @Test func otherThingsAreNoGuide() throws {
        #expect(try !parse(Data("hello".utf8)).ok)
        #expect(try !parse(Data("<html><body/></html>".utf8)).ok)
    }
}

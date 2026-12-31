import Foundation
import Testing
@testable import TabiCatalog

@Suite struct FoldingTests {
    @Test(arguments: [
        ("ＮＨＫ総合・東京", "nhk総合東京"), ("BSフジ　", "BSフジ"), ("ＷＯＷＯＷプライム", "wowowプライム"), ("テレビ−東京", "てれびー東京"), ("ﾆｭｰｽ", "ニュース"), ("NHK BS", "nhkbs"), ("BS-TBS", "ＢＳ−ＴＢＳ"),
    ])
    func sameNamesFoldAlike(a: String, b: String) { #expect(Folding.fold(a) == Folding.fold(b)) }

    @Test func differentChannelsStayApart() {
        #expect(Folding.fold("NHK BS1") != Folding.fold("NHK BS2"))
        #expect(Folding.fold("BS朝日") != Folding.fold("BS日テレ"))
    }

    @Test(arguments: [("nyuusu", "ニュース"), ("anime", "アニメ"), ("fuji", "ふじ"), ("terebi", "テレビ")])
    func romajiFindsKana(typed: String, name: String) {
        #expect(Folding.queries(typed).contains { Folding.fold(name).contains($0) }, "\(Folding.queries(typed))")
    }

    @Test func englishIsNotMistakenForRomaji() {
        #expect(Folding.queries("sports").first == "sports")
        #expect(Folding.queries("") == [])
        #expect(Folding.queries("  ") == [])
    }

    @Test func kanjiHasAReading() {
        #expect(Folding.reading("日本テレビ")?.contains("テレビ") == true)
        #expect(Folding.reading("テレビ朝日")?.contains(Folding.fold("あさひ")) == true)
        #expect(Folding.reading("BBC") == nil)
    }

    @Test func networksAreKnownInBothLanguages() {
        func network(_ name: String) -> String? { Folding.network(Folding.channelKey(name)) }
        #expect(network("NHK General TV JOJG-DTV (1080i)") == "nhk-g")
        #expect(network("ＮＨＫ総合１・東京") == "nhk-g")
        #expect(network("Fuji TV [Not 24/7]") == "cx")
        #expect(network("フジテレビ") == "cx")
        #expect(network("フジテレビONE") == nil)
        #expect(network("日テレジータス") == nil)
        #expect(network("TV Asahi") == network("テレビ朝日"))
    }

    @Test func channelKeysIgnoreQualityAndStatus() {
        #expect(Folding.channelKey("QVC (1080p) [Not 24/7]") == Folding.channelKey("QVC"))
        #expect(Folding.channelKey("フジテレビ HD") == Folding.channelKey("フジテレビ"))
        #expect(Folding.channelKeyWithoutNumber(Folding.channelKey("ＢＳフジ・181")) == Folding.channelKey("BSフジ"))
        #expect(Folding.channelKeyWithoutNumber(Folding.channelKey("BSフジ")) == nil)
        #expect(Folding.channelKey("NHK BS") != Folding.channelKey("NHK BS4K"))
    }
}

@Suite struct ProgrammeTextTests {
    @Test func marksLeaveTheTitle() {
        let (title, marks) = ProgrammeText.parse(title: "[新]ドラマ「春」[字][デ]")
        #expect(title == "ドラマ「春」")
        #expect(marks == [.new, .captions])
        #expect(marks.symbols == ["新", "字"])
    }

    @Test func squaredSymbolsAreMarksToo() {
        let (title, marks) = ProgrammeText.parse(title: "🈟大河ドラマ🈑🈞")
        #expect(title == "大河ドラマ")
        #expect(marks == [.new, .captions, .rerun])
    }

    @Test func partsAndOrdinaryBracketsStay() {
        #expect(ProgrammeText.parse(title: "映画[前]").title == "映画[前]")
        #expect(ProgrammeText.parse(title: "[速報]地震").title == "[速報]地震")
        #expect(ProgrammeText.parse(title: "[字]").title == "[字]")
        #expect(ProgrammeText.parse(title: "[ニ]CNN").marks == .bilingual)
        #expect(ProgrammeText.parse(title: " News ").title == "News")
    }
}

@Suite struct GenreTests {
    @Test(arguments: [
        ("ニュース／報道 - 定時・総合", Genre.news), ("アニメ／特撮", .animation), ("スポーツ / 野球", .sports), ("趣味／教育", .hobby),
        ("ドキュメンタリー／教養", .documentary), ("映画", .film), ("Movie", .film), ("Sports event", .sports), ("バラエティ", .variety), ("情報／ワイドショー", .information),
    ])
    func readsCategories(text: String, genre: Genre) { #expect(Genre(text) == genre) }
    @Test func unknownStaysUnknown() { #expect(Genre("xyz") == nil) }
}

@Suite struct PlaylistTests {
    private func parse(_ text: String) -> (entries: [PlaylistEntry], header: PlaylistHeader, ok: Bool) { parse(Data(text.utf8)) }
    private func parse(_ data: Data) -> (entries: [PlaylistEntry], header: PlaylistHeader, ok: Bool) {
        var parser = M3UParser(), entries: [PlaylistEntry] = []
        let ok = parser.parse(data) { entries.append($0) }
        return (entries, parser.header, ok)
    }

    @Test func readsWhatPlaylistsReallyLookLike() {
        let r = parse("""
        #EXTM3U url-tvg="http://a/1.xml.gz, http://a/2.xml" catchup="shift"\r
        #EXTINF:-1 tvg-id="NHK.jp@SD" tvg-name="NHK" tvg-logo="http://l/a,b.png" group-title="News;General" tvg-chno="1" http-user-agent="UA/1",NHK, 総合 (1080p)\r
        #EXTVLCOPT:http-referrer=http://r/\r
        http://h/日本 語.m3u8\r
        \r
        #EXTGRP:Grouped\r
        #EXTINF:-1,Second\r
        http://h/2.ts|User-Agent=X%20Y&Referer=http://z/\r
        rtsp://h/3\r
        """)
        #expect(r.ok)
        #expect(r.header.guideURLs == ["http://a/1.xml.gz", "http://a/2.xml"])
        #expect(r.entries.count == 3)
        let first = r.entries[0]
        #expect(first.name == "NHK, 総合 (1080p)")
        #expect(first.url == "http://h/日本 語.m3u8")
        #expect(first.group == "News")
        #expect(first.logo == "http://l/a,b.png")
        #expect(first.number == 1)
        #expect(first.headers == ["User-Agent": "UA/1", "Referer": "http://r/"])
        #expect(first.catchup?.mode == .shift)
        #expect(r.entries[1].group == "Grouped")
        #expect(r.entries[1].url == "http://h/2.ts")
        #expect(r.entries[1].headers == ["User-Agent": "X Y", "Referer": "http://z/"])
        #expect(Address.url(first.url) != nil)
    }

    @Test func readsShiftJIS() throws {
        let text = "#EXTM3U\n#EXTINF:-1 group-title=\"地上波\",日本テレビ\nhttp://h/1\n"
        for encoding in [String.Encoding.shiftJIS, .japaneseEUC] {
            let r = parse(try #require(text.data(using: encoding)))
            #expect(r.entries.first?.name == "日本テレビ", "\(encoding)")
            #expect(r.entries.first?.group == "地上波")
        }
    }

    @Test func oneDamagedNameDoesNotGarbleTheRest() {
        var data = Data("#EXTM3U\n#EXTINF:-1,日本テレビ\nhttp://h/1\n#EXTINF:-1,".utf8)
        data += Data("放送".utf8).dropLast() + Data("\nhttp://h/2\n#EXTINF:-1,テレビ朝日\nhttp://h/3\n".utf8)
        let names = parse(data).entries.map(\.name)
        #expect(names.count == 3 && names[0] == "日本テレビ" && names[2] == "テレビ朝日")
    }

    @Test func survivesDamage() {
        #expect(!parse("<html>nope</html>").ok)
        #expect(parse("").entries.isEmpty)
        #expect(parse("#EXTM3U\n#EXTINF:-1 tvg-id=\"open,Name\nhttp://h/1").entries.count == 1)
        #expect(parse("#EXTM3U\n#EXTINF\n#EXTINF:\n=\n,\nhttp://h/1").entries.count == 1)
        #expect(parse("\u{FEFF}#EXTM3U\n#EXTINF:-1,A\nhttp://h/1").entries.first?.name == "A")
        #expect(M3UParser.isStream(Data("#EXTM3U\n#EXT-X-TARGETDURATION:6\n".utf8)))
    }

    @Test func marksProtectedChannels() {
        let r = parse("#EXTM3U\n#KODIPROP:inputstream.adaptive.license_type=com.widevine.alpha\n#EXTINF:-1,A\nhttp://h/1\n")
        #expect(r.entries.first?.isProtected == true)
    }

    @Test func tellsFilesFromChannels() {
        func kind(_ name: String, _ url: String, _ duration: Double = -1) -> Importer.Classified {
            var e = PlaylistEntry()
            e.name = name; e.url = url; e.duration = duration
            return Importer.classify(e)
        }
        #expect(kind("NHK", "http://h/live/u/p/1.ts") == .channel)
        #expect(kind("NHK", "http://h/a.m3u8") == .channel)
        #expect(kind("Film (2020)", "http://h/movie/u/p/1.mkv") == .movie)
        #expect(kind("Show S02E05 Title", "http://h/series/u/p/1.mp4") == .episode(series: "Show", season: 2, number: 5, title: "Title"))
        #expect(kind("アニメ 第１２話 海へ", "http://h/1.mp4") == .episode(series: "アニメ", season: 1, number: 12, title: "海へ"))
        #expect(kind("アニメ #3", "http://h/1.mp4") == .episode(series: "アニメ", season: 1, number: 3, title: ""))
    }
}

@Suite struct CatchupTests {
    private let start = Date(timeIntervalSince1970: 1_798_700_400), stop = Date(timeIntervalSince1970: 1_798_704_000), now = Date(timeIntervalSince1970: 1_798_750_000)
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    private func url(_ info: CatchupInfo, _ stream: String) -> String? { info.url(for: stream, start: start, stop: stop, now: now, timeZone: tokyo) }

    @Test func everyModeMakesItsAddress() {
        #expect(url(.init(mode: .full, template: "http://h/{utc}/{duration}/{lutc}"), "x") == "http://h/1798700400/3600/1798750000")
        #expect(url(.init(mode: .append, template: "?utc=${start}&d={duration:60}"), "http://h/a") == "http://h/a?utc=1798700400&d=60")
        #expect(url(.init(mode: .shift), "http://h/a?b=1") == "http://h/a?b=1&utc=1798700400&lutc=1798750000")
        #expect(url(.init(mode: .flussonic), "http://h/ch/mono.m3u8?token=1") == "http://h/ch/timeshift_rel-49600.m3u8?token=1")
        #expect(url(.init(mode: .xtream), "http://h:80/live/u/p/7.ts") == "http://h:80/timeshift/u/p/60/2026-12-31:16-00/7.ts")
        #expect(url(.init(mode: .full, template: "{utc:YmdHMS}"), "x") == "20261231160000")
        #expect(url(.init(mode: .full), "x") == nil)
        #expect(url(.init(mode: .shift, correction: 1), "http://h/a") == "http://h/a?utc=1798704000&lutc=1798750000")
    }
}

import Foundation
import GRDB
import Testing
@testable import TabiCatalog

@Suite struct CatalogTests {
    private static let playlist = """
    #EXTM3U url-tvg="GUIDE"
    #EXTINF:-1 tvg-id="nhk.jp@HD" group-title="地上波" tvg-chno="1",ＮＨＫ総合・東京
    http://h/nhk.ts
    #EXTINF:-1 group-title="地上波",日本テレビ
    http://h/ntv.ts
    #EXTINF:-1 group-title="BS" catchup="shift" catchup-days="5",BSフジ・181
    http://h/fuji.ts
    #EXTINF:-1 group-title="BS",Same
    http://h/s1
    #EXTINF:-1 group-title="BS",Same
    http://h/s2
    #EXTINF:-1 group-title="映画",七人の侍
    http://h/movie/7.mp4
    #EXTINF:-1 group-title="Series",Show S01E02 Two
    http://h/series/2.mp4
    #EXTINF:-1 group-title="Series",Show S01E01 One
    http://h/series/1.mp4
    """

    private static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Tokyo")
        f.dateFormat = "yyyyMMddHHmmss Z"
        return f.string(from: date)
    }

    private static func guide(_ now: Date, title: String = "大河ドラマ") -> String {
        func p(_ id: String, _ from: Double, _ to: Double?, _ title: String) -> String {
            "<programme channel=\"\(id)\" start=\"\(stamp(now.addingTimeInterval(from * 60)))\"\(to.map { " stop=\"\(stamp(now.addingTimeInterval($0 * 60)))\"" } ?? "")><title>\(title)</title></programme>"
        }
        return "<tv><channel id=\"nhk.jp\"><display-name>NHK G</display-name></channel><channel id=\"4\"><display-name>日本テレビ</display-name><display-name>4.1</display-name></channel>"
            + "<channel id=\"8\"><display-name>ＢＳフジ</display-name><icon src=\"http://l/8\"/></channel>"
            + p("nhk.jp", -30, 30, title) + p("nhk.jp", 30, 60, "[字]ニュース") + p("4", -60, nil, "プロ野球") + p("4", 20, 80, "映画") + p("8", -10, 25, "A") + p("8", 20, 40, "B") + "</tv>"
    }

    /// A server with the playlist and its guide, already imported.
    private func imported(_ catalog: Catalog) async throws -> (Server, Source, Refresher) {
        let server = try await Server { _, _ in .init() }
        let root = server.root.absoluteString
        server.answer { path, _ in path == "/guide" ? .init(Self.guide(.now)) : .init(Self.playlist.replacing("GUIDE", with: root + "/guide")) }
        let source = try await catalog.add(Source(kind: .playlist, name: "s", url: root + "/list.m3u"))
        let refresher = Refresher(catalog: catalog)
        try await refresher.refresh(source.id)
        return (server, source, refresher)
    }

    @Test func importsAPlaylistWithItsGuide() async throws {
        let box = try Box(), catalog = box.catalog
        let (_, _, _) = try await imported(catalog)
        let groups = try await catalog.groups()
        #expect(groups.map(\.name) == ["地上波", "BS"])
        #expect(groups.map(\.count) == [2, 3])
        let channels = try await catalog.channels(in: .all)
        #expect(channels.map(\.name) == ["ＮＨＫ総合・東京", "日本テレビ", "BSフジ・181", "Same", "Same"])
        #expect(channels.map(\.number) == [1, 4, nil, nil, nil])
        #expect(channels.map(\.hasGuide) == [true, true, true, false, false])
        #expect(channels[2].catchupDays == 5)
        #expect(channels[2].logo == "http://l/8")
        #expect(try await catalog.channels(in: .group(groups[1].id)).count == 3)

        let on = try await catalog.nowAndNext(channels.map(\.id))
        #expect(on[channels[0].id]?.now?.title == "大河ドラマ")
        #expect(on[channels[0].id]?.next?.title == "ニュース")
        #expect(on[channels[0].id]?.next?.marks == .captions)
        // An open end lasts until the next programme.
        let baseball = try #require(on[channels[1].id]?.now), film = try #require(on[channels[1].id]?.next)
        #expect(baseball.isOpen && baseball.stop == film.start)
        #expect(on[channels[3].id] == nil)

        let day = try await catalog.programmes([channels[2].id], from: .now, to: .now.addingTimeInterval(3600))
        let list = try #require(day[channels[2].id])
        #expect(list.map(\.title) == ["A", "B"])
        #expect(list[0].stop == list[1].start, "overlaps are cut")

        #expect(try await catalog.movies().map(\.name) == ["七人の侍"])
        let series = try await catalog.series()
        #expect(series.map(\.name) == ["Show"])
        #expect(try await catalog.storedEpisodes(of: series[0].id).map(\.title) == ["One", "Two"])
    }

    @Test func aRefreshKeepsFavoritesHistoryAndIdentity() async throws {
        let box = try Box(), catalog = box.catalog
        let (server, source, refresher) = try await imported(catalog)
        let before = try await catalog.channels(in: .all)
        try await catalog.setFavorite(before[1].id, true)
        try await catalog.setFavorite(before[0].id, true)
        try await catalog.markWatched(before[2].id)
        let movie = try #require(try await catalog.movies().first)
        try await catalog.setProgress(.movie(movie.id), position: 600, duration: 7200)

        // New addresses, one channel gone, one new in front.
        server.answer { path, _ in
            path == "/guide" ? .init(Self.guide(.now)) : .init("#EXTM3U\n#EXTINF:-1,New\nhttp://h/new\n" + Self.playlist.replacing("http://h/", with: "http://token/")
                .replacing("#EXTINF:-1 group-title=\"地上波\",日本テレビ\nhttp://token/ntv.ts\n", with: ""))
        }
        try await refresher.refresh(source.id)
        let after = try await catalog.channels(in: .all)
        #expect(after.first?.name == "New")
        #expect(after.first { $0.name == "ＮＨＫ総合・東京" }?.id == before[0].id)
        #expect(!after.contains { $0.name == "日本テレビ" })
        let favorites = try await catalog.channels(in: .favorites)
        #expect(favorites.map(\.id) == [before[1].id, before[0].id])
        #expect(favorites.map(\.isMissing) == [true, false])
        #expect(try await catalog.channels(in: .recents).map(\.id) == [before[2].id])
        #expect(try await catalog.playable(channel: before[0].id)?.url.absoluteString == "http://token/nhk.ts")
        #expect(try await catalog.movies().first?.resume == 600)
        try await catalog.sortFavorites([before[0].id, before[1].id])
        #expect(try await catalog.channels(in: .favorites).map(\.id) == [before[0].id, before[1].id])
    }

    @Test func aFailedRefreshKeepsTheChannels() async throws {
        let box = try Box(), catalog = box.catalog
        let (server, source, refresher) = try await imported(catalog)
        for (answer, problem) in [(Server.Answer(status: 503), Source.Problem.server), (.init(status: 403), .wrongLogin), (.init("<!DOCTYPE html PUBLIC \"-//W3C//DTD\" \"http://www.w3.org/x.dtd\">\n<html xmlns=\"http://www.w3.org/1999/xhtml\">\n<a href=\"http://h/\">Suspended</a>"), .notAPlaylist), (.init("#EXTM3U\n"), .empty)] {
            server.answer { _, _ in answer }
            await #expect(throws: CatalogError.self) { try await refresher.refresh(source.id) }
            #expect(try await catalog.source(source.id)?.problem == problem)
            #expect(try await catalog.channels(in: .all).count == 5)
        }
        #expect(await refresher.activity.isEmpty)
    }

    @Test func aNewGuideKeepsThePastForCatchup() async throws {
        let box = try Box(), catalog = box.catalog
        let (_, source, _) = try await imported(catalog)
        let current = try #require(try await catalog.source(source.id))
        let later = Date.now.addingTimeInterval(3 * 3600)
        try await Importer(catalog: catalog, source: current).guide(Data(Self.guide(later, title: "後").utf8))
        let id = try await catalog.channels(in: .all)[0].id
        let list = try await catalog.programmes([id], from: .now.addingTimeInterval(-7200), to: later.addingTimeInterval(7200))[id] ?? []
        #expect(list.map(\.title) == ["大河ドラマ", "ニュース", "後", "ニュース"])
    }

    @Test func searchFindsNamesReadingsNumbersAndProgrammes() async throws {
        let box = try Box(), catalog = box.catalog
        _ = try await imported(catalog)
        func names(_ text: String) async throws -> [String] { try await catalog.search(text).channels.map(\.name) }
        #expect(try await names("nhk") == ["ＮＨＫ総合・東京"])
        #expect(try await names("ｎｈｋ") == ["ＮＨＫ総合・東京"])
        #expect(try await names("terebi") == ["日本テレビ"])
        #expect(try await names("ふじ") == ["BSフジ・181"])
        #expect(try await names("4").first == "日本テレビ")
        #expect(try await names("100%").isEmpty)
        #expect(try await names("zzz").isEmpty)
        let found = try await catalog.search("大河")
        #expect(found.broadcasts.map(\.programme.title) == ["大河ドラマ"])
        #expect(found.broadcasts.first?.channel.name == "ＮＨＫ総合・東京")
        #expect(try await catalog.search("samurai").movies.map(\.name) == ["七人の侍"])
        #expect(try await catalog.search("七人").movies.count == 1)
        #expect(try await catalog.search("show").series.count == 1)
    }

    @Test func progressResumesAndFinishes() async throws {
        let box = try Box(), catalog = box.catalog
        _ = try await imported(catalog)
        let movie = try #require(try await catalog.movies().first), series = try #require(try await catalog.series().first)
        let episodes = try await catalog.storedEpisodes(of: series.id)
        try await catalog.setProgress(.movie(movie.id), position: 20, duration: 7200)
        #expect(try await catalog.unfinished().isEmpty)
        try await catalog.setProgress(.movie(movie.id), position: 900, duration: 7200)
        try await catalog.setProgress(.episode(episodes[0].id), position: 300, duration: 1500)
        let unfinished = try await catalog.unfinished()
        #expect(unfinished.count == 2)
        #expect(try await catalog.resume(.movie(movie.id)) == 900)
        #expect(try await catalog.resume(.episode(episodes[0].id)) == 300)
        guard case .episode(let e, let s)? = unfinished.first else { Issue.record("newest first"); return }
        #expect(e.id == episodes[0].id && s.id == series.id)
        try await catalog.setProgress(.movie(movie.id), position: 7100, duration: 7200)
        #expect(try await catalog.unfinished().count == 1)
        #expect(try await catalog.resume(.movie(movie.id)) == 0)
        #expect(try await catalog.movies().first?.isWatched == true)
        #expect(try await catalog.playable(.episode(episodes[0].id))?.url.absoluteString == "http://h/series/1.mp4")
    }

    @Test func catchupUsesTheChannelsTemplate() async throws {
        let box = try Box(), catalog = box.catalog
        _ = try await imported(catalog)
        let channel = try await catalog.channels(in: .all)[2]
        let programme = try #require(try await catalog.nowAndNext([channel.id])[channel.id]?.now)
        let url = try await catalog.playable(channel: channel.id, programme: programme)?.url.absoluteString
        #expect(url?.hasPrefix("http://h/fuji.ts?utc=\(programme.start.unix)&lutc=") == true)
        #expect(channel.keeps(programme))
        #expect(!channel.keeps(programme, at: programme.start.addingTimeInterval(-1)))
        #expect(!channel.keeps(programme, at: programme.start.addingTimeInterval(Double(channel.catchupDays) * 86400 + 60)))
        let other = try await catalog.channels(in: .all)[0]
        #expect(!other.keeps(programme))
        #expect(try await catalog.playable(channel: other.id, programme: programme) == nil)
    }

    @Test func removingASourceRemovesEverything() async throws {
        let box = try Box(), catalog = box.catalog
        let (_, source, _) = try await imported(catalog)
        try await catalog.remove(source: source.id)
        for table in ["source", "channel", "channelGroup", "guideChannel", "programme", "movie", "series", "episode"] {
            #expect(try await catalog.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM \(table)") } == 0, "\(table)")
        }
    }

    @Test func onlyTheOwnerCanReadTheDatabase() throws {
        let box = try Box()
        for file in try FileManager.default.contentsOfDirectory(at: box.folder, includingPropertiesForKeys: nil) {
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            #expect((mode ?? 0) & 0o077 == 0, "\(file.lastPathComponent)")
        }
        let source = Source(kind: .xtream, name: "n", url: "http://secret-host", username: "secret-user", password: "secret-pass")
        #expect(!"\(source)".contains("secret") && !String(reflecting: source).contains("secret"))
        var dumped = ""
        dump(source, to: &dumped)
        #expect(!dumped.contains("secret"))
    }

    /// Both write through the one writing connection, batch by batch.
    @Test func guidesOfTwoSourcesDoNotMix() async throws {
        let box = try Box(), catalog = box.catalog
        func big(_ title: String) -> Data {
            let rows = (0 ..< 6000).map { "<programme channel=\"c\" start=\"\(Self.stamp(Date(timeIntervalSince1970: 1_800_000_000 + Double($0) * 60)))\"><title>\(title)</title></programme>" }
            return Data("<tv><channel id=\"c\"><display-name>C</display-name></channel>\(rows.joined())</tv>".utf8)
        }
        let a = try await catalog.add(Source(kind: .playlist, name: "a", url: "http://a")), b = try await catalog.add(Source(kind: .playlist, name: "b", url: "http://b"))
        async let first: Void = Importer(catalog: catalog, source: a).guide(big("A"))
        async let second: Void = Importer(catalog: catalog, source: b).guide(big("B"))
        _ = try await (first, second)
        for (source, title) in [(a, "A"), (b, "B")] {
            let titles = try await catalog.pool.read {
                try String.fetchAll($0, sql: "SELECT p.title FROM programme p JOIN guideChannel g ON g.id = p.guideChannelID WHERE g.sourceID = ?", arguments: [source.id])
            }
            #expect(titles.count == 6000 && Set(titles) == [title])
        }
    }

    @Test func rowsOfABrokenOffImportDoNotLinger() async throws {
        let box = try Box(), catalog = box.catalog
        let source = try await catalog.add(Source(kind: .playlist, name: "a", url: "http://a"))
        func list(_ names: [String]) -> Data { Data(("#EXTM3U\n" + names.map { "#EXTINF:-1 group-title=\"\($0.first!)\",\($0)\nhttp://h/\($0)\n" }.joined()).utf8) }
        try await Importer(catalog: catalog, source: source).playlist(list(["A1", "B1"]))
        let many = Task { try await Importer(catalog: catalog, source: source).playlist(list(["X0"] + (0 ..< 200_000).map { "Y\($0)" })) }
        while try await catalog.channels(in: .all).count < 3 { try await Task.sleep(for: .milliseconds(2)) }
        many.cancel()
        await #expect(throws: CancellationError.self) { try await many.value }
        // The provider also moved its groups.
        try await Importer(catalog: catalog, source: source).playlist(list(["B1", "A1"]))
        #expect(try await catalog.channels(in: .all).map(\.name) == ["B1", "A1"])
        #expect(try await catalog.groups().map(\.name) == ["B", "A"])
    }

    @Test func nonsenseNumbersDoNoHarm() async throws {
        let box = try Box(), catalog = box.catalog
        let source = try await catalog.add(Source(kind: .playlist, name: "a", url: "http://a"))
        let list = ["inf", "nan", "1e300", "-9"].map { "#EXTINF:-1 tvg-id=\"nhk.jp\" tvg-shift=\"\($0)\" catchup=\"shift\" catchup-correction=\"\($0)\" catchup-days=\"99999999\",\($0)\nhttp://h/\($0)\n" }
        try await Importer(catalog: catalog, source: source).playlist(Data(("#EXTM3U url-tvg=\"file:///etc/hosts\"\n" + list.joined()).utf8))
        #expect(try await catalog.source(source.id)?.guideURLs == [])
        try await Importer(catalog: catalog, source: source).guide(Data(Self.guide(.now).utf8))
        let channels = try await catalog.channels(in: .all)
        #expect(channels.count == 4)
        let on = try await catalog.nowAndNext(channels.map(\.id))
        #expect(on[channels[0].id]?.now?.title == "大河ドラマ")
        // Nine hours earlier it is long over there, also for the search.
        #expect(on[channels[3].id]?.now == nil)
        _ = try await catalog.playable(channel: channels[3].id, programme: #require(on[channels[0].id]?.now))
    }

    @Test func aRenamedGuideChannelTakesOver() async throws {
        let box = try Box(), catalog = box.catalog
        let (_, source, _) = try await imported(catalog)
        let current = try #require(try await catalog.source(source.id))
        try await catalog.pool.write { try $0.execute(sql: "UPDATE guideChannel SET seenAt = seenAt - 100") }
        try await Importer(catalog: catalog, source: current).guide(Data(Self.guide(.now, title: "x").replacing("\"4\"", with: "\"new4\"").replacing("プロ野球", with: "相撲").utf8))
        let channel = try await catalog.channels(in: .all)[1]
        #expect(try await catalog.nowAndNext([channel.id])[channel.id]?.now?.title == "相撲")
    }

    @Test func changesAreAnnounced() async throws {
        let box = try Box(), catalog = box.catalog
        let changes = catalog.changes()
        let (_, source, _) = try await imported(catalog)
        var seen: Set<Catalog.Change> = []
        for await change in changes {
            seen.insert(change)
            if seen.isSuperset(of: [.sources, .channels(source: source.id), .guide(source: source.id), .library(source: source.id)]) { break }
        }
    }

    @Test func dueSourcesRefreshOnTheirOwn() async throws {
        let box = try Box(), catalog = box.catalog
        let (server, _, refresher) = try await imported(catalog)
        let count = server.requests.count
        await refresher.refreshDue()
        #expect(server.requests.count == count)
        await refresher.refreshDue(now: .now.addingTimeInterval(13 * 3600))
        #expect(server.requests.count == count + 2)
    }
}

@Suite struct XtreamTests {
    private static func panel(_ path: String, _ q: [String: String]) -> Server.Answer {
        if path == "/xmltv.php" { return .init("<tv></tv>") }
        guard path == "/player_api.php" else { return .init(status: 404) }
        guard q["username"] == "u ser", q["password"] == "p+w/d" else { return .init(#"{"user_info":{"auth":0}}"#) }
        switch q["action"] {
        case nil: return .init(#"{"user_info":{"auth":"1","status":"Active","exp_date":"4102444800","max_connections":"1"},"server_info":{"timezone":"Asia/Tokyo"}}"#)
        case "get_live_categories": return .init(#"[{"category_id":"1","category_name":"地上波"},{"category_id":2,"category_name":"BS"}]"#)
        case "get_live_streams": return .init(#"[{"num":1,"name":"NHK","stream_id":"10","category_id":1,"tv_archive":"1","tv_archive_duration":"3","epg_channel_id":null},{"name":false,"stream_id":[]},{"num":"x","name":5,"stream_id":11,"category_id":"2","tv_archive":0}]"#)
        case "get_vod_categories": return .init("false")
        case "get_vod_streams": return .init(#"[{"name":"Film","stream_id":20,"container_extension":"mkv","category_id":"9"}]"#)
        case "get_series_categories": return .init("[]")
        case "get_series": return .init(#"[{"series_id":30,"name":"Show","cover":"","plot":"P"}]"#)
        case "get_series_info": return .init(#"{"seasons":[],"episodes":{"2":[{"id":"33","episode_num":1,"title":"C","season":2,"container_extension":"mp4","info":[]}],"1":[{"id":"31","episode_num":"1","title":"A","season":1,"info":{"duration_secs":"60"}},{"id":32,"episode_num":2,"title":"B","season":1}]}}"#)
        default: return .init(status: 404)
        }
    }

    @Test func importsAnUntidyPanel() async throws {
        let box = try Box(), catalog = box.catalog
        let server = try await Server(Self.panel)
        let source = try await catalog.add(Source(kind: .xtream, name: "x", url: server.root.absoluteString, username: "u ser", password: "p+w/d"))
        let refresher = Refresher(catalog: catalog)
        try await refresher.refresh(source.id)
        let channels = try await catalog.channels(in: .all)
        #expect(channels.map(\.name) == ["NHK", "5"])
        #expect(channels[0].catchupDays == 3)
        #expect(try await catalog.groups().map(\.name) == ["地上波", "BS"])
        let root = server.root.absoluteString
        #expect(try await catalog.playable(channel: channels[0].id)?.url.absoluteString == root + "/live/u%20ser/p+w%2Fd/10.ts")
        let film = try #require(try await catalog.movies().first)
        #expect(try await catalog.playable(.movie(film.id))?.url.absoluteString == root + "/movie/u%20ser/p+w%2Fd/20.mkv")
        let series = try #require(try await catalog.series().first)
        let episodes = try await refresher.episodes(of: series)
        #expect(episodes.map(\.title) == ["A", "B", "C"])
        #expect(try await catalog.playable(.episode(episodes[2].id))?.url.absoluteString == root + "/series/u%20ser/p+w%2Fd/33.mp4")
        let start = Date(timeIntervalSince1970: 1_798_700_400)
        let programme = Programme(row: ["start": start.unix, "stop": start.unix + 3600, "isOpen": false, "title": "t", "marks": 0], shift: 0)
        #expect(try await catalog.playable(channel: channels[0].id, programme: programme)?.url.absoluteString == root + "/timeshift/u%20ser/p+w%2Fd/60/2026-12-31:16-00/10.ts")
    }

    /// A panel in trouble must not cost resume positions.
    @Test func brokenAnswersKeepWhatIsThere() async throws {
        let box = try Box(), catalog = box.catalog
        let server = try await Server(Self.panel)
        let source = try await catalog.add(Source(kind: .xtream, name: "x", url: server.root.absoluteString, username: "u ser", password: "p+w/d"))
        let refresher = Refresher(catalog: catalog)
        try await refresher.refresh(source.id)
        let film = try #require(try await catalog.movies().first), series = try #require(try await catalog.series().first)
        try await catalog.setProgress(.movie(film.id), position: 600, duration: 7200)
        let episode = try #require(try await refresher.episodes(of: series).first)
        try await catalog.setProgress(.episode(episode.id), position: 600, duration: 7200)
        server.answer { path, q in
            switch q["action"] {
            case "get_vod_streams": .init("[{\"name\":\"Fil")
            case "get_series": .init("<html>busy</html>")
            case "get_series_info": .init("{}")
            case "get_live_streams": .init(#"[{"num":1e300,"name":"NHK","stream_id":"nan"},{"num":1,"name":"NHK","stream_id":"10"}]"#)
            default: Self.panel(path, q)
            }
        }
        try await refresher.refresh(source.id)
        #expect(try await catalog.channels(in: .all).map(\.name) == ["NHK"])
        #expect(try await catalog.movies().first?.resume == 600)
        try await catalog.pool.write { try $0.execute(sql: "UPDATE series SET episodesAt = 0") }
        #expect(try await refresher.episodes(of: series).first?.resume == 600)
    }

    /// The stream never ends, so nothing may wait for it.
    @Test(.timeLimit(.minutes(1))) func oneStreamIsAChannelOfItsOwn() async throws {
        let box = try Box(), catalog = box.catalog
        var packet = Data(count: 188)
        packet[0] = 0x47
        let body = (0 ..< 40).reduce(into: Data()) { data, _ in data += packet }
        let server = try await Server { _, _ in .init(data: body) }
        let address = server.root.absoluteString + "/play/tv"
        guard case .source(let found) = try await SourceDetector().detect(address) else { Issue.record("not found"); return }
        let source = try await catalog.add(found)
        try await Refresher(catalog: catalog).refresh(source.id)
        let channel = try #require(try await catalog.channels(in: .all).first)
        #expect(try await catalog.playable(channel: channel.id)?.url.absoluteString == address)
    }

    @Test func anEmptyGuideDoesNotKeepTheSourceDue() async throws {
        let box = try Box(), catalog = box.catalog
        let server = try await Server(Self.panel)
        let source = try await catalog.add(Source(kind: .xtream, name: "x", url: server.root.absoluteString, username: "u ser", password: "p+w/d"))
        let refresher = Refresher(catalog: catalog)
        try await refresher.refresh(source.id)
        let count = server.requests.count
        await refresher.refreshDue()
        #expect(server.requests.count == count)
    }

    @Test func aRestartUsesTheNewAddress() async throws {
        let box = try Box(), catalog = box.catalog
        let server = try await Server { path, _ in
            if path == "/old.m3u" { Thread.sleep(forTimeInterval: 0.3) }
            return .init("#EXTM3U\n#EXTINF:-1,\(path == "/old.m3u" ? "Old" : "New")\nhttp://h/1.ts\n")
        }
        var source = try await catalog.add(Source(kind: .playlist, name: "s", url: server.root.absoluteString + "/old.m3u"))
        let refresher = Refresher(catalog: catalog), id = source.id
        async let first: Void? = try? await refresher.refresh(id)
        try await Task.sleep(for: .milliseconds(80))
        source.url = server.root.absoluteString + "/new.m3u"
        try await catalog.update(source)
        try await refresher.restart(id)
        _ = await first
        #expect(try await catalog.channels(in: .all).map(\.name) == ["New"])
    }

    @Test func aWrongLoginIsNoted() async throws {
        let box = try Box(), catalog = box.catalog
        let server = try await Server(Self.panel)
        let source = try await catalog.add(Source(kind: .xtream, name: "x", url: server.root.absoluteString, username: "u", password: "p"))
        await #expect(throws: CatalogError.wrongLogin) { try await Refresher(catalog: catalog).refresh(source.id) }
        #expect(try await catalog.source(source.id)?.problem == .wrongLogin)
    }

    @Test func pastedTextIsUnderstood() async throws {
        let server = try await Server { path, q in path == "/list.m3u" ? .init("#EXTM3U\n#EXTINF:-1,A\nhttp://h/1") : path == "/page" ? .init("<html>") : Self.panel(path, q) }
        let root = server.root.absoluteString, detector = SourceDetector()
        let account = Source(kind: .xtream, name: "127.0.0.1", url: root, username: "u ser", password: "p+w/d")
        #expect(try await detector.detect("  \(root)/list.m3u \n") == .source(Source(kind: .playlist, name: "127.0.0.1", url: root + "/list.m3u")))
        #expect(try await detector.detect("\(root)/get.php?username=u%20ser&password=p%2Bw%2Fd&type=m3u_plus") == .source(account))
        #expect(try await detector.detect(root) == .needsLogin(server: root))
        #expect(try await detector.detect(root, username: "u ser", password: "p+w/d") == .source(account))
        await #expect(throws: CatalogError.wrongLogin) { try await detector.detect("Host: \(root)\nUsername: a\nPassword: b") }
        await #expect(throws: CatalogError.notAPlaylist) { try await detector.detect("\(root)/page") }
        await #expect(throws: CatalogError.notAPlaylist) { try await detector.detect("hello") }
        // What the importer reads must not be turned away.
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).m3u")
        defer { try? FileManager.default.removeItem(at: file) }
        for (text, isList) in [("\u{FEFF}# mine\r\nhttp://h/1.ts\r\nhttp://h/2.ts\r\n", true), ("Look at\nhttp://h/1.ts", false), ("# nothing", false)] {
            try Data(text.utf8).write(to: file)
            #expect(try await SourceDetector.isPlaylist(file: file) == isList)
        }
        await #expect(throws: CatalogError.notFound) { try await detector.detect("\(root)/nothing.m3u") }
    }

    @Test func tunerServersAreFoundByTheirBareAddress() async throws {
        let mirakurun = try await Server { path, _ in path == "/api/iptv/playlist" ? .init("#EXTM3U\n") : .init(status: 404) }
        #expect(try await SourceDetector().detect(mirakurun.root.absoluteString) == .source(Source(kind: .playlist, name: "127.0.0.1", url: mirakurun.root.absoluteString + "/api/iptv/playlist")))
        let station = try await Server { path, _ in
            path == "/api/config" ? .init(#"{"streamConfig":{"live":{"ts":{"m2ts":[{"name":"720p","isUnconverted":false},{"name":"無変換","isUnconverted":true}]}}}}"#) : .init(status: 404)
        }
        guard case .source(let source) = try await SourceDetector().detect(station.root.absoluteString) else { Issue.record("not found"); return }
        #expect(source.url.hasSuffix("/api/iptv/channel.m3u8?mode=1&isHalfWidth=true"))
        #expect(source.customGuideURL?.contains("/api/iptv/epg.xml") == true)
    }

    @Test func addressesAreFoundInsideText() {
        #expect(SourceDetector.address(in: "see <http://a.b:80/c> ok")?.absoluteString == "http://a.b:80/c")
        #expect(SourceDetector.address(in: "tv.example.com:8080")?.absoluteString == "http://tv.example.com:8080")
        #expect(SourceDetector.address(in: "192.168.0.2:40772")?.absoluteString == "http://192.168.0.2:40772")
        #expect(SourceDetector.address(in: "hello there") == nil)
        #expect(SourceDetector.login(in: "Username: joe\nPassword: x:1").map { [$0.0, $0.1] } == ["joe", "x:1"])
    }
}

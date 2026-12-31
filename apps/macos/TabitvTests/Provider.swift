import AppKit
@testable import TabiCatalog

/// A made-up Japanese provider with channels, a guide, films and series, all
/// served from this Mac.
enum Provider {
    static let channels = [("011", "あおぞら総合", "地上波"), ("021", "あおぞらEテレ", "地上波"), ("041", "みなとテレビ", "地上波"), ("051", "やまびこ放送", "地上波"), ("061", "ひかりテレビジョン", "地上波"),
                           ("071", "東都テレビ", "地上波"), ("081", "さくらテレビ", "地上波"), ("091", "Tokyo Bay MX", "地上波"), ("101", "BSあおぞら", "BS"), ("103", "BSプレミアム4K", "BS"),
                           ("141", "BSみなと", "BS"), ("151", "BSやまびこ", "BS"), ("161", "とてもとてもとても長い名前のチャンネルで一行には収まらないもの", "BS"), ("236", "アニマックス東都", "CS"), ("240", "映画ch", "CS"), ("250", "スポーツライブ", "CS")]
    static let programmes: [(String, String, String, Int)] = [
        ("NHKニュース 朝の[字][二]", "全国のニュースと天気をお伝えします。", "ニュース/報道", 60), ("連続ドラマ 坂の途中で (12)[解][字]", "東京の下町を舞台に、三世代の家族を描く。第12回。", "ドラマ", 15),
        ("あさのワイド", "暮らしに役立つ話題をたっぷりと。", "情報/ワイドショー", 105), ("野球中継 東都 対 港", "ドーム球場から生中継。延長の場合は以後の番組に変更があります。", "スポーツ", 180),
        ("星空のアニメ劇場 #7", "少年と流れ星の旅。", "アニメ/特撮", 30), ("日本の海 深海への挑戦", "最新の探査船が日本海溝に挑む。", "ドキュメンタリー/教養", 50), ("お笑い夜の部", "若手芸人が集合。", "バラエティ", 55),
        ("懐かしの名画 海辺の町", "1962年制作。", "映画", 120), ("うたの時間", "今週の歌。", "音楽", 25), ("手話ニュース", "", "福祉", 5), ("囲碁の時間", "解説付き。", "趣味/教育", 90),
    ]

    static func playlist(_ root: URL) -> String {
        var text = "#EXTM3U url-tvg=\"\(root.absoluteString)/guide.xml\"\n"
        for (index, c) in channels.enumerated() {
            let logo = index % 4 == 3 ? "" : " tvg-logo=\"\(root.absoluteString)/logo/\(index).png\""
            let catchup = index < 4 ? " catchup=\"append\" catchup-days=\"7\" catchup-source=\"?start=${start}\"" : ""
            text += "#EXTINF:-1 tvg-id=\"c\(index)\" tvg-chno=\"\(c.0)\"\(logo)\(catchup) group-title=\"\(c.2)\",\(c.1)\n\(root.absoluteString)/live/\(index).ts\n"
        }
        return text
    }

    static func guide(now: Date = .now) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Tokyo")
        format.dateFormat = "yyyyMMddHHmmss Z"
        var text = "<?xml version=\"1.0\"?><tv>"
        for index in channels.indices { text += "<channel id=\"c\(index)\"><display-name>\(channels[index].1)</display-name></channel>" }
        // One channel has no guide.
        for index in channels.indices where index != 5 {
            var time = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 86400).rounded(.down) * 86400 - 86400), n = index
            while time < now.addingTimeInterval(4 * 86400) {
                let p = programmes[n % programmes.count], stop = time.addingTimeInterval(Double(p.3) * 60)
                text += "<programme start=\"\(format.string(from: time))\" stop=\"\(format.string(from: stop))\" channel=\"c\(index)\"><title lang=\"ja\">\(p.0)</title><desc>\(p.1)</desc><category>\(p.2)</category></programme>"
                time = stop
                n += 1
            }
        }
        return text + "</tv>"
    }

    static func image(_ text: String, _ size: CGSize, hue: CGFloat) -> Data {
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSColor(hue: hue, saturation: 0.6, brightness: 0.7, alpha: 1).setFill()
        CGRect(origin: .zero, size: size).fill()
        NSAttributedString(string: text, attributes: [.font: NSFont.boldSystemFont(ofSize: size.height / 3), .foregroundColor: NSColor.white]).draw(at: CGPoint(x: 8, y: size.height / 3))
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }

    static func start() async throws -> Server {
        let live = try Fixtures.live(), movie = try Data(contentsOf: Fixtures.movie())
        let server = try await Server { _, _ in .init(status: 404) }
        let root = server.root
        let logos = channels.indices.map { index in DispatchQueue.main.sync { image(String(channels[index].1.prefix(2)), CGSize(width: 160, height: 90), hue: CGFloat(index) / 16) } }
        server.answer { path, query in
            switch path {
            case "/list.m3u": return .init(playlist(root))
            case "/guide.xml": return .init(guide())
            case let p where p.hasPrefix("/logo/"): return .init(data: logos[Int(p.dropFirst(6).dropLast(4))!])
            case let p where p.hasPrefix("/live/"): return .init(data: live)
            case let p where p.hasPrefix("/movie/") || p.hasPrefix("/series/"): return .init(data: movie)
            case "/player_api.php": return api(query, root)
            default: return .init(status: 404)
            }
        }
        return server
    }

    private static func api(_ q: [String: String], _ root: URL) -> Server.Answer {
        guard q["username"] == "user", q["password"] == "secret" else { return .init("{\"user_info\":{\"auth\":0}}") }
        func json(_ value: Any) -> Server.Answer { .init(data: try! JSONSerialization.data(withJSONObject: value)) }
        switch q["action"] {
        case nil: return json(["user_info": ["auth": 1, "status": "Active"], "server_info": ["url": "127.0.0.1"]])
        case "get_live_categories": return json([["category_id": "1", "category_name": "総合"]])
        case "get_live_streams": return json((1 ... 8).map { ["num": $0, "name": "チャンネル\($0)", "stream_id": $0, "category_id": "1"] as [String: Any] })
        case "get_vod_categories": return json([["category_id": "1", "category_name": "邦画"], ["category_id": "2", "category_name": "洋画"]])
        case "get_vod_streams": return json((1 ... 40).map { ["num": $0, "name": $0 == 3 ? "とても長い題名の映画がここにあるときの表示を確かめるための作品" : "映画 第\($0)作", "stream_id": $0, "category_id": "\($0 % 2 + 1)", "container_extension": "mp4", "stream_icon": $0 % 5 == 0 ? "" : "\(root.absoluteString)/logo/\($0 % 3).png"] as [String: Any] })
        case "get_series_categories": return json([["category_id": "1", "category_name": "ドラマ"]])
        case "get_series": return json((1 ... 12).map { ["num": $0, "name": "連続ドラマ\($0)", "series_id": $0, "category_id": "1", "cover": "\(root.absoluteString)/logo/\($0 % 3).png"] as [String: Any] })
        case "get_series_info":
            func season(_ s: Int) -> [[String: Any]] { (1 ... 10).map { ["id": "\(s * 100 + $0)", "episode_num": $0, "title": "第\($0)話 坂の途中で", "container_extension": "mp4", "season": s, "info": ["duration_secs": 2700]] } }
            return json(["episodes": ["1": season(1), "2": season(2)]])
        default: return json([Any]())
        }
    }
}

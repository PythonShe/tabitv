import Foundation

/// The top-level genres of Japanese broadcasting (ARIB STD-B10), which also
/// cover what other guides say.
public enum Genre: Int, Sendable, CaseIterable, Codable {
    case news = 0, sports, information, drama, music, variety, film, animation, documentary, stage, hobby, welfare
    case other = 15

    private static let words: [(Genre, [String])] = [
        (.animation, ["アニメ", "特撮", "anime", "animation", "cartoon", "动漫", "动画"]),
        (.news, ["ニュース", "報道", "news", "weather", "天気", "新闻"]),
        (.sports, ["スポーツ", "sport", "football", "soccer", "baseball", "野球", "体育"]),
        (.information, ["情報", "ワイドショー", "magazine", "talk", "lifestyle"]),
        (.drama, ["ドラマ", "drama", "series", "soap", "电视剧"]),
        (.music, ["音楽", "music", "concert", "音乐"]),
        (.variety, ["バラエティ", "variety", "comedy", "game", "entertainment", "reality", "综艺"]),
        (.film, ["映画", "movie", "film", "cinema", "电影"]),
        (.documentary, ["ドキュメンタリー", "教養", "documentary", "science", "nature", "history", "纪录"]),
        (.stage, ["劇場", "公演", "theatre", "theater", "opera", "ballet"]),
        (.hobby, ["趣味", "教育", "education", "hobby", "cooking", "travel", "kids", "children"]),
        (.welfare, ["福祉", "welfare"]),
    ]
    private static let folded = words.map { ($0.0, $0.1.map(Folding.fold)) }

    /// Reads any category text: ARIB names, or what other guides write.
    public init?(_ category: String) {
        let text = Folding.fold(category)
        guard !text.isEmpty else { return nil }
        // ARIB names start with the genre, so a prefix beats a mention.
        for (genre, words) in Self.folded where words.contains(where: text.hasPrefix) { self = genre; return }
        for (genre, words) in Self.folded where words.contains(where: text.contains) { self = genre; return }
        return nil
    }
}

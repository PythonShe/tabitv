import Foundation

/// Text folded so that the same name written differently compares equal.
///
/// Japanese lists mix full-width and half-width letters, hiragana and
/// katakana, several dashes and stray ideographic spaces.
public enum Folding {
    /// For searching and matching. Not meant to be shown.
    public static func fold(_ text: String) -> String {
        // The quick way for plain ASCII. A hyphen needs the long one, or it
        // would not equal its full-width form.
        if text.utf8.allSatisfy({ $0 < 0x80 && $0 != 0x2D }) {
            return String(decoding: text.utf8.lazy.filter { $0 > 0x20 && $0 != 0x7F }.map { (0x41 ... 0x5A).contains($0) ? $0 | 0x20 : $0 }, as: UTF8.self)
        }
        var out = String.UnicodeScalarView()
        for scalar in text.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars {
            switch scalar.value {
            case 0x20, 0x09, 0x0A, 0x0D, 0x3000, 0xA0, 0x200B ... 0x200F, 0xFEFF: continue
            // Middle dots only decorate names.
            case 0x30FB, 0xB7, 0x2022: continue
            // Dashes and long vowel marks are used for each other.
            case 0x2D, 0x2010 ... 0x2015, 0x2212, 0x30FC, 0x2500: out.append("\u{30FC}")
            case 0x7E, 0x301C, 0x3030: out.append("~")
            // Hiragana to katakana.
            case 0x3041 ... 0x3096, 0x309D, 0x309E: out.append(Unicode.Scalar(scalar.value + 0x60)!)
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    /// The forms a search may have been meant as: what was typed, and for
    /// Latin letters also the kana they spell.
    public static func queries(_ text: String) -> [String] {
        let folded = fold(text)
        guard !folded.isEmpty else { return [] }
        guard text.contains(where: \.isLetter), text.allSatisfy({ $0.isASCII }) else { return [folded] }
        let spelled = text.lowercased().replacing("-", with: "\u{30FC}")
        guard let kana = spelled.applyingTransform(.latinToHiragana, reverse: false) else { return [folded] }
        let reading = fold(kana)
        // Leftover Latin letters mean it was not romaji.
        guard !reading.contains(where: { $0.isASCII && $0.isLetter }), reading.count > 1 else { return [folded] }
        let long = lengthened(reading)
        return long == reading ? [folded, reading] : [folded, reading, long]
    }

    /// Writes a repeated vowel as a long one: loanwords have the mark where
    /// romaji has two vowels.
    private static func lengthened(_ kana: String) -> String {
        var out = "", vowel: Character?
        for c in kana {
            let latin = String(c).applyingTransform(.toLatin, reverse: false)
            if let last = vowel, let latin, latin.count == 1, latin.first == last || (last == "o" && latin == "u") || (last == "e" && latin == "i") {
                out.append("\u{30FC}")
                vowel = nil
            } else {
                out.append(c)
                vowel = latin?.last
            }
        }
        return out
    }

    /// How a name with kanji is read, in folded katakana. Dictionaries get
    /// proper names wrong at times, so this only adds matches.
    public static func reading(_ text: String) -> String? {
        guard text.unicodeScalars.contains(where: { (0x4E00 ... 0x9FFF).contains($0.value) }) else { return nil }
        let range = CFRange(location: 0, length: (text as NSString).length)
        guard let tokenizer = CFStringTokenizerCreate(nil, text as CFString, range, kCFStringTokenizerUnitWord,
                                                      Locale(identifier: "ja_JP") as CFLocale) else { return nil }
        var out = ""
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
               let kana = latin.applyingTransform(.latinToHiragana, reverse: false) {
                out += kana
            }
        }
        return out.isEmpty ? nil : fold(out)
    }

    /// A channel name reduced to what identifies the channel, for matching a
    /// playlist to a guide.
    public static func channelKey(_ name: String) -> String {
        var key = name
        // Quality and status notes: "(1080p)", "[Not 24/7]", "【HD】". Not
        // 4K or 8K: those are channels of their own in Japan.
        key = key.replacing(/[\(\[（【［][^\)\]）】］]*[\)\]）】］]/, with: "")
        key = fold(key)
        key = key.replacing(/(fhd|uhd|hd|sd|hevc|h265|h264|1080[pi]?|720p|576[pi]?|480[pi]?)+$/, with: "")
        return key.isEmpty ? fold(name) : key
    }

    /// The national networks, as folded names of their main channels.
    private static let networks: [(id: String, names: [String])] = [
        ("nhk-g", ["nhk総合", "nhkgeneraltv", "nhkg"]), ("nhk-e", ["nhkeテレ", "eテレ", "nhk教育", "nhkeducationaltv", "nhke"]),
        ("ntv", ["日本テレビ", "日テレ", "nippontv"]), ("ex", ["テレビ朝日", "tvasahi"]), ("tbs", ["tbsテレビ", "tbstv"]),
        ("tx", ["テレビ東京", "tvtokyo"]), ("cx", ["フジテレビ", "fujitv"]), ("mx", ["tokyomx", "東京mx"]),
    ].map { ($0.0, $0.1.map(fold)) }

    /// Which national network a key names, in English or Japanese. A region or
    /// a call sign may follow, but not the name of a sister channel.
    public static func network(_ key: String) -> String? {
        for (id, names) in networks {
            for name in names where key.hasPrefix(name) {
                if key.dropFirst(name.count).wholeMatch(of: /\d{0,3}\p{Han}{0,3}(jo[a-z]{2}\x{30FC}dtv)?/) != nil { return id }
            }
        }
        return nil
    }

    /// The same without a trailing channel number, as in "BSフジ・181".
    public static func channelKeyWithoutNumber(_ key: String) -> String? {
        let short = key.replacing(/\d{1,4}$/, with: "")
        return short.count >= 2 && short != key ? short : nil
    }
}

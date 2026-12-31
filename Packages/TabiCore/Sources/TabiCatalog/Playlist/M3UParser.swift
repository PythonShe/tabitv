import Foundation

/// One entry of a playlist, as written.
public struct PlaylistEntry: Sendable, Equatable {
    public var name = ""
    public var url = ""
    public var group: String?
    public var guideID: String?
    public var guideName: String?
    public var logo: String?
    public var number: Int?
    public var isRadio = false
    public var headers: [String: String] = [:]
    public var catchup: CatchupInfo?
    /// Hours to move the guide by.
    public var guideShift: Double = 0
    public var isProtected = false
    public var duration: Double = -1
}

public struct PlaylistHeader: Sendable, Equatable {
    public var guideURLs: [String] = []
    var catchup: CatchupInfo?
}

/// Reads M3U the way it is found in the wild.
///
/// Works on bytes and hands entries out as it goes, so that a playlist with
/// a hundred thousand channels neither fills memory nor makes anyone wait.
public struct M3UParser {
    public private(set) var header = PlaylistHeader()
    private var encoding = String.Encoding.utf8

    public init() {}

    /// - Returns: false when the data is no playlist at all.
    @discardableResult
    public mutating func parse(_ data: Data, entry: (PlaylistEntry) throws -> Void) rethrows -> Bool {
        encoding = Self.encoding(of: data)
        var current = PlaylistEntry()
        var hasInfo = false, groupLine: String?, sawHeader = false, count = 0
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var start = 0
            if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { start = 3 }
            while start < bytes.count {
                let rest = UnsafeRawBufferPointer(rebasing: bytes[start...])
                let length = memchr(rest.baseAddress!, 0x0A, rest.count).map { rest.baseAddress!.distance(to: UnsafeRawPointer($0)) } ?? rest.count
                defer { start += length + 1 }
                guard let line = text(UnsafeRawBufferPointer(rebasing: rest[..<length])), !line.isEmpty else { continue }
                if line.hasPrefix("#") {
                    if line.hasPrefix("#EXTINF") {
                        // Options may come before the entry they belong to.
                        let early = hasInfo ? PlaylistEntry() : current
                        current = info(line)
                        current.headers.merge(early.headers) { own, _ in own }
                        current.isProtected = early.isProtected
                        hasInfo = true
                    } else if line.hasPrefix("#EXTM3U") {
                        sawHeader = true
                        readHeader(line)
                    } else if line.hasPrefix("#EXTGRP:") {
                        groupLine = clean(line.dropFirst(8))
                    } else if line.hasPrefix("#EXTVLCOPT:") {
                        option(line.dropFirst(11), &current)
                    } else if line.hasPrefix("#KODIPROP:") {
                        let property = line.dropFirst(10)
                        if property.contains("license_type") || property.contains("license_key") || property.contains("drm") { current.isProtected = true }
                    } else if line.hasPrefix("#EXT-X-") {
                        // An HLS stream, not a list of channels.
                        continue
                    }
                    continue
                }
                // Error pages are full of addresses, but not at the start.
                guard hasInfo || sawHeader || Self.startsWithScheme(line) else { continue }
                current.url = address(line, &current)
                if current.group == nil { current.group = groupLine }
                if current.name.isEmpty { current.name = current.guideName ?? URL(string: current.url)?.lastPathComponent ?? current.url }
                if Self.startsWithScheme(current.url) {
                    try entry(current)
                    count += 1
                }
                current = PlaylistEntry()
                hasInfo = false
            }
        }
        return sawHeader || count > 0
    }

    /// Addresses and nothing else, which works as a list too.
    static func isBareList(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces.union(["\u{FEFF}"])) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") }.map(startsWithScheme) ?? false
    }

    private static func startsWithScheme(_ line: String) -> Bool {
        guard let colon = line.utf8.firstIndex(of: 0x3A), colon > line.startIndex, line[colon...].hasPrefix("://") else { return false }
        return line[..<colon].utf8.allSatisfy { (0x41 ... 0x5A).contains($0) || (0x61 ... 0x7A).contains($0) || (0x30 ... 0x39).contains($0) || $0 == 0x2B || $0 == 0x2D || $0 == 0x2E }
    }

    /// Hours to move times by. Nobody means more than two days, and a
    /// nonsense value must not reach date arithmetic.
    private static func hours(_ text: String?) -> Double? { text.flatMap(Double.init).flatMap { abs($0) <= 48 ? $0 : nil } }

    /// True for the text of a single HLS stream, which people also paste.
    public static func isStream(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        return head.contains("#EXT-X-TARGETDURATION") || head.contains("#EXT-X-STREAM-INF") || head.contains("#EXT-X-MEDIA-SEQUENCE")
    }

    /// Older Japanese lists come in Shift_JIS or EUC-JP.
    private static func encoding(of data: Data) -> String.Encoding {
        let sample = data.prefix(1 << 20)
        // The cut may split a character, so allow a few bad bytes at the end.
        for trim in 0 ..< 4 where String(data: sample.dropLast(trim), encoding: .utf8) != nil { return .utf8 }
        for candidate in [String.Encoding.japaneseEUC, .shiftJIS] {
            for trim in 0 ..< 2 where String(data: sample.dropLast(trim), encoding: candidate) != nil { return candidate }
        }
        return .isoLatin1
    }

    private func text(_ bytes: UnsafeRawBufferPointer) -> String? {
        var end = bytes.count
        while end > 0, bytes[end - 1] <= 0x20 { end -= 1 }
        var start = 0
        while start < end, bytes[start] <= 0x20 { start += 1 }
        let line = UnsafeRawBufferPointer(rebasing: bytes[start ..< end])
        // Line by line, so that one damaged name does not garble the rest.
        if let text = String(validating: line, as: UTF8.self) { return text }
        return encoding == .utf8 ? String(decoding: line, as: UTF8.self) : String(data: Data(line), encoding: encoding)
    }

    private mutating func readHeader(_ line: String) {
        let (attributes, _) = Self.attributes(line)
        let guide = attributes["url-tvg"] ?? attributes["x-tvg-url"] ?? attributes["tvg-url"] ?? ""
        header.guideURLs += guide.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }
        header.catchup = Self.catchup(attributes, inheriting: nil)
    }

    private func info(_ line: String) -> PlaylistEntry {
        let (attributes, title) = Self.attributes(line)
        var entry = PlaylistEntry()
        func value(_ key: String) -> String? { attributes[key].flatMap(clean) }
        entry.name = clean(title) ?? value("tvg-name") ?? ""
        entry.guideName = value("tvg-name")
        entry.guideID = value("tvg-id")
        entry.logo = value("tvg-logo") ?? value("logo")
        entry.group = value("group-title")?.split(separator: ";").first.map(String.init)
        entry.number = (value("tvg-chno") ?? value("channel-number")).flatMap { Int($0) }
        entry.isRadio = value("radio") == "true"
        entry.guideShift = Self.hours(value("tvg-shift")) ?? 0
        if let agent = value("http-user-agent") ?? value("user-agent") { entry.headers["User-Agent"] = agent }
        if let referrer = value("http-referrer") ?? value("http-referer") { entry.headers["Referer"] = referrer }
        entry.catchup = Self.catchup(attributes, inheriting: header.catchup)
        entry.duration = Double(line.dropFirst(8).prefix { $0.isNumber || $0 == "." || $0 == "-" }) ?? -1
        return entry
    }

    private func option(_ option: Substring, _ entry: inout PlaylistEntry) {
        let parts = option.split(separator: "=", maxSplits: 1)
        guard parts.count == 2, let value = clean(parts[1]) else { return }
        switch parts[0].lowercased() {
        case "http-user-agent": entry.headers["User-Agent"] = value
        case "http-referrer", "http-referer": entry.headers["Referer"] = value
        case "http-origin": entry.headers["Origin"] = value
        default: break
        }
    }

    /// Splits off headers some players append: `url|User-Agent=x&Referer=y`.
    private func address(_ line: String, _ entry: inout PlaylistEntry) -> String {
        guard let bar = line.lastIndex(of: "|"), line[bar...].contains("=") else { return line }
        for pair in line[line.index(after: bar)...].split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let name = parts[0].lowercased() == "user-agent" ? "User-Agent" : parts[0].lowercased() == "referer" ? "Referer" : parts[0]
            entry.headers[name] = parts[1].removingPercentEncoding ?? parts[1]
        }
        return String(line[..<bar])
    }

    private func clean(_ text: some StringProtocol) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(["\u{3000}"]))
        return trimmed.isEmpty ? nil : trimmed.contains("&amp;") ? trimmed.replacing("&amp;", with: "&") : trimmed
    }

    /// Reads `key="value"` pairs and the title after the first comma that is
    /// outside quotes. Commas inside quoted values are common.
    static func attributes(_ line: String) -> ([String: String], Substring) {
        var result: [String: String] = [:]
        let bytes = line.utf8
        var i = bytes.firstIndex(where: { $0 == 0x3A || $0 == 0x20 }) ?? bytes.endIndex
        var title = Substring("")
        while i < bytes.endIndex {
            if bytes[i] == 0x2C {
                title = line[bytes.index(after: i)...]
                break
            }
            guard bytes[i] == 0x3D else { i = bytes.index(after: i); continue }
            // Walk back over the key.
            var keyStart = i
            while keyStart > bytes.startIndex {
                let before = bytes.index(before: keyStart)
                guard bytes[before] > 0x20, bytes[before] != 0x22, bytes[before] != 0x2C else { break }
                keyStart = before
            }
            let key = line[keyStart ..< i].lowercased()
            var valueStart = bytes.index(after: i)
            guard valueStart < bytes.endIndex else { break }
            let end: String.Index
            if bytes[valueStart] == 0x22 {
                valueStart = bytes.index(after: valueStart)
                end = bytes[valueStart...].firstIndex(of: 0x22) ?? bytes.endIndex
                i = end < bytes.endIndex ? bytes.index(after: end) : end
            } else {
                end = bytes[valueStart...].firstIndex { $0 == 0x20 || $0 == 0x2C } ?? bytes.endIndex
                i = end
            }
            if !key.isEmpty { result[key] = String(line[valueStart ..< end]) }
        }
        return (result, title)
    }

    private static func catchup(_ attributes: [String: String], inheriting header: CatchupInfo?) -> CatchupInfo? {
        let mode = attributes["catchup"] ?? attributes["catchup-type"] ?? (attributes["timeshift"] != nil ? "shift" : nil)
        guard let mode = mode.flatMap(CatchupInfo.Mode.init(name:)) ?? header?.mode else { return nil }
        let days = (attributes["catchup-days"] ?? attributes["timeshift"] ?? attributes["tvg-rec"]).flatMap(Int.init)
        return CatchupInfo(mode: mode, template: attributes["catchup-source"] ?? header?.template, days: min(365, max(1, days ?? header?.days ?? 7)),
                           correction: hours(attributes["catchup-correction"]) ?? header?.correction ?? 0)
    }
}

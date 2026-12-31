import Compression
import Foundation

public struct GuideChannel: Sendable, Equatable {
    public var id: String
    public var names: [String]
    public var icon: String?
}

public struct GuideProgramme: Sendable, Equatable {
    public var channel: String
    public var start: Date
    /// Nil while the end is open, as in a running sports broadcast.
    public var stop: Date?
    public var title: String
    public var subtitle: String?
    public var summary: String?
    public var genre: Genre?
    public var marks: ProgrammeMarks
    public var episode: String?
}

/// Reads an XMLTV guide as a stream of channels and programmes.
public final class XMLTVParser: NSObject, XMLParserDelegate {
    public var onChannel: (GuideChannel) throws -> Void = { _ in }
    public var onProgramme: (GuideProgramme) throws -> Void = { _ in }

    private var channel: GuideChannel?
    private var programme: GuideProgramme?
    private var text = ""
    private var collects = false
    private var language: String?
    private var titleLanguage: String?
    private var failure: (any Error)?
    private var parser: XMLParser?
    private var offsets: [String: TimeInterval] = [:]

    /// - Returns: false when the data is not XMLTV. A guide that breaks off
    ///   in the middle still counts for what it had.
    @discardableResult
    public func parse(_ data: Data) throws -> Bool {
        let data = try Self.unpacked(data, allowsPartial: true)
        guard data.prefix(4096).contains(0x3C) else { return false }
        let parser = XMLParser(data: data)
        self.parser = parser
        parser.delegate = self
        seen = false
        parser.parse()
        self.parser = nil
        if let failure { throw failure }
        return seen
    }

    private var seen = false

    /// A small file can claim to be terabytes.
    private static let maxUnpacked = 1 << 30

    /// Guides usually come gzipped, whatever the server says about it.
    ///
    /// - Parameter allowsPartial: keep the beginning of a cut-off file.
    static func unpacked(_ data: Data, allowsPartial: Bool = false) throws -> Data {
        guard data.count > 18, data[data.startIndex] == 0x1F, data[data.startIndex + 1] == 0x8B else { return data }
        let bytes = data
        var offset = 10
        let flags = bytes[bytes.startIndex + 3]
        func at(_ i: Int) -> Int { bytes.startIndex + i }
        if flags & 4 != 0 { offset += 2 + Int(bytes[at(offset)]) + Int(bytes[at(offset + 1)]) << 8 }
        for bit in [UInt8(8), 16] where flags & bit != 0 {
            while offset < bytes.count, bytes[at(offset)] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 2 != 0 { offset += 2 }
        guard offset < bytes.count else { return data }
        var out = Data()
        let filter = try OutputFilter(.decompress, using: .zlib) { part in
            if let part { out.append(part) }
            if out.count > maxUnpacked { throw CatalogError.notAPlaylist }
        }
        // A cut-off download still holds a usable beginning.
        do {
            for start in stride(from: at(offset), to: bytes.endIndex, by: 1 << 20) {
                try filter.write(bytes[start ..< min(start + 1 << 20, bytes.endIndex)])
            }
            try filter.finalize()
        } catch where allowsPartial && !out.isEmpty && out.count <= maxUnpacked {}
        return out
    }

    // MARK: XMLParserDelegate

    public func parser(_: XMLParser, didStartElement name: String, namespaceURI _: String?, qualifiedName _: String?, attributes: [String: String]) {
        text = ""
        collects = false
        switch name {
        case "tv": seen = true
        case "channel": channel = GuideChannel(id: attributes["id"] ?? "", names: [])
        case "programme":
            guard let id = attributes["channel"], let start = attributes["start"].flatMap(date), start.timeIntervalSince1970 > 946_684_800 else {
                programme = nil
                return
            }
            let stop = attributes["stop"].flatMap(date)
            programme = GuideProgramme(channel: id, start: start, stop: stop.flatMap { $0 > start.addingTimeInterval(1) ? $0 : nil }, title: "", marks: [])
        case "icon": if channel?.icon == nil { channel?.icon = attributes["src"] }
        case "display-name", "title", "sub-title", "desc", "category", "episode-num":
            collects = true
            language = attributes["lang"]
        case "previously-shown": programme?.marks.insert(.rerun)
        case "premiere": programme?.marks.insert(.premiere)
        case "new": programme?.marks.insert(.new)
        case "live": programme?.marks.insert(.live)
        default: break
        }
    }

    public func parser(_: XMLParser, foundCharacters string: String) { if collects { text += string } }

    public func parser(_: XMLParser, didEndElement name: String, namespaceURI _: String?, qualifiedName _: String?) {
        defer { collects = false }
        let value = collects ? text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        do {
            switch name {
            case "display-name": if !value.isEmpty { channel?.names.append(value) }
            case "title":
                // With several languages, Japanese is the original here.
                guard programme != nil, !value.isEmpty, programme!.title.isEmpty || (language == "ja" && titleLanguage != "ja") else { return }
                let (title, marks) = ProgrammeText.parse(title: value)
                programme!.title = title
                programme!.marks.formUnion(marks)
                titleLanguage = language
            case "sub-title": if programme?.subtitle == nil, !value.isEmpty { programme?.subtitle = value }
            case "desc": if programme?.summary == nil, !value.isEmpty { programme?.summary = value }
            case "category": if programme?.genre == nil { programme?.genre = Genre(value) }
            case "episode-num": if programme?.episode == nil, !value.isEmpty { programme?.episode = value }
            case "channel":
                if let channel, !channel.id.isEmpty { try onChannel(channel) }
                channel = nil
            case "programme":
                titleLanguage = nil
                if let programme, !programme.title.isEmpty { try onProgramme(programme) }
                programme = nil
            default: break
            }
        } catch {
            failure = error
            parser?.abortParsing()
        }
    }

    /// `20261231053000 +0900`, with or without the seconds and the offset.
    private func date(_ text: String) -> Date? {
        var digits: [Int] = []
        digits.reserveCapacity(14)
        var rest = text.utf8[...]
        while digits.count < 14, let c = rest.first, (0x30 ... 0x39).contains(c) {
            digits.append(Int(c) - 0x30)
            rest = rest.dropFirst()
        }
        guard digits.count >= 8 else { return nil }
        while digits.count < 14 { digits.append(0) }
        func n(_ i: Int, _ count: Int) -> Int { digits[i ..< i + count].reduce(0) { $0 * 10 + $1 } }
        let zone = String(rest)?.trimmingCharacters(in: .whitespaces) ?? ""
        let offset = offsets[zone] ?? {
            let made = Self.offset(zone)
            offsets[zone] = made
            return made
        }()
        return Date(timeIntervalSince1970: Self.seconds(n(0, 4), n(4, 2), n(6, 2), n(8, 2), n(10, 2), n(12, 2)) - offset)
    }

    private static func offset(_ zone: String) -> TimeInterval {
        guard let sign = zone.first, sign == "+" || sign == "-" else {
            return zone.isEmpty ? 0 : TimeInterval(TimeZone(abbreviation: zone)?.secondsFromGMT() ?? 0)
        }
        let digits = zone.dropFirst().filter(\.isNumber)
        guard digits.count == 4, let value = Int(digits) else { return 0 }
        let seconds = TimeInterval((value / 100 * 60 + value % 100) * 60)
        return sign == "-" ? -seconds : seconds
    }

    /// Days since 1970 by arithmetic; a calendar would take most of the
    /// parsing time of a large guide.
    private static func seconds(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> TimeInterval {
        let y = month <= 2 ? year - 1 : year
        let era = y / 400, yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        return TimeInterval(days * 86400 + hour * 3600 + minute * 60 + second)
    }
}

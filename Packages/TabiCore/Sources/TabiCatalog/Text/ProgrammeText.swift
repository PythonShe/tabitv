import Foundation

/// The marks Japanese guides put into titles, such as [新] and [字].
public struct ProgrammeMarks: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let new = ProgrammeMarks(rawValue: 1 << 0)
    public static let final = ProgrammeMarks(rawValue: 1 << 1)
    public static let rerun = ProgrammeMarks(rawValue: 1 << 2)
    public static let live = ProgrammeMarks(rawValue: 1 << 3)
    public static let captions = ProgrammeMarks(rawValue: 1 << 4)
    public static let bilingual = ProgrammeMarks(rawValue: 1 << 5)
    public static let premiere = ProgrammeMarks(rawValue: 1 << 6)
    public static let audioDescription = ProgrammeMarks(rawValue: 1 << 7)

    /// In the order they are drawn, with the character that stands for each.
    /// The square symbols broadcasters use are missing from macOS fonts.
    public static let all: [(mark: ProgrammeMarks, symbol: String)] = [
        (.new, "新"), (.final, "終"), (.live, "生"), (.premiere, "初"), (.rerun, "再"),
        (.captions, "字"), (.bilingual, "二"), (.audioDescription, "解"),
    ]

    public var symbols: [String] { Self.all.filter { contains($0.mark) }.map(\.symbol) }
}

public enum ProgrammeText {
    /// ARIB additional symbols that Unicode adopted, by code point.
    private static let symbols: [UInt32: String] = [
        0x1F14A: "HV", 0x1F14C: "SD", 0x1F13F: "P", 0x1F146: "W", 0x1F14B: "MV", 0x1F14D: "SS", 0x1F14E: "PPV",
        0x1F210: "手", 0x1F211: "字", 0x1F212: "双", 0x1F213: "デ", 0x1F214: "二", 0x1F215: "多", 0x1F216: "解",
        0x1F217: "天", 0x1F218: "交", 0x1F219: "映", 0x1F21A: "無", 0x1F21B: "料", 0x1F21C: "前", 0x1F21D: "後",
        0x1F21E: "再", 0x1F21F: "新", 0x1F220: "初", 0x1F221: "終", 0x1F222: "生", 0x1F223: "販", 0x1F224: "声",
        0x1F225: "吹", 0x1F22F: "指", 0x1F23B: "配", 0x1F142: "S", 0x1F19B: "3D", 0x1F19C: "2ndScr", 0x1F19D: "2K",
        0x1F19E: "4K", 0x1F19F: "8K", 0x1F1A0: "5.1", 0x1F1A1: "7.1", 0x1F1A2: "22.2", 0x1F1A3: "60P", 0x1F1A4: "120P",
        0x1F1A5: "d", 0x1F1A6: "HC", 0x1F1A7: "HDR", 0x1F1A8: "Hi-Res", 0x1F1A9: "Lossless", 0x1F1AA: "SHV", 0x1F1AB: "UHD", 0x1F1AC: "VOD",
    ]

    /// Marks the app shows. The rest is broadcast housekeeping and dropped.
    private static let marks: [String: ProgrammeMarks] = [
        "新": .new, "終": .final, "再": .rerun, "生": .live, "字": .captions, "二": .bilingual, /* katakana, a common slip */ "ニ": .bilingual, "多": .bilingual,
        "初": .premiere, "解": .audioDescription, "手": [], "双": [], "デ": [], "天": [], "交": [], "無": [], "料": [], "吹": [],
        "HV": [], "SD": [], "P": [], "W": [], "MV": [], "S": [], "SS": [], "5.1": [], "4K": [], "8K": [], "2K": [], "HDR": [], "d": [],
        "映": [], "声": [], "配": [], "販": [], "HC": [], "60P": [], "120P": [], "UHD": [], "SHV": [],
    ]

    /// Splits a guide title into words and marks. `[前]` and `[後]` stay:
    /// they tell two parts of a programme apart.
    public static func parse(title: String) -> (title: String, marks: ProgrammeMarks) {
        guard title.unicodeScalars.contains(where: { $0.value == 0x5B || $0.value == 0xFF3B || $0.value == 0x3010 || (0x1F13F ... 0x1F23B).contains($0.value) }) else {
            return (title.trimmingCharacters(in: .whitespacesAndNewlines), [])
        }
        var text = ""
        for scalar in title.unicodeScalars {
            if let symbol = symbols[scalar.value] { text += "[\(symbol)]" } else { text.unicodeScalars.append(scalar) }
        }
        var found: ProgrammeMarks = []
        text = text.replacing(/[\[［【]([^\]］】]{1,8})[\]］】]/) { match in
            let inner = String(match.1).precomposedStringWithCompatibilityMapping
            guard let mark = marks[inner] else { return String(match.0) }
            found.formUnion(mark)
            return ""
        }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines.union(["\u{3000}"]))
        return (clean.isEmpty ? title : clean, found)
    }
}

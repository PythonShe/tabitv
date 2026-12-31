import AppKit
import Synchronization

/// Kanji have different shapes in Japanese and Chinese, and macOS picks them
/// by the order of the system's languages. Somebody who has Chinese above
/// Japanese would read Japanese titles in Chinese letterforms.
enum Typeface {
    private struct Key: Hashable { var size: CGFloat, weight: CGFloat }
    private nonisolated(unsafe) static var made: [Key: NSFont] = [:]
    private static let lock = Mutex(())
    /// In a Chinese app, kanji without kana are taken for Chinese.
    private static let isChinese = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true

    static func isJapanese(_ text: String) -> Bool {
        var hasKanji = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3041 ... 0x30FF, 0xFF66 ... 0xFF9D: return true
            case 0x3000 ... 0x303F, 0x3400 ... 0x9FFF, 0xF900 ... 0xFAFF, 0xFF00 ... 0xFFEF: hasKanji = true
            default: break
            }
        }
        return hasKanji && !isChinese
    }

    static func font(ofSize size: CGFloat, weight: NSFont.Weight = .regular, for text: String) -> NSFont {
        guard isJapanese(text) else { return .systemFont(ofSize: size, weight: weight) }
        return lock.withLock { _ in
            let key = Key(size: size, weight: weight.rawValue)
            if let known = made[key] { return known }
            let name = weight.rawValue < 0.1 ? "HiraginoSans-W3" : weight.rawValue < 0.28 ? "HiraginoSans-W4" : "HiraginoSans-W6"
            let system = NSFont.systemFont(ofSize: size, weight: weight)
            let descriptor = system.fontDescriptor.addingAttributes([.cascadeList: [NSFontDescriptor(fontAttributes: [.name: name])]])
            let font = NSFont(descriptor: descriptor, size: size) ?? system
            made[key] = font
            return font
        }
    }
}

extension Typeface {
    /// For whole sentences. The font alone leaves full stops and commas a
    /// quarter of a character too far right.
    static func attributes(ofSize size: CGFloat, weight: NSFont.Weight = .regular, for text: String) -> [NSAttributedString.Key: Any] {
        var all: [NSAttributedString.Key: Any] = [.font: font(ofSize: size, weight: weight, for: text)]
        if isJapanese(text) { all[NSAttributedString.Key(kCTLanguageAttributeName as String)] = "ja" }
        return all
    }
}

extension NSTextField {
    /// For sentences, which are never inside a selection.
    func show(prose text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = lineBreakMode
        var attributes = Typeface.attributes(ofSize: size, weight: weight, for: text)
        attributes[.foregroundColor] = color
        attributes[.paragraphStyle] = style
        attributedStringValue = NSAttributedString(string: text, attributes: attributes)
    }

    /// For names and titles from a playlist or a guide.
    func show(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular) {
        let wanted = Typeface.font(ofSize: size, weight: weight, for: text)
        if font != wanted { font = wanted }
        if stringValue != text { stringValue = text }
    }
}

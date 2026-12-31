import AppKit
import TabiCatalog

/// Colours and measures of the guide.
enum GuideStyle {
    static let columnWidth: CGFloat = 160
    static let axisWidth: CGFloat = 52
    static let headerHeight: CGFloat = 52
    /// Broadcasters count a day from four in the morning, in Tokyo.
    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return c
    }()

    /// Where the guide's day begins, in the time zone the viewer lives in: a
    /// guide read in Paris shows Paris time.
    static func dayStart(_ date: Date) -> Date {
        let calendar = Calendar.current
        let hour = calendar.timeZone.secondsFromGMT(for: date) == self.calendar.timeZone.secondsFromGMT(for: date) ? 4 : 0
        let shifted = date.addingTimeInterval(-Double(hour) * 3600)
        return calendar.startOfDay(for: shifted).addingTimeInterval(Double(hour) * 3600)
    }

    /// The colours Japanese recorders taught everyone. Nil stays neutral.
    static func color(_ genre: Genre?) -> NSColor? {
        switch genre {
        case .documentary: .systemBlue
        case .sports: .systemCyan
        case .drama: .systemPink
        case .animation: .systemYellow
        case .variety: .systemGreen
        case .music: .systemOrange
        case .film: .systemBrown
        case .stage: .systemRed
        case .hobby: .systemTeal
        case .news, .information, .welfare, .other, nil: nil
        }
    }
}

extension GuideStyle {
    /// Colour alone does not reach everybody.
    static func name(_ genre: Genre) -> String? {
        switch genre {
        case .news: String(localized: "News")
        case .sports: String(localized: "Sports")
        case .information: String(localized: "Information")
        case .drama: String(localized: "Drama")
        case .music: String(localized: "Music")
        case .variety: String(localized: "Variety")
        case .film: String(localized: "Film")
        case .animation: String(localized: "Animation")
        case .documentary: String(localized: "Documentary")
        case .stage: String(localized: "Theater")
        case .hobby: String(localized: "Hobby and Education")
        case .welfare: String(localized: "Welfare")
        case .other: nil
        }
    }
}

/// Draws the text of a programme once, away from the main thread.
final class GuideTextCache: @unchecked Sendable {
    struct Key: Hashable {
        var channel: Int64
        var start: Date
        var title: String
        var width: Int
        var height: Int
        var isDark: Bool
        var hasContrast: Bool
        var scale: Int
    }

    // NSCache locks for itself.
    private nonisolated(unsafe) let cache = NSCache<Box, CGImage>()
    private let queue = OperationQueue()
    private final class Box: NSObject {
        let key: Key
        init(_ key: Key) { self.key = key }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? Box)?.key == key }
    }

    init() {
        cache.totalCostLimit = 192 << 20
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
    }

    func cached(_ key: Key) -> CGImage? { cache.object(forKey: Box(key)) }

    func render(_ key: Key, _ programme: Programme, done: @escaping @MainActor (CGImage) -> Void) -> Operation {
        let work = BlockOperation()
        nonisolated(unsafe) let cache = cache
        work.addExecutionBlock { [weak work] in
            guard work?.isCancelled == false, let image = Self.draw(key, programme) else { return }
            cache.setObject(image, forKey: Box(key), cost: image.bytesPerRow * image.height)
            guard work?.isCancelled == false else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(image) } }
        }
        queue.addOperation(work)
        return work
    }

    private static func draw(_ key: Key, _ programme: Programme) -> CGImage? {
        let scale = CGFloat(key.scale), size = CGSize(width: key.width, height: key.height)
        guard size.width > 0, size.height > 0, let context = CGContext(data: nil, width: key.width * key.scale, height: key.height * key.scale, bitsPerComponent: 8, bytesPerRow: 0,
                                                                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        let ink: NSColor = key.isDark ? .white : .black
        // Small text needs 4.5 to 1 on the palest cell.
        let faint: CGFloat = key.hasContrast ? 0.85 : 0.65
        let paragraph = NSMutableParagraphStyle()
        // Breaks between kana and kanji all the same, but knows that no line
        // starts with a full stop or ends with an open bracket.
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineBreakStrategy = [.standard]
        let text = NSMutableAttributedString()
        let minute = Calendar.current.component(.minute, from: programme.start)
        text.append(NSAttributedString(string: String(format: "%02d ", minute), attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium), .foregroundColor: ink.withAlphaComponent(faint)]))
        text.append(NSAttributedString(string: programme.title, attributes: Typeface.attributes(ofSize: 12, weight: .semibold, for: programme.title).merging([.foregroundColor: ink.withAlphaComponent(key.hasContrast ? 1 : 0.9)]) { $1 }))
        let marks = programme.marks.symbols
        if !marks.isEmpty {
            text.append(NSAttributedString(string: " " + marks.joined(separator: " "), attributes: [.font: Typeface.font(ofSize: 9, weight: .bold, for: "\u{3042}"), .foregroundColor: ink.withAlphaComponent(faint)]))
        }
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        let title = text.boundingRect(with: size, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]).height.rounded(.up)
        text.draw(with: CGRect(origin: .zero, size: size), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        // Two whole lines or none: half a line helps nobody.
        if let summary = programme.summary ?? programme.subtitle, size.height - title > 28 {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping
            NSAttributedString(string: summary, attributes: Typeface.attributes(ofSize: 11, for: summary).merging([.foregroundColor: ink.withAlphaComponent(faint), .paragraphStyle: style]) { $1 })
                .draw(with: CGRect(x: 0, y: title + 3, width: size.width, height: size.height - title - 3), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        return context.makeImage()
    }
}

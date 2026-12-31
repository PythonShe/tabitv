import AppKit
import ImageIO

/// A loaded picture and how it gets along with its background.
final class Picture: Sendable {
    let image: CGImage
    /// Transparent, with parts that vanish on a dark or a light background.
    let vanishesOnDark: Bool, vanishesOnLight: Bool

    init(_ image: CGImage, vanishesOnDark: Bool = false, vanishesOnLight: Bool = false) {
        self.image = image
        self.vanishesOnDark = vanishesOnDark
        self.vanishesOnLight = vanishesOnLight
    }
}

/// Loads channel logos and posters: small, cached on disk, a few at a time.
@MainActor
final class Artwork {
    static let shared = Artwork()

    private let cache = NSCache<NSString, Picture>()
    private var running: [String: Task<Answer, Never>] = [:]
    private enum Answer: Sendable { case image(Picture), broken, unreachable }
    /// Addresses with no picture behind them, so that scrolling does not ask again and again.
    private var failed: Set<String> = []
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 256 << 20)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 15
        config.httpMaximumConnectionsPerHost = 4
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    init() { cache.totalCostLimit = 128 << 20 }

    func cached(_ address: String, pixels: Int) -> Picture? { cache.object(forKey: "\(pixels)|\(address)" as NSString) }

    func image(_ address: String, pixels: Int) async -> Picture? {
        let key = "\(pixels)|\(address)"
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if failed.contains(address) { return nil }
        if let task = running[key] { if case .image(let image) = await task.value { return image } else { return nil } }
        guard let url = URL(string: address, encodingInvalidCharacters: true), ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        let task = Task.detached(priority: .utility) { await Self.load(url, pixels: pixels) }
        running[key] = task
        let answer = await task.value
        running[key] = nil
        switch answer {
        case .image(let image):
            cache.setObject(image, forKey: key as NSString, cost: image.image.bytesPerRow * image.image.height)
            return image
        case .broken: failed.insert(address)
        case .unreachable: break
        }
        return nil
    }

    private nonisolated static func load(_ url: URL, pixels: Int) async -> Answer {
        // Without a network it is no fault of the picture.
        guard let (data, response) = try? await session.data(from: url), let status = (response as? HTTPURLResponse)?.statusCode, status < 500 else { return .unreachable }
        guard status == 200, data.count < 20 << 20, let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return .broken }
        // Decoded here and small, so the main thread only places it.
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary) else { return .broken }
        return .image(displayReady(image) ?? Picture(image))
    }

    /// In the layout the window server takes as it is. Anything else, and
    /// PNGs are always something else, is converted on the main thread.
    nonisolated static func displayReady(_ image: CGImage) -> Picture? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let made = context.makeImage() else { return nil }
        guard let data = context.data else { return Picture(made) }
        var solid = 0, dark = 0, light = 0
        for y in 0 ..< context.height {
            let row = data.advanced(by: y * context.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0 ..< context.width where row[x * 4 + 3] > 127 {
                let p = row + x * 4, alpha = Int(p[3])
                // Premultiplied, blue first.
                let luma = (Int(p[0]) * 7 + Int(p[1]) * 72 + Int(p[2]) * 21) * 255 / (alpha * 100)
                solid += 1
                if luma < 70 { dark += 1 } else if luma > 225 { light += 1 }
            }
        }
        // A picture that fills its frame brings its own background.
        guard solid > 0, solid * 100 < context.width * context.height * 90 else { return Picture(made) }
        return Picture(made, vanishesOnDark: dark * 4 > solid, vanishesOnLight: light * 4 > solid)
    }
}

/// A channel logo in a box of fixed size, or the first letter of the name.
final class LogoView: NSView {
    private let image = CALayer()
    private let letter = NSTextField(labelWithString: "")
    private var address: String?
    private var picture: Picture? { didSet { needsDisplay = true } }
    private var task: Task<Void, Never>?
    var fills = false { didSet { image.contentsGravity = fills ? .resizeAspectFill : .resizeAspect; needsLayout = true } }
    /// The accent colour of a selected row is no background for a logo.
    var isOnAccent = false { didSet { if isOnAccent != oldValue { needsDisplay = true } } }
    var cornerRadius: CGFloat = 5 { didSet { layer?.cornerRadius = cornerRadius } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        image.contentsGravity = .resizeAspect
        image.minificationFilter = .trilinear
        layer?.addSublayer(image)
        letter.alignment = .center
        letter.textColor = .secondaryLabelColor
        addSubview(letter)
        setAccessibilityElement(false)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let plate: NSColor = if isDark && picture?.vanishesOnDark == true { NSColor(white: 0.92, alpha: 1) }
            else if !isDark && picture?.vanishesOnLight == true { NSColor(white: 0.25, alpha: 1) }
            else if isOnAccent && picture != nil { NSColor(white: isDark ? 0.17 : 0.95, alpha: 1) }
            else { .quaternarySystemFill }
        layer?.backgroundColor = plate.cgColor
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        image.frame = fills ? bounds : bounds.insetBy(dx: 3, dy: 3)
        CATransaction.commit()
        letter.font = .systemFont(ofSize: min(bounds.height * 0.45, 40), weight: .semibold)
        let height = letter.intrinsicContentSize.height
        letter.frame = CGRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }

    func show(_ address: String?, name: String) {
        letter.stringValue = name.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? ""
        guard address != self.address || address == nil || image.contents == nil else { return }
        task?.cancel()
        self.address = address
        let pixels = Int(max(bounds.width, bounds.height, 44) * 2)
        let bucket = pixels <= 128 ? 128 : 480
        set(address.flatMap { Artwork.shared.cached($0, pixels: bucket) })
        guard let address, image.contents == nil else { return }
        task = Task { [weak self] in
            // A row that only flies by does not load anything.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let loaded = await Artwork.shared.image(address, pixels: bucket)
            guard !Task.isCancelled, let self, self.address == address, let loaded else { return }
            set(loaded)
        }
    }

    private func set(_ picture: Picture?) {
        self.picture = picture
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        image.contents = picture?.image
        CATransaction.commit()
        letter.isHidden = picture != nil
    }
}

import Foundation

/// How to ask a provider for a programme that is over.
public struct CatchupInfo: Sendable, Equatable, Codable {
    public enum Mode: String, Sendable, Codable {
        case full, append, shift, flussonic, flussonicTS, xtream

        init?(name: String) {
            switch name.lowercased() {
            case "default": self = .full
            case "append": self = .append
            case "shift", "timeshift", "archive": self = .shift
            case "flussonic", "flussonic-hls": self = .flussonic
            case "flussonic-ts", "fs": self = .flussonicTS
            case "xc", "xtream": self = .xtream
            default: return nil
            }
        }
    }

    public var mode: Mode
    public var template: String?
    public var days: Int
    /// Hours to add to every time sent to the provider.
    public var correction: Double

    public init(mode: Mode, template: String? = nil, days: Int = 7, correction: Double = 0) {
        self.mode = mode
        self.template = template
        self.days = days
        self.correction = correction
    }

    /// The address that plays the time from `start` to `stop`.
    ///
    /// - Parameter timeZone: used for calendar fields; Xtream servers expect
    ///   their own.
    public func url(for stream: String, start: Date, stop: Date, now: Date = .now, timeZone: TimeZone = .current) -> String? {
        let start = start.addingTimeInterval(correction * 3600), stop = stop.addingTimeInterval(correction * 3600)
        func fill(_ template: String) -> String { Self.fill(template, start: start, stop: stop, now: now, timeZone: timeZone) }
        switch mode {
        case .full:
            return template.map(fill)
        case .append:
            return template.map { stream + fill($0) }
        case .shift:
            if let template { return stream + fill(template) }
            return stream + (stream.contains("?") ? "&" : "?") + fill("utc={utc}&lutc={lutc}")
        case .flussonic, .flussonicTS:
            return Self.flussonic(stream, ts: mode == .flussonicTS).map(fill)
        case .xtream:
            guard let match = stream.wholeMatch(of: /(https?:\/\/[^\/]+)\/(?:live\/)?([^\/]+)\/([^\/]+)\/([^\/.]+)(\.[^?]+)?.*/) else { return nil }
            return fill("\(match.1)/timeshift/\(match.2)/\(match.3)/{duration:60}/{Y}-{m}-{d}:{H}-{M}/\(match.4)\(match.5 ?? ".ts")")
        }
    }

    private static func flussonic(_ stream: String, ts: Bool) -> String? {
        guard let match = stream.wholeMatch(of: /(https?:\/\/[^\/]+)\/(.*)\/([^\/]*)(mpegts|\.m3u8)(\?.+)?/) else { return nil }
        let base = "\(match.1)/\(match.2)", query = match.5.map(String.init) ?? ""
        return match.4 == "mpegts" || ts ? "\(base)/timeshift_abs-{utc}.ts\(query)" : "\(base)/timeshift_rel-{offset:1}.m3u8\(query)"
    }

    static func fill(_ template: String, start: Date, stop: Date, now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let p = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: start)
        func two(_ n: Int?) -> String { String(format: "%02d", n ?? 0) }
        let utc = Int(start.timeIntervalSince1970), end = Int(stop.timeIntervalSince1970), current = Int(now.timeIntervalSince1970)
        let duration = max(0, end - utc)
        return template.replacing(/\$?\{([A-Za-z]+)(?::([^}]+))?\}/) { match in
            let argument = match.2.map(String.init)
            func divided(_ value: Int) -> String { String(value / max(1, argument.flatMap(Int.init) ?? 1)) }
            switch String(match.1) {
            case "Y": return String(p.year ?? 0)
            case "m": return two(p.month)
            case "d": return two(p.day)
            case "H": return two(p.hour)
            case "M": return two(p.minute)
            case "S": return two(p.second)
            case "utc", "start": return argument.map { format($0, start, calendar) } ?? String(utc)
            case "utcend", "end": return argument.map { format($0, stop, calendar) } ?? String(end)
            case "lutc", "now", "timestamp": return String(current)
            case "duration": return divided(duration)
            case "offset": return divided(max(0, current - utc))
            default: return String(match.0)
            }
        }
    }

    private static func format(_ pattern: String, _ date: Date, _ calendar: Calendar) -> String {
        let p = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return pattern.map { c -> String in
            switch c {
            case "Y": String(p.year ?? 0)
            case "m": String(format: "%02d", p.month ?? 0)
            case "d": String(format: "%02d", p.day ?? 0)
            case "H": String(format: "%02d", p.hour ?? 0)
            case "M": String(format: "%02d", p.minute ?? 0)
            case "S": String(format: "%02d", p.second ?? 0)
            default: String(c)
            }
        }.joined()
    }
}

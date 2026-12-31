import Foundation

/// Finds out from its first bytes what a source is.
enum SourceKind: Equatable, Sendable {
    case hls
    case transportStream
    case other
    /// An error page, usually with status 200.
    case webPage
    case scrambled
}

enum SourceSniffer {
    static let peekSize = 188 * 120

    static func kind(of data: Data) -> SourceKind {
        let head = data.prefix(1024)
        let text = String(decoding: head, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines.union(["\u{FEFF}"]))
        if text.hasPrefix("#EXTM3U") { return .hls }
        let lower = text.lowercased()
        if lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") || lower.hasPrefix("{\"") { return .webPage }
        if let packets = packetStart(data) { return isScrambled(data, from: packets) ? .scrambled : .transportStream }
        return .other
    }

    /// The offset of the first of several sync bytes 188 bytes apart.
    private static func packetStart(_ data: Data) -> Int? {
        let base = data.startIndex
        guard data.count >= 188 * 3 else { return data.first == 0x47 ? 0 : nil }
        return (0 ..< 188).first { offset in
            stride(from: offset, to: min(data.count, offset + 188 * 5), by: 188).allSatisfy { data[base + $0] == 0x47 }
        }
    }

    /// Broadcast encryption marks every packet it touches. Tables and the
    /// phone-sized service stay clear, so look at the busiest streams.
    private static func isScrambled(_ data: Data, from start: Int) -> Bool {
        var clear: [Int: Int] = [:], locked: [Int: Int] = [:]
        let base = data.startIndex
        for i in stride(from: start, to: data.count - 187, by: 188) where data[base + i] == 0x47 {
            let pid = Int(data[base + i + 1] & 0x1F) << 8 | Int(data[base + i + 2])
            guard pid != 0x1FFF else { continue }
            if data[base + i + 3] & 0xC0 == 0 { clear[pid, default: 0] += 1 } else { locked[pid, default: 0] += 1 }
        }
        let most = locked.values.max() ?? 0
        return most > 15 && most > (clear.values.max() ?? 0) * 2
    }
}

extension SourceSniffer {
    /// AVPlayer has no MPEG-2 decoder. When a playlist offers nothing else,
    /// our own engine plays it.
    static func needsOwnDecoder(_ playlist: String) -> Bool {
        let variants = playlist.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("#EXT-X-STREAM-INF") }
        return !variants.isEmpty && variants.allSatisfy { $0.contains("mp2v") }
    }
}

import Foundation

/// The one fact we need from an H.264 sequence header: whether the stream may
/// hold interlaced pictures. Apple silicon cannot decode those in hardware.
enum H264SPS {
    /// Looks through a packet in Annex B or length-prefixed form. Nil when it
    /// carries no sequence header.
    static func allowsInterlace(in data: UnsafeRawBufferPointer) -> Bool? {
        var i = 0
        while i + 4 < data.count {
            // Annex B start code.
            if data[i] == 0, data[i + 1] == 0, data[i + 2] == 1 {
                if data[i + 3] & 0x1F == 7 { return allowsInterlace(sps: data[(i + 4)...].prefix(256)) }
                i += 3
            } else {
                i += 1
            }
        }
        return nil
    }

    /// Reads an `avcC` record.
    static func allowsInterlace(avcC data: UnsafeRawBufferPointer) -> Bool? {
        guard data.count > 9, data[0] == 1, data[5] & 0x1F > 0 else { return allowsInterlace(in: data) }
        return allowsInterlace(sps: data[9...].prefix(256))
    }

    private static func allowsInterlace(sps bytes: some Collection<UInt8>) -> Bool? {
        var reader = BitReader(unescaping: bytes)
        let profile = reader.bits(8)
        _ = reader.bits(16)
        _ = reader.ue()
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            let chroma = reader.ue()
            if chroma == 3 { _ = reader.bits(1) }
            _ = reader.ue()
            _ = reader.ue()
            _ = reader.bits(1)
            if reader.bits(1) == 1 {
                for i in 0 ..< (chroma == 3 ? 12 : 8) where reader.bits(1) == 1 {
                    var last = 8, next = 8
                    for _ in 0 ..< (i < 6 ? 16 : 64) {
                        if next != 0 { next = (last + reader.se() + 256) % 256 }
                        last = next == 0 ? last : next
                    }
                }
            }
        }
        _ = reader.ue()
        let orderType = reader.ue()
        if orderType == 0 {
            _ = reader.ue()
        } else if orderType == 1 {
            _ = reader.bits(1)
            _ = reader.se()
            _ = reader.se()
            for _ in 0 ..< min(reader.ue(), 255) { _ = reader.se() }
        }
        _ = reader.ue()
        _ = reader.bits(1)
        _ = reader.ue()
        _ = reader.ue()
        let framesOnly = reader.bits(1)
        return reader.overrun ? nil : framesOnly == 0
    }

    struct BitReader {
        private var bytes: [UInt8] = []
        private var position = 0
        private(set) var overrun = false

        /// Drops the emulation prevention bytes of a NAL unit.
        init(unescaping source: some Collection<UInt8>) {
            var zeros = 0
            for byte in source {
                if zeros >= 2, byte == 3 { zeros = 0; continue }
                zeros = byte == 0 ? zeros + 1 : 0
                bytes.append(byte)
            }
        }

        mutating func bits(_ count: Int) -> Int {
            var value = 0
            for _ in 0 ..< count {
                guard position < bytes.count * 8 else { overrun = true; return 0 }
                value = value << 1 | Int(bytes[position / 8] >> (7 - position % 8) & 1)
                position += 1
            }
            return value
        }

        mutating func ue() -> Int {
            var zeros = 0
            while !overrun, zeros < 32, bits(1) == 0 { zeros += 1 }
            return (1 << zeros) - 1 + bits(zeros)
        }

        mutating func se() -> Int {
            let k = ue()
            return k % 2 == 0 ? -(k / 2) : (k + 1) / 2
        }
    }
}

import Foundation

/// Repairs Japanese bilingual sound before FFmpeg sees it.
///
/// ARIB broadcasts send two languages as two single channels with an ADTS
/// channel configuration of 0. The element table that explains them is sent
/// only at the switch, so after joining or losing a packet FFmpeg rejects
/// every frame. Marking the frame as two channels lets it decode.
enum DualMono {
    static func repair(_ adts: UnsafeMutableRawBufferPointer) {
        guard adts.count > 9, adts[0] == 0xFF, adts[1] & 0xF0 == 0xF0, channelConfiguration(adts) == 0 else { return }
        let header = adts[1] & 1 == 0 ? 9 : 7
        // Element id 0 is a single channel; 5 is the element table itself.
        guard adts.count > header, adts[header] >> 5 == 0 else { return }
        adts[2] &= 0xFE
        adts[3] = adts[3] & 0x3F | 0x80
    }

    static func channelConfiguration(_ adts: UnsafeMutableRawBufferPointer) -> Int {
        Int(adts[2] & 1) << 2 | Int(adts[3] >> 6)
    }
}

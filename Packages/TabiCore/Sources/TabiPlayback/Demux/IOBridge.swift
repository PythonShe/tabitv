import CommonCrypto
import CTabiFFmpeg
import Foundation

/// Serves FFmpeg's reads from `HTTPByteReader`, so every byte the engine
/// reads over HTTP goes through one retry policy.
final class IOBridge: @unchecked Sendable {
    /// Every open reader of one demuxer, so that closing unblocks them all.
    final class Pool: @unchecked Sendable {
        private let lock = NSLock()
        private var readers: [ObjectIdentifier: HTTPByteReader] = [:]
        private var closed = false
        private var _bytes: Int64 = 0

        func add(_ reader: HTTPByteReader) -> Bool {
            lock.withLock {
                if !closed { readers[ObjectIdentifier(reader)] = reader }
                return !closed
            }
        }

        /// Connects a reader so that `closeAll` can interrupt it meanwhile.
        func open(_ reader: HTTPByteReader) throws(StreamError) -> HTTPByteReader.Response {
            guard add(reader) else { throw .cancelled }
            do throws(StreamError) { return try reader.open() } catch {
                remove(reader)
                throw error
            }
        }

        func count(_ bytes: Int) { lock.withLock { _bytes += Int64(bytes) } }
        var bytes: Int64 { lock.withLock { _bytes } }

        func remove(_ reader: HTTPByteReader) {
            _ = lock.withLock { readers.removeValue(forKey: ObjectIdentifier(reader)) }
        }

        func closeAll() {
            let all = lock.withLock { closed = true; return Array(readers.values) }
            all.forEach { $0.close() }
        }

        func retryNow() { lock.withLock { Array(readers.values) }.forEach { $0.retryNow() } }
        var isReconnecting: Bool { lock.withLock { readers.values.contains { $0.isReconnecting } } }
        var isClosed: Bool { lock.withLock { closed } }
    }

    let reader: HTTPByteReader
    private(set) var context: UnsafeMutablePointer<AVIOContext>?
    var lastError: StreamError?
    private let pool: Pool
    private var offset: Int64 = 0
    private let length: Int64?
    /// Absolute byte range for `EXT-X-BYTERANGE` segments.
    private let end: Int64?
    private let decryptor: CBCDecryptor?

    /// - Parameter reader: already opened.
    init?(reader: HTTPByteReader, response: HTTPByteReader.Response, pool: Pool, end: Int64? = nil,
          decryptor: CBCDecryptor? = nil) {
        guard pool.add(reader) else {
            reader.close()
            return nil
        }
        self.reader = reader
        self.pool = pool
        self.end = end
        self.decryptor = decryptor
        length = response.length
        let size: Int32 = 64 << 10
        let seekable = !reader.isLive && response.acceptsRanges && response.length != nil && decryptor == nil && end == nil
        context = avio_alloc_context(
            av_malloc(Int(size)).assumingMemoryBound(to: UInt8.self), size, 0,
            Unmanaged.passUnretained(self).toOpaque(),
            { opaque, buffer, count in
                Unmanaged<IOBridge>.fromOpaque(opaque!).takeUnretainedValue().read(buffer!, Int(count))
            },
            nil,
            seekable ? { opaque, offset, whence in
                Unmanaged<IOBridge>.fromOpaque(opaque!).takeUnretainedValue().seek(offset, whence)
            } : nil
        )
        context?.pointee.seekable = seekable ? Int32(AVIO_SEEKABLE_NORMAL) : 0
    }

    func treatAsLive() {
        reader.treat(as: .live)
        context?.pointee.seekable = 0
        context?.pointee.seek = nil
    }

    func close() {
        reader.close()
        pool.remove(reader)
        if let context {
            av_free(context.pointee.buffer)
            var c: UnsafeMutablePointer<AVIOContext>? = context
            avio_context_free(&c)
        }
        context = nil
    }

    private func read(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) -> Int32 {
        do throws(StreamError) {
            while true {
                var wanted = count
                if let end { wanted = min(wanted, Int(end - offset)) }
                if wanted <= 0 {
                    let out = decryptor?.finish(into: buffer, capacity: count) ?? 0
                    return out > 0 ? Int32(out) : TABI_ERROR_EOF
                }
                // Leave room for the block the decryptor may be holding.
                if decryptor != nil { wanted = max(1, wanted - CBCDecryptor.blockSize) }
                let n = try reader.read(into: buffer, count: wanted)
                offset += Int64(n)
                pool.count(n)
                guard let decryptor else { return n == 0 ? TABI_ERROR_EOF : Int32(n) }
                let out = n == 0 ? decryptor.finish(into: buffer, capacity: count)
                    : decryptor.update(buffer, count: n, capacity: count)
                if out > 0 { return Int32(out) }
                if n == 0 { return TABI_ERROR_EOF }
            }
        } catch {
            lastError = error
            return error == .cancelled ? TABI_ERROR_EXIT : TABI_ERROR_IO
        }
    }

    private func seek(_ target: Int64, _ whence: Int32) -> Int64 {
        if whence & AVSEEK_SIZE != 0 { return length ?? -1 }
        let absolute: Int64
        switch whence & ~Int32(AVSEEK_FORCE) {
        case SEEK_SET: absolute = target
        case SEEK_CUR: absolute = offset + target
        case SEEK_END: absolute = (length ?? 0) + target
        default: return -1
        }
        guard reader.seek(to: absolute) else { return -1 }
        offset = absolute
        return absolute
    }
}

/// AES-128-CBC with PKCS7 padding, the encryption of plain HLS segments.
final class CBCDecryptor {
    static let blockSize = kCCBlockSizeAES128
    private let cryptor: CCCryptorRef
    private var finished = false

    init?(key: Data, iv: Data) {
        guard key.count == kCCKeySizeAES128, iv.count == Self.blockSize else { return nil }
        var ref: CCCryptorRef?
        let status = key.withUnsafeBytes { key in
            iv.withUnsafeBytes { iv in
                CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding), key.baseAddress, key.count, iv.baseAddress, &ref)
            }
        }
        guard status == kCCSuccess, let ref else { return nil }
        cryptor = ref
    }

    deinit { CCCryptorRelease(cryptor) }

    func update(_ buffer: UnsafeMutablePointer<UInt8>, count: Int, capacity: Int) -> Int {
        var moved = 0
        let input = Data(bytes: buffer, count: count)
        _ = input.withUnsafeBytes { CCCryptorUpdate(cryptor, $0.baseAddress, count, buffer, capacity, &moved) }
        return moved
    }

    func finish(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int {
        guard !finished else { return 0 }
        finished = true
        var moved = 0
        CCCryptorFinal(cryptor, buffer, capacity, &moved)
        return moved
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}

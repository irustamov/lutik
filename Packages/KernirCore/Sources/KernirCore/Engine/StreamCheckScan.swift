import Foundation

// MARK: - Checks of every xz stream / zstd frame (integrity coverage)

extension LibArchiveReader {
    /// Most streams or frames (skippable ones included) one file is walked through; past it the scan cannot tell.
    static let streamScanMaxParts = 100_000
    /// Most zstd blocks walked in one file (a block holds at most 128 KiB of data, so a few GB); each is a 3-byte
    /// read.
    static let streamScanMaxBlocks = 65_536
    /// Largest xz index read (a few bytes per block).
    static let streamScanMaxIndex = 1 << 20
    /// Most stream padding (zero bytes) skipped after one xz stream.
    static let streamScanMaxPadding: Int64 = 1 << 20

    /// Whether every xz stream in the file at `url` stores a check (check type other than None): true when all
    /// do, false as soon as one does not, nil when the file cannot be walked (not concatenated xz streams with
    /// optional stream padding, past the scan limits, or the task is cancelled). Walks back from the end, footer
    /// to index to header, reading only those.
    static func xzStreamsAllChecked(at url: URL) -> Bool? {
        guard let file = ScanFile(url) else { return nil }
        let magic: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]
        var end = file.size
        var streams = 0
        while end > 0 {
            guard streams < streamScanMaxParts else { return nil }
            if streams > 0, streams & 0x3FF == 0, Task.isCancelled { return nil }
            // Stream padding (zero bytes, a multiple of four) after a stream, never before the first one.
            // The first read is the last 4 bytes only (no padding is the common case); 64 KiB chunks follow while
            // the bytes read are all zero.
            var padding: Int64 = 0
            var chunkSize: Int64 = 4
            while end > 0 {
                let n = Int(min(end, chunkSize))
                chunkSize = 65_536
                guard let chunk = file.read(at: end - Int64(n), count: n) else { return nil }
                let zeros = chunk.reversed().prefix(while: { $0 == 0 }).count
                end -= Int64(zeros)
                padding += Int64(zeros)
                guard padding <= streamScanMaxPadding else { return nil }
                if zeros < n { break }
            }
            guard end > 0, end % 4 == 0 else { return nil }
            // Stream footer: CRC32, backward size, flags 00 <check>, "YZ".
            guard end >= 32, let footer = file.read(at: end - 12, count: 12), footer[10] == 0x59, footer[11] == 0x5A,
                  footer[8] == 0, footer[9] & 0xF0 == 0 else { return nil }
            if footer[9] & 0x0F == 0 { return false }
            let backward = (4..<8).reduce(Int64(0)) { $0 | Int64(footer[$1]) << (8 * Int64($1 - 4)) }
            let indexSize = (backward + 1) * 4
            guard indexSize <= streamScanMaxIndex, end - 12 - indexSize >= 12,
                  let index = file.read(at: end - 12 - indexSize, count: Int(indexSize)), index[0] == 0
            else { return nil }
            // Index: indicator 00, record count, then (unpadded size, uncompressed size) per block.
            var i = 1
            func vli() -> Int64? {
                var v: Int64 = 0
                for shift in stride(from: Int64(0), to: 63, by: 7) {
                    guard i < index.count else { return nil }
                    let byte = index[i]
                    i += 1
                    v |= Int64(byte & 0x7F) << shift
                    if byte & 0x80 == 0 { return v }
                }
                return nil
            }
            guard let records = vli(), records <= Int64(index.count) else { return nil }
            var blocks: Int64 = 0
            for _ in 0..<records {
                guard let unpadded = vli(), vli() != nil, unpadded <= end else { return nil }
                blocks += (unpadded + 3) & ~3
                guard blocks <= end else { return nil }
            }
            let start = end - 12 - indexSize - blocks - 12
            guard start >= 0, let header = file.read(at: start, count: 12), Array(header[0..<6]) == magic,
                  header[6] == footer[8], header[7] == footer[9] else { return nil }
            end = start
            streams += 1
        }
        return streams > 0 ? true : nil
    }

    /// Whether every zstd frame in the file at `url` stores a content checksum: true when all do, false as soon
    /// as one does not, nil when the file cannot be walked (not zstd and skippable frames back to back, skippable
    /// frames only, past the scan limits, or the task is cancelled). Walks forward, frame header to block headers.
    static func zstdFramesAllChecked(at url: URL) -> Bool? {
        guard let file = ScanFile(url) else { return nil }
        var pos: Int64 = 0
        var parts = 0
        var frames = 0
        var blocks = 0
        while pos < file.size {
            guard parts < streamScanMaxParts, let m = file.read(at: pos, count: 4) else { return nil }
            parts += 1
            if parts & 0x3FF == 0, Task.isCancelled { return nil }
            if m[0] & 0xF0 == 0x50, m[1] == 0x2A, m[2] == 0x4D, m[3] == 0x18 {
                guard let s = file.read(at: pos + 4, count: 4) else { return nil }
                pos += 8 + (0..<4).reduce(Int64(0)) { $0 | Int64(s[$1]) << (8 * Int64($1)) }
                continue
            }
            guard m == [0x28, 0xB5, 0x2F, 0xFD], let d = file.read(at: pos + 4, count: 1) else { return nil }
            let descriptor = d[0]
            guard descriptor & 0x08 == 0 else { return nil }   // reserved bit
            if descriptor & 0x04 == 0 { return false }
            frames += 1
            let singleSegment = descriptor & 0x20 != 0
            let contentSize = [singleSegment ? 1 : 0, 2, 4, 8][Int(descriptor >> 6)]
            let dictionaryID = [0, 1, 2, 4][Int(descriptor & 0x03)]
            pos += 5 + (singleSegment ? 0 : 1) + Int64(dictionaryID + contentSize)
            // Blocks: a 3-byte header (last flag, type, size); raw and compressed blocks carry `size` bytes,
            // an RLE block one.
            while true {
                blocks += 1
                guard blocks <= streamScanMaxBlocks, let h = file.read(at: pos, count: 3) else { return nil }
                if blocks & 0x3FF == 0, Task.isCancelled { return nil }
                let v = Int(h[0]) | Int(h[1]) << 8 | Int(h[2]) << 16
                let type = v >> 1 & 0x03
                guard type != 3 else { return nil }
                pos += 3 + Int64(type == 1 ? 1 : v >> 3)
                if v & 1 != 0 { break }
            }
            pos += 4   // the content checksum
        }
        return pos == file.size && frames > 0 ? true : nil
    }
}

/// A read-only file for the scans above: each read is one exact `pread`, so a walk reads only the headers it
/// looks at.
private final class ScanFile {
    let size: Int64
    private let fd: Int32

    init?(_ url: URL) {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return nil
        }
        self.fd = fd
        size = st.st_size
    }

    deinit { close(fd) }

    /// Exactly `count` bytes at `offset`, or nil when they are not all in the file.
    func read(at offset: Int64, count: Int) -> [UInt8]? {
        guard offset >= 0, count > 0, offset <= size - Int64(count) else { return nil }
        var buffer = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buffer.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress! + got, count - got, off_t(offset) + off_t(got))
            }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            got += n
        }
        return buffer
    }
}

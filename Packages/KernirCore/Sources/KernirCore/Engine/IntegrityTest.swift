import Foundation
import CLibArchive

// MARK: - Test Archive: a no-write integrity pass

extension LibArchiveReader {
    /// Reads every listed entry's data through libarchive, which checks each format's own checksums, and writes
    /// nothing: no destination, no temporary file, no cache. See `ArchiveReading.test`.
    func test(progress: ArchiveProgressHandler?) async throws -> ArchiveTestReport {
        try integrityTest(progress: progress, open: makeSession)
    }

    /// What the format's own checks cover. No default: a new format must pick one.
    static func integrityCoverage(for format: ArchiveFormat) -> ArchiveIntegrityCoverage {
        switch format {
        case .tar: .headersOnly
        case .iso, .cpio: .none
        case .zip, .sevenZip, .rar, .tarGzip, .tarBzip2, .tarXz, .tarZstd, .gzip, .bzip2, .xz, .zstd,
             .xar, .lha, .cab: .dataChecksums
        }
    }

    /// `integrityCoverage(for:)` for this archive's file: an xz stream with check type None or a zstd frame without
    /// a content checksum stores no data checksum, so only its structure (and tar's headers) is verified. Every
    /// stream or frame of a single file is looked at (`xzStreamsAllChecked`, `zstdFramesAllChecked`); when that
    /// walk cannot tell (several volumes, trailing bytes, past its limits, a cancelled task) only the first one is
    /// read, and an unreadable or unrecognized start keeps the format's coverage.
    static func integrityCoverage(for format: ArchiveFormat, urls: [URL]) -> ArchiveIntegrityCoverage {
        let base = integrityCoverage(for: format)
        guard ([.xz, .tarXz, .zstd, .tarZstd] as [ArchiveFormat]).contains(format), let url = urls.first
        else { return base }
        if urls.count == 1, let all = format == .xz || format == .tarXz ? xzStreamsAllChecked(at: url)
            : zstdFramesAllChecked(at: url) {
            return all ? base : .headersOnly
        }
        guard let head = leadingBytes(of: url, count: 64) else { return base }
        if format == .xz || format == .tarXz {
            // Stream header: magic FD 37 7A 58 5A 00, then the flags 00 <check>; check ID 0 is None.
            guard head.count >= 8, head.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) else { return base }
            return head[7] & 0x0F == 0 ? .headersOnly : base
        }
        // zstd: skippable frames (magic 0x184D2A5?) first, then 28 B5 2F FD and the frame header descriptor, whose
        // bit 2 is Content_Checksum_flag.
        var i = 0
        var frames = 0
        while frames < 8, i + 8 <= head.count, head[i] & 0xF0 == 0x50, head[i + 1] == 0x2A, head[i + 2] == 0x4D,
              head[i + 3] == 0x18 {
            let size = Int(head[i + 4]) | Int(head[i + 5]) << 8 | Int(head[i + 6]) << 16 | Int(head[i + 7]) << 24
            guard size <= 32 else { return base }   // a large skippable frame: the frame header is past `head`
            i += 8 + size
            frames += 1
        }
        guard i + 5 <= head.count, Array(head[i..<(i + 4)]) == [0x28, 0xB5, 0x2F, 0xFD] else { return base }
        return head[i + 4] & 0x04 == 0 ? .headersOnly : base
    }

    /// True when the RAR at `url` is solid (RAR4 main header MHD_SOLID, RAR5 main archive flag 0x0004); nil when
    /// it cannot tell (no RAR signature at offset 0, as in a self-extractor, or an encrypted RAR5 main header).
    static func isSolidRAR(at url: URL?) -> Bool? {
        guard let url, let b = leadingBytes(of: url, count: 64) else { return nil }
        let rar4: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        let rar5: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        if b.starts(with: rar4) {
            // HEAD_CRC(2), HEAD_TYPE(1) 0x73, HEAD_FLAGS(2, little-endian).
            guard b.count >= 12, b[9] == 0x73 else { return nil }
            return (Int(b[10]) | Int(b[11]) << 8) & 0x0008 != 0
        }
        guard b.starts(with: rar5) else { return nil }
        // CRC32(4), then vints: header size, header type (1 = main), header flags, [extra area size], [data size],
        // archive flags.
        var i = 12
        func vint() -> UInt64? {
            var v: UInt64 = 0
            for shift in stride(from: 0, to: 63, by: 7) {
                guard i < b.count else { return nil }
                let byte = b[i]
                i += 1
                v |= UInt64(byte & 0x7F) << UInt64(shift)
                if byte & 0x80 == 0 { return v }
            }
            return nil
        }
        guard vint() != nil, vint() == 1, let flags = vint() else { return nil }
        if flags & 0x1 != 0 { guard vint() != nil else { return nil } }
        if flags & 0x2 != 0 { guard vint() != nil else { return nil } }
        guard let archiveFlags = vint() else { return nil }
        return archiveFlags & 0x0004 != 0
    }

    /// Up to `count` bytes from the start of `url`; nil when it cannot be opened. Non-blocking, so a FIFO swapped in
    /// for the archive gives no bytes instead of a hang.
    static func leadingBytes(of url: URL, count: Int) -> [UInt8]? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: count)
        let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, 0) }
        guard n > 0 else { return nil }
        return Array(buffer.prefix(n))
    }

    /// The synchronous core.
    /// Runs inside one `withUTF8CType` with no suspension points, so `Task.isCancelled` reads the caller's state.
    ///
    /// - Only each path's winning header is checked (`headerOrdinalByPath`); earlier duplicates and headers past the
    ///   last listed one are drained (read, unchecked, cancellable) as extraction's skip reads them. In 7z a
    ///   losing duplicate is skipped unread, never checked or named: libarchive's skip decodes nothing until the
    ///   session decodes a folder, but after that it decodes the loser's folder in the next header read. A fatal
    ///   failure there resumes in a fresh session at that header, without a row (its folder-mates read the damage
    ///   themselves). So 7z drains only headers past the last listed one, and a fatal failure there ends the pass
    ///   without a row: every listed file was already reached.
    ///   Directories, symlinks and devices are checked by their header alone and never
    ///   named in the report (`nonRegularPaths`): `failures` and `notChecked` hold regular files only.
    /// - Known limit (7z): libarchive reads a symlink's target, its data, while reading its header, so reaching a
    ///   symlink decodes its folder up to it even where extraction's skip would not (a probe's or a fresh
    ///   session's skip of the headers before its entry included); damage there fails as a header read, which
    ///   stops the pass or the probe search, leaving the files after it `notChecked`. Conservative (extraction's
    ///   own header walk fails at that symlink too), never a missed failure; lifting it needs libarchive to read
    ///   link targets lazily.
    /// - Entries the engine can never decrypt (RAR encryption, zip strong encryption) are failures with the
    ///   reader's `undecryptableError`, not read.
    /// - Data failures map through `readFailure` as in extraction. `.cancelled` always throws. Before any entry's
    ///   data was read (to its end, an empty file's included, or to a failure with damage), `.io` throws; after
    ///   that it is a failure row and the pass stops. A fatal failure while some part of the session no longer
    ///   opens is that part's `.io` (`ioIfPartUnreadable`). `.passwordRequired` on an entry's data is a row of
    ///   its own (never folded) and the pass goes on; the report throws `.passwordRequired` only when no entry's
    ///   data could be read and every failure is `.passwordRequired` (an all-encrypted archive). Everything else
    ///   is a failure row. After an ARCHIVE_FATAL read nothing more can be read in that session: the rest is
    ///   `notChecked`, except in 7z (`resumeAfterFatal`).
    /// - 7z resume: a fresh session reads only the folder of the first entry whose data it reads (libarchive's
    ///   skips before that just add up bytes), as extraction does. So after a fatal data failure, fresh sessions
    ///   from `open` probe the non-empty regular files after it: the next one, then the 2nd, 4th, 8th... after it,
    ///   then a binary search between the last failing and the first clean one. A probe that fails is recorded
    ///   (equal damage in the same folder folds into the row; a probe's `.io` is a row and ends the search); untried files stay `notChecked`. Probes report progress. The pass resumes in a fresh session
    ///   after the last failing probe, which reads the clean one again: only the pass marks a file checked. At most
    ///   `maxResumeOpens` sessions per test; past that, or when a probe cannot reach its entry, the rest is
    ///   `notChecked`. A fresh session that fails to open is a failed header read on the first file it was to
    ///   read (`.io` throws before any data was read), and the rest is `notChecked`. Cancellation is checked before
    ///   each fresh session and per block, but one block read may decode a whole solid folder up to the entry in
    ///   one uncancellable libarchive call: a cancel waits for at most one, and the cap bounds their total per test.
    /// - A stream that ends before the last listed header is a failed header read: `.io` when a part no longer
    ///   opens, else `.corrupted`. Every listed regular file the pass never reached is `notChecked`; that may be
    ///   the only trace, with no row: a 7z resume past a losing duplicate that gets no fresh session (the cap).
    ///   A fresh session that fails to open names the first file it was to read.
    /// - A failed header read stops the pass (the header ordinals after it are unknown). `.io` and
    ///   `.passwordRequired` there throw before any entry's data was read. Otherwise it is a failure of the
    ///   header's own path when that is a regular file; otherwise (a directory, symlink or device, a losing
    ///   duplicate, or the read past the last listed header) a failure of the last regular file reached in this
    ///   session, so libarchive's failure is never lost; with none reached in it, of the first regular file at
    ///   or after the header, never one an earlier session read and counted as checked. With none of those,
    ///   the rows so far carry the damage, or it throws when there are none. A path that already has a row
    ///   keeps it.
    /// - After the last listed header the stream is read to its end, so a compressor's trailer check runs.
    /// - Folding: in 7z and solid RAR (`isSolidRAR`), a `.corrupted` data failure right after another one with the same message
    ///   (numbers masked: CRC values differ per entry) joins that row's `sameBlockPaths`. In 7z only when both
    ///   entries' data is in the same folder (`kernir_read_7zip_entry_folder`, patch 0030): a non-solid 7z's
    ///   files, and a later damaged folder a probe jumps to, are rows of their own. libarchive does not say which
    ///   RAR entries share a solid block, so there consecutive equal damage is taken as one block. In a single
    ///   compressed stream (tar.gz, tar.xz, .gz, any filtered archive), any failure, a trailer failure included,
    ///   makes the whole stream untrustworthy: one row, every other regular file reached in its
    ///   `sameBlockPaths`; the files never reached stay `notChecked`, so `affectedPaths` still holds them all.
    /// - Hardlinks: a link whose data holder (or any link of its group) is affected joins the holder's row, or
    ///   `notChecked` with it.
    /// - A zip entry whose local header and central directory give different CRC-32s or sizes is a `.corrupted`
    ///   row even when its data reads cleanly (libarchive only warns, each warning replacing the one before).
    ///
    /// `open` makes the session (`makeSession`; tests pass one over another file with the same listing). A
    /// `.corrupted` open (a small compressed stream is decoded to its trailer while libarchive picks the format)
    /// is a failure of the whole archive: one row on the first regular file, every other one in its
    /// `sameBlockPaths`.
    func integrityTest(progress: ArchiveProgressHandler?,
                       open: () throws(ArchiveError) -> ReadSession) throws -> ArchiveTestReport {
        var coverage = Self.integrityCoverage(for: format, urls: volumeURLs)
        var session: ReadSession
        do throws(ArchiveError) {
            session = try open()
        } catch {
            guard case .corrupted = error else { throw error }
            let listed = entries.filter { !$0.isDirectory && !nonRegularPaths.contains($0.path) }.map(\.path)
            // Only a regular file is named; with none, nothing can carry the row.
            guard let first = listed.first else { throw error }
            progress?(1, nil)
            return ArchiveTestReport(checkedCount: 0,
                                     failures: [ArchiveTestFailure(path: first, error: error,
                                                                   sameBlockPaths: Array(listed.dropFirst()))],
                                     notChecked: [], coverage: coverage)
        }
        if session.urls != volumeURLs { coverage = Self.integrityCoverage(for: format, urls: session.urls) }
        let pathByOrdinal = Dictionary(headerOrdinalByPath.map { ($0.value, $0.key) }, uniquingKeysWith: min)
        let entryByPath = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        // Listed headers in archive order; `dataPaths` are the regular files among them.
        let listedOrdinals = pathByOrdinal.keys.sorted()
        let listedPaths = listedOrdinals.compactMap { pathByOrdinal[$0] }
        let dataPaths = listedPaths.filter { entryByPath[$0]?.isDirectory != true && !nonRegularPaths.contains($0) }
        let dataSet = Set(dataPaths)
        let lastListed = listedOrdinals.last ?? -1
        let isSingleStream = !session.filterCodes.isEmpty
            || ([.tarGzip, .tarBzip2, .tarXz, .tarZstd, .gzip, .bzip2, .xz, .zstd] as [ArchiveFormat]).contains(format)
        // Non-solid RAR stores each file on its own: equal back-to-back damage there is two rows.
        let foldsSolid = format == .sevenZip || (format == .rar && Self.isSolidRAR(at: session.urls.first) == true)
        let resumesAfterFatal = format == .sevenZip && !isSingleStream

        let totalBytes = SizeSum.of(dataPaths.map { entryByPath[$0]?.size ?? 0 }) ?? 0
        let totalUnits = max(listedPaths.count, 1)
        var doneBytes: Int64 = 0
        var doneUnits = 0
        var lastReported = -1.0
        var lastPath: String?
        func report(_ path: String?, final: Bool = false) {
            guard let progress else { return }
            if let path { lastPath = path }
            if final { progress(1, lastPath); return }
            var f = totalBytes > 0 ? Double(doneBytes) / Double(totalBytes) : Double(doneUnits) / Double(totalUnits)
            f = min(max(f, 0), 0.99)
            guard f - lastReported >= 0.01 else { return }
            lastReported = f
            progress(f, path)
        }

        // Rows are built once: `openRow` takes solid folds in place and moves to `failures` when the next row
        // starts or the pass ends.
        var failures: [ArchiveTestFailure] = []
        // `folder`: the 7z folder of the row's data entry (nil: none, or not 7z).
        var openRow: (path: String, error: ArchiveError, sameBlockPaths: [String], folder: Int?)?
        var affected = Set<String>()
        var checked = Set<String>()
        var reached = Set<String>()
        var lastReachedData: String?
        // Some entry's data was read: to its end (empty included), or to a failure other than a missing password.
        var anyDataRead = false
        // The previous data entry's masked `.corrupted` message, nil after any other outcome (solid folding only).
        var previousFoldKey: String?
        func closeRow() {
            guard let row = openRow else { return }
            failures.append(ArchiveTestFailure(path: row.path, error: row.error, sameBlockPaths: row.sameBlockPaths))
            openRow = nil
        }
        // `folder`: the 7z folder of a data entry's data (`folder(of:)`); 7z folds only within one folder.
        func record(_ path: String, _ error: ArchiveError, dataEntry: Bool, folder: Int? = nil) {
            var key: String?
            if dataEntry, foldsSolid, case .corrupted(let message) = error { key = Self.foldKey(message) }
            defer { if dataEntry { previousFoldKey = key } }
            guard affected.insert(path).inserted else { return }
            if let key, key == previousFoldKey, let row = openRow,
               format != .sevenZip || (folder != nil && folder == row.folder) {
                openRow?.sameBlockPaths.append(path)
                return
            }
            closeRow()
            openRow = (path, error, [], folder)
        }
        // The 7z folder of the current header's data in `session`; nil outside 7z or with no data in a folder.
        func folder(of session: ReadSession) -> Int? {
            guard format == .sevenZip else { return nil }
            let index = kernir_read_7zip_entry_folder(session.handle)
            return index >= 0 ? Int(index) : nil
        }

        try withUTF8CType {
            var ordinal = 0
            // The first regular file whose header is at or after ordinal `at`.
            func firstDataPath(atOrAfter at: Int) throws(ArchiveError) -> String? {
                for (i, p) in dataPaths.enumerated() {
                    if i & 0x3FF == 0, Task.isCancelled { throw ArchiveError.cancelled }
                    if let o = headerOrdinalByPath[p], o >= at { return p }
                }
                return nil
            }
            // A failed header read (or a fatal failure in a skipped entry's data) at `at`. Throws when the report
            // cannot carry it; otherwise records it and the caller stops the pass.
            func failHeader(_ error: ArchiveError, encrypted: Bool, at: Int) throws(ArchiveError) {
                let mapped = ioIfPartUnreadable(
                    readFailure(error, format: format, encrypted: encrypted, hasPassphrase: session.hasPassphrase,
                                zipStrongEncryption: zipStrongEncryption),
                    fatal: session.lastFailureWasFatal, session: session)
                switch mapped {
                case .cancelled: throw mapped
                case .io, .passwordRequired: if !anyDataRead { throw mapped }
                default: break
                }
                // The header's own path when it is a regular file; else the last regular file reached in this
                // session (`lastReachedData` is reset with each fresh one: an earlier session's file read cleanly
                // and was checked), else the first one at or after `at`, unread in every session.
                let own = pathByOrdinal[at].flatMap { dataSet.contains($0) ? $0 : nil }
                let firstAfter = try own == nil && lastReachedData == nil ? firstDataPath(atOrAfter: at) : nil
                guard let path = own ?? lastReachedData ?? firstAfter else {
                    // Nothing unread to name: the rows so far carry the damage; with none, throw.
                    if failures.isEmpty, openRow == nil { throw mapped }
                    return
                }
                reached.insert(path)
                record(path, mapped, dataEntry: false)
            }

            // 7z resume (see above). Headers before `resumeAt` are skipped unread: in a fresh session libarchive
            // only adds up their bytes.
            var resumeAt = 0
            var resumeOpens = 0
            var probeOrdinals: [Int]?
            // A fresh session to read from header ordinal `at` on; nil ends the resume (the files not reached stay
            // notChecked). Past the cap, no row. A failed open is handled as a failed header read: `.cancelled`
            // throws, `.io` and `.passwordRequired` throw before any entry's data was read; otherwise it is a row
            // on the first regular file at or after `at` (with none, the rows so far carry it, or it throws).
            func freshSession(at: Int) throws(ArchiveError) -> ReadSession? {
                if Task.isCancelled { throw ArchiveError.cancelled }
                guard resumeOpens < Self.maxResumeOpens else { return nil }
                resumeOpens += 1
                do throws(ArchiveError) {
                    return try open()
                } catch {
                    switch error {
                    case .cancelled: throw error
                    case .io, .passwordRequired: if !anyDataRead { throw error }
                    default: break
                    }
                    guard let path = try firstDataPath(atOrAfter: at) else {
                        if failures.isEmpty, openRow == nil { throw error }
                        return nil
                    }
                    reached.insert(path)
                    record(path, error, dataEntry: false)
                    return nil
                }
            }
            // Reads the regular file at header ordinal `target` in a fresh session. true: read to its end without
            // error; false: failed, recorded; nil: the search stops (cap, open or header failure, `.io`).
            func probe(_ target: Int) throws(ArchiveError) -> Bool? {
                guard let path = pathByOrdinal[target], let fresh = try freshSession(at: target) else { return nil }
                var k = 0
                while true {
                    if Task.isCancelled { throw ArchiveError.cancelled }
                    let next: OpaquePointer?
                    do throws(ArchiveError) {
                        next = try fresh.nextHeader()
                    } catch {
                        return nil
                    }
                    guard let entry = next else { return nil }
                    // A 7z symlink header before `target` decodes its folder here (the known limit above).
                    if k < target {
                        k += 1
                        continue
                    }
                    let encrypted = archive_entry_is_data_encrypted(entry) != 0
                        || archive_entry_is_encrypted(entry) != 0
                    // Progress moves while a probe reads; a clean probe's bytes are taken back (the pass reads it
                    // again), a failing one's stay (the pass resumes after it).
                    var probeBytes: Int64 = 0
                    while true {
                        if Task.isCancelled { throw ArchiveError.cancelled }
                        do throws(ArchiveError) {
                            guard let block = try fresh.readBlock() else {
                                doneBytes -= probeBytes
                                return true
                            }
                            probeBytes += Int64(block.buffer.count)
                            doneBytes += Int64(block.buffer.count)
                            report(path)
                        } catch {
                            let mapped = ioIfPartUnreadable(
                                readFailure(error, format: format, encrypted: encrypted,
                                            hasPassphrase: fresh.hasPassphrase,
                                            zipStrongEncryption: zipStrongEncryption),
                                fatal: fresh.lastFailureWasFatal, session: fresh)
                            switch mapped {
                            case .cancelled: throw mapped
                            case .io:
                                // As in the pass: a row (some data was read before the fatal failure that led
                                // here, or it throws), and the search ends.
                                if !anyDataRead { throw mapped }
                                record(path, mapped, dataEntry: true, folder: folder(of: fresh))
                                return nil
                            default:
                                record(path, mapped, dataEntry: true, folder: folder(of: fresh))
                                return false
                            }
                        }
                    }
                }
            }
            // After a fatal data failure at header ordinal `failed`: the session to go on in and the ordinal to
            // resume at, or nil to end the pass. Failing probes are found in archive order, so their rows are too.
            func resumeAfterFatal(_ failed: Int) throws(ArchiveError) -> (session: ReadSession, at: Int)? {
                if probeOrdinals == nil {
                    var list: [Int] = []
                    for (i, o) in listedOrdinals.enumerated() {
                        if i & 0x3FF == 0, Task.isCancelled { throw ArchiveError.cancelled }
                        if let p = pathByOrdinal[o], dataSet.contains(p), entryByPath[p]?.size != 0 { list.append(o) }
                    }
                    probeOrdinals = list
                }
                let candidates = probeOrdinals ?? []
                var lo = 0, hi = candidates.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if candidates[mid] <= failed { lo = mid + 1 } else { hi = mid }
                }
                let base = lo, n = candidates.count - lo
                guard n > 0 else { return nil }
                // Indices into candidates[base...]; -1 is the failed entry itself.
                var lastFailing = -1
                var clean = 0
                func probeAt(_ k: Int) throws(ArchiveError) -> Bool? { try probe(candidates[base + k]) }
                while true {
                    guard let ok = try probeAt(clean) else { return nil }
                    if ok { break }
                    lastFailing = clean
                    guard clean < n - 1 else { return nil }
                    clean = min(2 * clean + 1, n - 1)
                }
                while clean - lastFailing > 1 {
                    let mid = lastFailing + (clean - lastFailing) / 2
                    guard let ok = try probeAt(mid) else { return nil }
                    if ok { clean = mid } else { lastFailing = mid }
                }
                let at = (lastFailing < 0 ? failed : candidates[base + lastFailing]) + 1
                guard let fresh = try freshSession(at: at) else { return nil }
                return (fresh, at)
            }

            // 7z: the ordinal of the last losing duplicate skipped unread in the pass.
            var unreadLoser = -1
            pass: while true {
                if Task.isCancelled { throw ArchiveError.cancelled }
                let next: OpaquePointer?
                do throws(ArchiveError) {
                    next = try session.nextHeader()
                    // libarchive ends a stream that runs out before the listed headers with a clean EOF and no
                    // error: a part of a multi-volume set that no longer opens leaves an empty stream (the format
                    // bidders seek over every part at open). That is never the archive's real end.
                    if next == nil, ordinal <= lastListed {
                        throw unreadablePart(of: session) ?? .corrupted("The archive ends unexpectedly")
                    }
                } catch {
                    let encrypted = session.failedEntry.map { archive_entry_is_encrypted($0) != 0 } ?? false
                    // 7z: a header read first skips the previous header's unread data. Once this session decodes
                    // a folder, skipping a losing duplicate decodes it too, so damage in the loser's folder fails
                    // this read. Resume at this header in a fresh session, with no row: there the skips decode
                    // nothing, and a folder-mate after the loser reads (and fails on) the damage itself, as
                    // extraction does. `ordinal > resumeAt`: the loser was skipped in this session, never before
                    // `resumeAt`, so a fresh session never retries the same read.
                    if resumesAfterFatal, ordinal > resumeAt, unreadLoser == ordinal - 1, session.lastFailureWasFatal {
                        let mapped = ioIfPartUnreadable(
                            readFailure(error, format: format, encrypted: encrypted,
                                        hasPassphrase: session.hasPassphrase, zipStrongEncryption: zipStrongEncryption),
                            fatal: true, session: session)
                        switch mapped {
                        case .cancelled: throw mapped
                        case .io: break
                        default:
                            // No fresh session (the cap, an open failure, a row then): the files not reached stay
                            // notChecked.
                            guard let fresh = try freshSession(at: ordinal) else { break pass }
                            session = fresh
                            lastReachedData = nil
                            resumeAt = ordinal
                            ordinal = 0
                            previousFoldKey = nil
                            continue pass
                        }
                    }
                    try failHeader(error, encrypted: encrypted, at: ordinal)
                    break pass
                }
                guard let entry = next else { break }
                // Same header bound as the listing walk and extraction's trailer drain: a session with more headers
                // than the listing allows changed on disk. Only the drain past the last listed header can get here
                // (the listing holds every listed ordinal under it); no test builds 4 million headers.
                guard ordinal < NestingLimits.standard.maxEntries else {
                    try failHeader(.io("archive changed on disk"), encrypted: false, at: ordinal)
                    break pass
                }
                let o = ordinal
                ordinal += 1
                if o < resumeAt { continue }
                // Past the last listed header (trailer checks) or a losing duplicate: its data is read here block by
                // block, so a long skip stays cancellable. A non-fatal failure is ignored, as libarchive's own skip
                // ignores it; a fatal one fails as the next header read would.
                guard o <= lastListed, let path = pathByOrdinal[o] else {
                    if resumesAfterFatal, o <= lastListed {
                        unreadLoser = o
                        continue
                    }
                    let skippedEncrypted = archive_entry_is_encrypted(entry) != 0
                    while true {
                        if Task.isCancelled { throw ArchiveError.cancelled }
                        do throws(ArchiveError) {
                            guard try session.readBlock() != nil else { break }
                        } catch {
                            guard session.lastFailureWasFatal else { break }
                            // 7z: every unlisted header up to the last listed one is a loser, skipped unread
                            // above, so this is a header past the last listed one. Every listed file was already
                            // reached and there is nothing after it to resume at: the pass ends, with no row.
                            if !resumesAfterFatal { try failHeader(error, encrypted: skippedEncrypted, at: o) }
                            break pass
                        }
                    }
                    continue
                }
                reached.insert(path)
                defer {
                    doneUnits += 1
                    report(path)
                }
                // The listing's regular files, a tar hardlink header (file type 0) included: its read is empty.
                guard dataSet.contains(path) else { continue }
                lastReachedData = path
                // A zip whose local header and central directory disagree on the CRC-32: libarchive only warns
                // and checks the data against the local value, so the entry may read cleanly. Still damage.
                if format == .zip, let warning = archive_error_string(session.handle).map({ String(cString: $0) }),
                   warning.hasPrefix("Inconsistent ") {
                    record(path, .corrupted(warning), dataEntry: false)
                }

                let dataEncrypted = archive_entry_is_data_encrypted(entry) != 0
                if dataEncrypted,
                   let unsupported = undecryptableError(format: format, zipStrongEncryption: zipStrongEncryption) {
                    record(path, unsupported, dataEntry: true)
                    continue
                }
                let encrypted = dataEncrypted || archive_entry_is_encrypted(entry) != 0
                var failure: ArchiveError?
                while true {
                    if Task.isCancelled { throw ArchiveError.cancelled }
                    do throws(ArchiveError) {
                        guard let block = try session.readBlock() else { break }
                        doneBytes += Int64(block.buffer.count)
                        report(path)
                    } catch {
                        failure = ioIfPartUnreadable(
                            readFailure(error, format: format, encrypted: encrypted,
                                        hasPassphrase: session.hasPassphrase, zipStrongEncryption: zipStrongEncryption),
                            fatal: session.lastFailureWasFatal, session: session)
                        break
                    }
                }
                guard let failure else {
                    checked.insert(path)
                    anyDataRead = true
                    previousFoldKey = nil
                    continue
                }
                switch failure {
                case .cancelled: throw failure
                case .io:
                    if !anyDataRead { throw failure }
                    record(path, failure, dataEntry: true)
                    break pass
                case .passwordRequired:
                    record(path, failure, dataEntry: true)
                default:
                    anyDataRead = true
                    record(path, failure, dataEntry: true, folder: folder(of: session))
                }
                if session.lastFailureWasFatal {
                    guard resumesAfterFatal, let resumed = try resumeAfterFatal(o) else { break pass }
                    session = resumed.session
                    lastReachedData = nil
                    ordinal = 0
                    resumeAt = resumed.at
                    previousFoldKey = nil
                }
            }
        }
        closeRow()
        if !anyDataRead, !failures.isEmpty, failures.allSatisfy({ $0.error == .passwordRequired }) {
            throw ArchiveError.passwordRequired
        }

        // A single stream fails as a whole: one row naming every other regular file reached.
        if isSingleStream, let first = failures.first {
            var others: [String] = []
            for (i, p) in dataPaths.enumerated() {
                if i & 0x3FF == 0, Task.isCancelled { throw ArchiveError.cancelled }
                if p != first.path, reached.contains(p) { others.append(p) }
            }
            failures = [ArchiveTestFailure(path: first.path, error: first.error, sameBlockPaths: others)]
            affected = Set(others)
            affected.insert(first.path)
        }
        var notChecked: [String] = []
        for (i, p) in dataPaths.enumerated() {
            if i & 0x3FF == 0, Task.isCancelled { throw ArchiveError.cancelled }
            if !reached.contains(p), !affected.contains(p) { notChecked.append(p) }
        }
        (failures, notChecked) = try Self.foldHardlinks(failures: failures, notChecked: notChecked,
                                                        order: dataPaths, links: hardlinkTargetByPath)
        // Hardlink folding may have added checked links.
        for row in failures {
            affected.insert(row.path)
            affected.formUnion(row.sameBlockPaths)
        }
        affected.formUnion(notChecked)
        report(nil, final: true)
        return ArchiveTestReport(checkedCount: checked.subtracting(affected).count, failures: failures,
                                 notChecked: notChecked, coverage: coverage)
    }

    /// Adds every hardlink whose group (a link, its target, the target's other links) has an affected member to
    /// that member's row, or to `notChecked`, in archive order (`order`). Linear: each group is visited once.
    /// `links`: hardlink path -> target path.
    static func foldHardlinks(failures: [ArchiveTestFailure], notChecked: [String], order: [String],
                              links: [String: String]) throws(ArchiveError) -> ([ArchiveTestFailure], [String]) {
        guard !links.isEmpty else { return (failures, notChecked) }
        var steps = 0
        func step() throws(ArchiveError) {
            steps += 1
            if steps & 0x3FF == 0, Task.isCancelled { throw .cancelled }
        }
        // Union-find over link -> target edges, with path compression.
        var parent: [String: String] = [:]
        func find(_ p: String) -> String {
            var root = p
            while let q = parent[root], q != root { root = q }
            var p = p
            while p != root, let next = parent[p] {
                parent[p] = root
                p = next
            }
            return root
        }
        for (link, target) in links {
            try step()
            let a = find(link), b = find(target)
            parent[a] = a
            if a != b { parent[b] = a }
        }
        var groups: [String: [String]] = [:]
        for p in order where parent[p] != nil {
            try step()
            groups[find(p), default: []].append(p)
        }

        var taken = Set(notChecked)
        for row in failures {
            taken.insert(row.path)
            taken.formUnion(row.sameBlockPaths)
        }
        var visitedGroups = Set<String>()
        // The members of `p`'s group not yet in any row or `notChecked`, each group once.
        func untaken(_ p: String) throws(ArchiveError) -> [String] {
            try step()
            guard parent[p] != nil, visitedGroups.insert(find(p)).inserted else { return [] }
            var found: [String] = []
            for q in groups[find(p)] ?? [] where !taken.contains(q) {
                taken.insert(q)
                found.append(q)
            }
            return found
        }
        var rows = failures
        for k in rows.indices {
            var extra = try untaken(rows[k].path)
            for p in rows[k].sameBlockPaths { extra += try untaken(p) }
            if !extra.isEmpty {
                rows[k] = ArchiveTestFailure(path: rows[k].path, error: rows[k].error,
                                             sameBlockPaths: rows[k].sameBlockPaths + extra)
            }
        }
        var unreached = Set(notChecked)
        for p in notChecked { unreached.formUnion(try untaken(p)) }
        var ordered: [String] = []
        for p in order {
            try step()
            if unreached.contains(p) { ordered.append(p) }
        }
        return (rows, ordered)
    }

    /// A fatal failure in a session whose part no longer opens, or changed on disk, is that part's `.io`, not
    /// damage: libarchive reports a part it cannot switch to as "Seek error" or truncated data. Probed once per
    /// fatal failure: at most once per session, as a fatal failure ends the session (in 7z a fresh one may follow,
    /// up to `maxResumeOpens`).
    func ioIfPartUnreadable(_ error: ArchiveError, fatal: Bool, session: ReadSession) -> ArchiveError {
        guard fatal, case .corrupted = error, let unreadable = unreadablePart(of: session) else { return error }
        return unreadable
    }

    /// `unreadablePart(of:stamps:)` for the session's parts; their open-time stamps are compared when the session
    /// reads this reader's own files (a test seam may read another file).
    func unreadablePart(of session: ReadSession) -> ArchiveError? {
        Self.unreadablePart(of: session.urls, stamps: session.urls == volumeURLs ? stamps : nil)
    }

    /// `.io` for the first of `urls` that changed on disk since its stamp in `stamps` was taken ("archive changed on
    /// disk") or cannot be opened for reading; nil when every one is unchanged and opens. The open never blocks: a
    /// FIFO swapped in for a part would otherwise wait for a writer.
    static func unreadablePart(of urls: [URL], stamps: [FileStamp]?) -> ArchiveError? {
        for (k, url) in urls.enumerated() {
            if let stamps, k < stamps.count {
                do throws(ArchiveError) {
                    guard try FileStamp(url: url) == stamps[k] else { return .io("archive changed on disk") }
                } catch {
                    return error
                }
            }
            let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                return .io("Could not read \(url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            close(fd)
        }
        return nil
    }

    /// A message with its numbers masked, so two CRC mismatches compare equal.
    static func foldKey(_ message: String) -> String {
        foldKeyPattern.stringByReplacingMatches(in: message, range: NSRange(message.startIndex..., in: message),
                                                withTemplate: "#")
    }

    /// Fresh sessions one test may open to resume a 7z after fatal failures (probes and resumes together). Each may
    /// decode up to a whole solid folder in one uncancellable libarchive call before its entry's first block.
    /// Cancellation is checked before each open, so a cancel waits for at most one such decode whatever the cap;
    /// the cap only limits a test's total work (at most 32 such decodes). One damaged folder of F files takes about
    /// 2 log2(F) + 2 sessions (doubling, binary search, resume): 16 would leave the folders after a damaged one of
    /// ~128 files `notChecked`; 32 gets past one of ~32k files, or two of ~100 files.
    static let maxResumeOpens = 32

    nonisolated(unsafe) private static let foldKeyPattern = try! NSRegularExpression(pattern: "0x[0-9a-fA-F]+|[0-9]+")
}

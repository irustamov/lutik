import Foundation
import CLibArchive

/// `Archive.extractEntryForPreview`: one entry, one streaming pass, a hard cap on what it writes and decodes.
extension LibArchiveReader {
    /// Free space the destination volume must keep beyond `maxBytes` before a preview extraction starts.
    static let previewFreeSpaceMargin: Int64 = 256 << 20
    /// Bytes a preview extraction may decode in all (skipped entries plus the output), per byte of `maxBytes`.
    static let previewDecodeFactor: Int64 = 4

    /// The space available on the volume holding `directory`: the important-usage capacity (APFS counts purgeable
    /// space), else statfs's blocks available to an unprivileged process; nil when neither can be read.
    static func availableCapacity(at directory: URL) -> Int64? {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        var fs = statfs()
        guard statfs(directory.path, &fs) == 0 else { return nil }
        let (bytes, overflow) = Int64(clamping: fs.f_bavail).multipliedReportingOverflow(by: Int64(clamping: fs.f_bsize))
        return overflow ? .max : bytes
    }

    /// See `Archive.extractEntryForPreview`. `availableCapacity` and `afterOutputBlock` (run after each block
    /// written to the temporary file) are test seams.
    static func extractEntryForPreview(at url: URL, password: String?, path: String, to destination: URL,
                                       maxBytes: Int64,
                                       availableCapacity: (URL) -> Int64? = LibArchiveReader.availableCapacity(at:),
                                       afterOutputBlock: () -> Void = {}) throws {
        // Negative counts as 0; the top is clamped so `maxBytes` + the margin and 4 × `maxBytes` never overflow (no
        // volume has that much free space, so the free-space check still decides).
        let maxBytes = min(max(maxBytes, 0), (Int64.max - previewFreeSpaceMargin) / previewDecodeFactor)
        guard let target = EntryPath.normalize(path) else { throw ArchiveError.entryNotFound(path) }

        // The destination: an existing parent folder, and no symlink where the file goes.
        let parent = destination.deletingLastPathComponent()
        var st = stat()
        guard stat(parent.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw ArchiveError.io("The folder for \(destination.lastPathComponent) does not exist")
        }
        if lstat(destination.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw ArchiveError.io("\(destination.lastPathComponent) is a symbolic link")
        }
        guard let free = availableCapacity(parent) else {
            throw ArchiveError.io("Could not read the free space for \(destination.lastPathComponent)")
        }
        guard free >= maxBytes + previewFreeSpaceMargin else {
            throw ArchiveSpaceError(needed: maxBytes + previewFreeSpaceMargin, available: free)
        }

        var decodeBudget = Budget(remaining: maxBytes * previewDecodeFactor)
        let (parts, _) = try volumes(of: url)
        let limits = NestingLimits.preview
        let session = try ReadSession(urls: parts, password: password, limits: limits)
        let targetIsASCII = target.utf8.allSatisfy { $0 < 0x80 }
        var ordinal = 0
        var nameBytes = 0
        var format: ArchiveFormat?
        // The first encrypted non-empty file header so far (0-based), as `walkHeaders` tracks it for 7z arbitration.
        var firstEncrypted: Int?
        // A compressed stream (gz, bz2, xz, zst...) may also decode inside `nextHeader` (pax bodies, long names,
        // the end of a stream): what its decompressor has handed on in all is held to the same 4 × `maxBytes`. A
        // check, not a charge, so nothing is counted twice.
        let filtered = !session.filterCodes.isEmpty
        let decodedAtOpen = archive_filter_bytes(session.handle, 0)
        func checkDecoded() throws {
            guard filtered else { return }
            if archive_filter_bytes(session.handle, 0) - decodedAtOpen > maxBytes * previewDecodeFactor {
                throw ArchiveNestingError(limit: .extractedBytes)
            }
        }

        while true {
            if Task.isCancelled { throw ArchiveError.cancelled }
            let entry: OpaquePointer?
            do {
                entry = try session.nextHeader()
            } catch {
                throw headerFailure(error, session: session, url: url, password: password, ordinal: ordinal,
                                    firstEncrypted: firstEncrypted)
            }
            try checkDecoded()
            guard let entry else {
                if ordinal == 0, mapArchiveFormat(formatCode: session.formatCode, filterCodes: session.filterCodes) == nil {
                    throw ArchiveError.unsupportedFormat
                }
                throw ArchiveError.entryNotFound(path)
            }
            if ordinal == 0 {
                format = mapArchiveFormat(formatCode: session.formatCode, filterCodes: session.filterCodes)
            }
            guard let format else { throw ArchiveError.unsupportedFormat }

            // The walk's per-header limits, checked before any name is decoded (`walkHeaders`).
            guard ordinal < limits.maxEntries else { throw ArchiveNestingError(limit: .entryCount) }
            ordinal += 1
            let stored = EntryNameDecoder.storedLengths(of: entry)
            guard max(stored.name, stored.hardlink, stored.symlink) <= limits.maxRawNameBytes else {
                throw ArchiveNestingError(limit: .pathLength)
            }
            nameBytes += stored.name + stored.hardlink + stored.symlink
            guard nameBytes <= NestingBudget.allowance(limits.maxTotalNameBytes, limits.nameBytesPerEntry, ordinal,
                                                       cap: limits.maxEntries) else {
                throw ArchiveNestingError(limit: .totalPathBytes)
            }

            let base = session.formatCode & Int32(ARCHIVE_FORMAT_BASE_MASK)
            let isRaw = base == Int32(ARCHIVE_FORMAT_RAW)
            let fileType = archive_entry_filetype(entry) & mode_t(S_IFMT)
            let size: Int64? = archive_entry_size_is_set(entry) != 0 ? archive_entry_size(entry) : nil
            // A file with bytes: a plain file, or a hard link that carries the data, only where the format stores
            // it with a link: pax tar and cpio (newc keeps it on the last link). libarchive keeps a bogus size on a
            // plain ustar link (it cannot tell one from pax) and zeroes GNU tar's.
            let formatCode = session.formatCode
            let linkMayCarryData = base == Int32(ARCHIVE_FORMAT_CPIO)
                || formatCode == Int32(ARCHIVE_FORMAT_TAR_PAX_INTERCHANGE)
                || formatCode == Int32(ARCHIVE_FORMAT_TAR_PAX_RESTRICTED)
            let isNewc = formatCode == Int32(ARCHIVE_FORMAT_CPIO_SVR4_NOCRC)
                || formatCode == Int32(ARCHIVE_FORMAT_CPIO_SVR4_CRC)
            let isRegular = fileType == mode_t(S_IFREG)
                && (archive_entry_hardlink(entry) == nil || (linkMayCarryData && (size ?? 0) > 0))
                // newc: an earlier link of a multiply linked file is empty, the data is on the last one.
                && !(isNewc && archive_entry_nlink(entry) > 1 && size == 0)
            let encrypted = archive_entry_is_encrypted(entry) != 0

            // The entry's name as the listing spells it: the raw stream is named after the file.
            let name: String?
            if isRaw {
                name = url.deletingPathExtension().lastPathComponent
            } else {
                switch EntryNameDecoder.listedPathname(of: entry, in: session) {
                case .known(let n)?: name = n
                // Undeclared non-ASCII bytes never decode to an ASCII path; for any other target they are decoded
                // with the encoding detected from this name alone (one pass cannot see the later names).
                case .legacy(let bytes)? where !targetIsASCII:
                    name = EntryNameDecoder.ListedName.legacy(bytes)
                        .resolve(NameDecoding(requested: .automatic, undeclaredNames: [bytes]))
                case .legacy(_)?, nil: name = nil
                }
            }
            var matches = false
            var isDirectory = false
            var normalized: String?
            if let name {
                try NestingBudget.checkMarks(name)
                let separated = separatedName(name, format: format, isRaw: isRaw)
                normalized = EntryPath.normalize(separated)
                isDirectory = fileType == mode_t(S_IFDIR) || separated.utf8.last == UInt8(ascii: "/")
                matches = normalized == target
            }
            if firstEncrypted == nil, encrypted, isRaw || size != 0, normalized != nil, !isDirectory {
                firstEncrypted = ordinal - 1
            }

            func readBlock() throws -> (buffer: UnsafeRawBufferPointer, offset: Int64)? {
                if Task.isCancelled { throw ArchiveError.cancelled }
                let block: (buffer: UnsafeRawBufferPointer, offset: Int64)?
                do throws(ArchiveError) {
                    block = try session.readBlock()
                } catch {
                    let strong = format == .zip && encrypted && ((try? probeZip(session.urls))?.strongEncryption ?? false)
                    throw readFailure(error, format: format, encrypted: encrypted,
                                      hasPassphrase: session.hasPassphrase, zipStrongEncryption: strong)
                }
                try checkDecoded()
                return block
            }

            if matches {
                // The first entry with the path decides: a folder, link or device has no bytes to preview.
                guard isRegular, !isDirectory else { throw ArchiveError.entryNotFound(path) }
                // A declared size past the cap is refused before anything decodes.
                if let size, size > maxBytes { throw ArchiveNestingError(limit: .extractedBytes) }
                // Only a sparse entry's trailing hole has no block: anything else is as long as what it decodes to.
                let sparseSize = archive_entry_sparse_count(entry) > 0 ? size.map { max($0, 0) } : nil
                try writeAtomically(to: destination, maxBytes: maxBytes, declaredSize: sparseSize,
                                    budget: &decodeBudget, readBlock: readBlock, afterOutputBlock: afterOutputBlock)
                return
            }
            // A single compressed file is one entry: no other to look for.
            if isRaw { throw ArchiveError.entryNotFound(path) }

            // Skip the entry's data. Unfiltered tar, cpio, ISO 9660, xar and LHA, and zip read through its central
            // directory, skip by moving past stored bytes (no decoding), so `nextHeader` may do it. Everywhere else
            // (solid 7z and RAR folders, a compressed stream, cab, streaming zip) skipping decodes, so the data is read
            // here, discarded and charged to the budget, with cancellation checked per block.
            let tarLike = base == Int32(ARCHIVE_FORMAT_TAR) || base == Int32(ARCHIVE_FORMAT_CPIO)
            let seeksPast = base == Int32(ARCHIVE_FORMAT_ISO9660) || base == Int32(ARCHIVE_FORMAT_XAR)
                || base == Int32(ARCHIVE_FORMAT_LHA)
            let isZip = base == Int32(ARCHIVE_FORMAT_ZIP)
            let cheapSkip = !filtered && (tarLike || seeksPast || (isZip && session.zipEntryComment != nil))
            guard !cheapSkip else { continue }
            // The streaming zip reader returns no data for a folder or link, yet may decode one's body inside
            // `nextHeader` (a data descriptor and no compressed size, or a compressed link target): uncharged.
            if isZip, !isRegular { throw ArchiveNestingError(limit: .extractedBytes) }
            // A folder has no data, and asking RAR 5 for it fails the whole read; a RAR link's target is in its
            // header (asking a compressed one for data reads past it).
            let isRAR = base == Int32(ARCHIVE_FORMAT_RAR) || base == Int32(ARCHIVE_FORMAT_RAR_V5)
            if fileType == mode_t(S_IFDIR) || (isRAR && !isRegular) { continue }
            do {
                while let block = try readBlock() {
                    try decodeBudget.charge(block.buffer.count)
                }
            } catch let error as ArchiveError where !isRegular && error != .cancelled {
                // A link or device usually has no data, and asking for it fails in some readers: no data to skip;
                // a reader left unusable fails the next header read.
            }
        }
    }

    /// What may still be decoded, in bytes; charging past it throws `.extractedBytes`.
    struct Budget {
        var remaining: Int64

        mutating func charge(_ count: Int) throws(ArchiveNestingError) {
            let n = Int64(clamping: count)
            guard n <= remaining else { throw ArchiveNestingError(limit: .extractedBytes) }
            remaining -= n
        }
    }

    /// Streams the current entry's blocks into a new hidden file beside `destination` (O_EXCL, O_NOFOLLOW, mode
    /// 0600), then renames it into place. Any throw, cancellation included, removes that file first.
    private static func writeAtomically(to destination: URL, maxBytes: Int64, declaredSize: Int64?,
                                        budget: inout Budget,
                                        readBlock: () throws -> (buffer: UnsafeRawBufferPointer, offset: Int64)?,
                                        afterOutputBlock: () -> Void) throws {
        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(".kernir-preview-\(UUID().uuidString).tmp")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw ArchiveError.io("Could not create a temporary file: \(String(cString: strerror(errno)))")
        }
        var isOpen = true
        var renamed = false
        defer {
            if isOpen { close(fd) }
            if !renamed { unlink(temp.path) }
        }
        func failure(_ what: String) -> ArchiveError {
            .io("Could not \(what) \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
        }

        // The logical size so far: blocks may leave holes (sparse entries), which the final ftruncate keeps; a
        // trailing hole has no block, so a sparse entry's declared size (already held to `maxBytes`) sets the
        // length (nil for any other entry).
        var end = declaredSize ?? 0
        while let block = try readBlock() {
            let (blockEnd, overflow) = block.offset.addingReportingOverflow(Int64(clamping: block.buffer.count))
            guard block.offset >= 0, !overflow else { throw ArchiveError.corrupted("Invalid data offset") }
            guard blockEnd <= maxBytes else { throw ArchiveNestingError(limit: .extractedBytes) }
            try budget.charge(block.buffer.count)
            var done = 0
            while done < block.buffer.count {
                let n = pwrite(fd, block.buffer.baseAddress! + done, block.buffer.count - done,
                               off_t(block.offset) + off_t(done))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw failure("write")
                }
                done += n
            }
            end = max(end, blockEnd)
            afterOutputBlock()
        }
        if Task.isCancelled { throw ArchiveError.cancelled }
        guard ftruncate(fd, off_t(end)) == 0 else { throw failure("write") }
        isOpen = false
        guard close(fd) == 0 else { throw failure("write") }
        // rename(2) replaces a link at `destination` itself, never what it points to.
        guard rename(temp.path, destination.path) == 0 else { throw failure("move into place") }
        renamed = true
    }
}

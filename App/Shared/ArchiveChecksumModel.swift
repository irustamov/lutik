import Foundation
import Observation

/// The SHA-256 row of the Info views (Mac popover, iOS sheet) for one document: computed on demand
/// ("Calculate"), cancellable, and dropped when the archive file changes (another URL, or a file on disk with
/// another identity, size, modification date or attribute change date (ctime), as after a save or a replace), so a shown value always belongs
/// to the file now on disk.
@MainActor @Observable
final class ArchiveChecksumModel {
    enum State: Equatable {
        /// A saved file, no checksum asked for yet.
        case idle
        /// Hashing; the fraction (0...1) of the file read so far.
        case computing(Double)
        /// The lowercase hex SHA-256.
        case value(String)
        /// Why the checksum could not be calculated, ready to show.
        case failed(String)
        /// The document has no file on disk yet (never saved).
        case unavailable
    }

    /// What tells one file on disk from another without reading it: a file replaced by another one (a safe save,
    /// rsync) has a new identity even with the old modification date (`cp -p`, `rsync -t`), and one rewritten in
    /// place a new size or date, or, with both kept (its modification date put back), a new attribute change date,
    /// which can't be set back. Sendable: read off the main actor; `identifier` is an immutable value.
    struct FileStamp: Equatable, @unchecked Sendable {
        var modificationDate: Date?
        var size: Int?
        /// The file system's identity of the file (its inode).
        var identifier: NSObject?
        /// When the file's contents or attributes last changed (its ctime).
        var attributeModificationDate: Date?
    }

    /// Hashes the file at the URL, reporting the fraction read (from any thread).
    typealias Hasher = @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> String

    private(set) var state: State

    private var url: URL?
    private var stamp: FileStamp?
    private let hasher: Hasher
    private let stampOf: @Sendable (URL) -> FileStamp?
    /// Also cancelled when the model goes away, in case its view never got to cancel it.
    @ObservationIgnored private nonisolated(unsafe) var task: Task<Void, Never>?
    private var run = 0
    /// A running hash hasn't read its file's stamp yet: it hashes whatever file is there now.
    private var stampPending = false
    /// Bumped each time `stamp` is replaced (a reset, a hash reading its stamp): a check of the file whose stamp
    /// was read before then is out of date.
    private var stampEpoch = 0

    /// - Parameters:
    ///   - hasher: how the file is hashed; the Mac streams it directly, iOS inside a file coordination.
    ///   - stampOf: the file's current stamp; nil when it can't be read. Called off the main actor.
    init(url: URL? = nil,
         hasher: @escaping Hasher = { url, progress in try await FileDigest.sha256(of: url, progress: progress) },
         stampOf: @escaping @Sendable (URL) -> FileStamp? = ArchiveChecksumModel.currentStamp) {
        self.url = url
        self.hasher = hasher
        self.stampOf = stampOf
        self.state = url == nil ? .unavailable : .idle
    }

    deinit {
        task?.cancel()
    }

    /// The text Copy puts on the pasteboard: the hex digest; nil until there is one.
    var copyText: String? {
        if case let .value(hex) = state { hex } else { nil }
    }

    /// True while hashing.
    var isComputing: Bool {
        if case .computing = state { true } else { false }
    }

    /// Tells the model which file the document is now, and checks the one it knew. Another URL, or at the same
    /// URL a file with another stamp (identity, size, modification or attribute change date), cancels a running
    /// hash and forgets the value (back to idle, or unavailable without a URL). Call when the view appears, after
    /// each save or move, and when the document is read again (a revert). The stamp is read off the main actor.
    func update(url newURL: URL?) async {
        if newURL == url {
            // Idle, there is nothing to forget; a hash still to read its stamp reads the file there now.
            guard let newURL, state != .idle, !stampPending else { return }
            let epoch = stampEpoch
            let newStamp = await Self.stamp(of: newURL, using: stampOf)
            // Meanwhile another URL, or another hash, which reads (or has read) the file there now.
            guard newURL == url, !stampPending, epoch == stampEpoch, newStamp != stamp else { return }
        }
        cancel()
        url = newURL
        stamp = nil
        stampEpoch &+= 1
        state = newURL == nil ? .unavailable : .idle
    }

    /// Starts hashing the document's file. Does nothing unless idle or after a failure.
    func calculate() {
        switch state {
        case .idle, .failed: break
        case .computing, .value, .unavailable: return
        }
        guard let url else { state = .unavailable; return }
        stamp = nil
        stampPending = true
        run += 1
        let thisRun = run
        state = .computing(0)
        let hasher = hasher
        let stampOf = stampOf
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.progress(fraction, run: thisRun) }
        }
        task = Task { [weak self] in
            // The stamp before the read, off the main actor: `update` tells a file changed after it.
            let stamp = await Self.stamp(of: url, using: stampOf)
            guard self?.readStamp(stamp, run: thisRun) == true else { return }
            do {
                let hex = try await hasher(url, report)
                self?.finish(.value(hex), run: thisRun)
            } catch is CancellationError {
                self?.finish(.idle, run: thisRun)
            } catch {
                self?.finish(.failed(Self.message(for: error)), run: thisRun)
            }
        }
    }

    /// Stops a running hash (Cancel, the Info view going away, the document closing); back to idle.
    func cancel() {
        guard isComputing else { return }
        run += 1
        stampPending = false
        task?.cancel()
        task = nil
        state = .idle
    }

    /// The running hash (`run`) read its file's stamp; false when it no longer runs.
    private func readStamp(_ stamp: FileStamp?, run: Int) -> Bool {
        guard run == self.run, isComputing else { return false }
        self.stamp = stamp
        stampEpoch &+= 1
        stampPending = false
        return true
    }

    private func progress(_ fraction: Double, run: Int) {
        guard run == self.run, case let .computing(current) = state, fraction > current else { return }
        state = .computing(min(fraction, 1))
    }

    private func finish(_ result: State, run: Int) {
        guard run == self.run, isComputing else { return }
        task = nil
        state = result
    }

    /// `stampOf(url)` on a dispatch queue: a stat can block (a slow or network volume), and neither the main actor
    /// nor a thread of the cooperative pool should wait on it.
    private nonisolated static func stamp(of url: URL, using stampOf: @escaping @Sendable (URL) -> FileStamp?) async
        -> FileStamp? {
        await withCheckedContinuation { (continuation: CheckedContinuation<FileStamp?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: stampOf(url)) }
        }
    }

    /// The file's stamp, read from a fresh URL (a URL caches its resource values).
    nonisolated static func currentStamp(of url: URL) -> FileStamp? {
        let fresh = URL(filePath: url.path(percentEncoded: false), directoryHint: .notDirectory)
        guard let values = try? fresh.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey,
                                                               .fileResourceIdentifierKey,
                                                               .attributeModificationDateKey]) else { return nil }
        return FileStamp(modificationDate: values.contentModificationDate, size: values.fileSize,
                         identifier: values.fileResourceIdentifier as? NSObject,
                         attributeModificationDate: values.attributeModificationDate)
    }

    static func message(for error: Error) -> String {
        switch error as? FileDigest.Error {
        case .fileChanged:
            return String(localized: "The archive changed while its checksum was calculated. Try again.",
                          table: "Shared", comment: "Info, SHA-256 row: the file was modified while it was being hashed.")
        case .notRegularFile:
            return String(localized: "The checksum can only be calculated for a file.",
                          table: "Shared", comment: "Info, SHA-256 row: the archive is not a regular file.")
        case nil:
            return String(localized: "The checksum couldn’t be calculated: \(error.localizedDescription)",
                          table: "Shared", comment: "Info, SHA-256 row: reading the file failed; the argument is the system's reason.")
        }
    }

    static var unavailableText: String {
        String(localized: "Save the archive to see its checksum",
               table: "Shared", comment: "Info, SHA-256 row of an archive that was never saved.")
    }

    static var pendingEditsNote: String {
        String(localized: "The checksum is of the saved file; changes not yet saved aren’t included.",
               table: "Shared", comment: "Info, SHA-256 row help: the document has unsaved changes.")
    }
}

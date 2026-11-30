import Foundation
import KernirCore

/// The engine's `InnerArchiveExtracting`: KernirCore's capped single-entry extraction,
/// `Archive.extractEntryForPreview` (one streaming pass; past `maxBytes` written, or 4 × `maxBytes` decoded, it throws
/// `ArchiveNestingError(limit: .extractedBytes)`; on any throw nothing is left at the destination).
/// Never a password: Quick Look has no password entry, so an encrypted entry throws `.passwordRequired` and the level
/// shows the password-protected placeholder. `NestedPreviewStack` maps the errors to its states.
struct PreviewEntryExtractor: InnerArchiveExtracting {
    /// Extracts `path` of the archive at the first URL to the second URL under the byte cap.
    typealias Engine = @Sendable (_ archive: URL, _ path: String, _ destination: URL, _ maxBytes: Int64) async throws
        -> Void

    private let engine: Engine

    /// `engine` is the real engine call; tests pass their own to see where and how it runs.
    init(engine: @escaping Engine = { archive, path, destination, maxBytes in
        try await Archive.extractEntryForPreview(at: archive, path: path, to: destination, maxBytes: maxBytes)
    }) {
        self.engine = engine
    }

    /// `@concurrent`: the engine is `async` but extracts synchronously on the calling task's thread, so it must never
    /// run on the main actor, where the stack's task starts. It stays in the caller's task (not a detached one), so
    /// the stack's `back()`, `closeAll()` and deinit cancel it: the engine checks `Task.isCancelled` before each
    /// header and data block and throws `ArchiveError.cancelled`.
    @concurrent
    func extract(archive: URL, path: String, to destination: URL, maxBytes: Int64) async throws {
        try await engine(archive, path, destination, maxBytes)
    }
}

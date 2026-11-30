import Foundation
import Testing
@testable import Kernir

/// The iOS Info sheet's SHA-256 read (`CoordinatedDigest`): the file's hash, read under a file coordination
/// that a cancel stops even while it still waits for a writer.
@MainActor struct CoordinatedDigestTests {
    private func file(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoordinatedDigest-\(UUID().uuidString).bin")
        try Data(contents.utf8).write(to: url)
        return url
    }

    @Test(.timeLimit(.minutes(1))) func hashesTheFile() async throws {
        let url = try file("abc")
        defer { try? FileManager.default.removeItem(at: url) }
        let hex = try await CoordinatedDigest.sha256(of: url, progress: { _ in })
        #expect(hex == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    /// Another coordinated writer holds the file: the hash waits for it, and a cancel ends that wait now (the
    /// coordination is cancelled), not once the writer is done.
    @Test(.timeLimit(.minutes(1))) func cancelEndsTheWaitForAWriter() async throws {
        let url = try file("abc")
        defer { try? FileManager.default.removeItem(at: url) }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let (holding, held) = AsyncStream<Void>.makeStream()
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &error) { _ in
                held.yield()
                release.wait()
            }
        }
        for await _ in holding { break }

        let (coordinating, reached) = AsyncStream<Void>.makeStream()
        let hash = Task {
            try await CoordinatedDigest.sha256(of: url, progress: { _ in }, willCoordinate: { reached.yield() })
        }
        for await _ in coordinating { break }
        hash.cancel()
        // The writer still holds the file here: only the cancelled coordination can end the hash.
        let result = await hash.result
        #expect(throws: CancellationError.self) { try result.get() }
    }
}

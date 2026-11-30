import SwiftUI
import UIKit

extension ArchiveChecksumModel {
    /// A model that reads the file under a file coordination, as the iOS Info sheet needs; owned by the sheet (not
    /// the row: a lazy list drops the state of rows scrolled out of sight, and a running hash must outlive that).
    static func coordinated(url: URL?) -> ArchiveChecksumModel {
        ArchiveChecksumModel(url: url, hasher: { url, progress in
            try await CoordinatedDigest.sha256(of: url, progress: progress)
        })
    }
}

/// The SHA-256 row of the Info sheet: a Calculate button, then a progress bar with a cancel button, then the hash
/// on a line of its own under the label (long-press the row: Copy). The hash is of the file on disk, read under a
/// file coordination, so a save (`generation`) or a document read again (`documentID`) checks the file, and a
/// changed file (another identity, size, modification date or attribute change date, its ctime) makes it
/// Calculate again (`ArchiveChecksumModel.update`). Calculate waits while a save writes the file. The sheet owns
/// the model and cancels it when it goes away or its window goes to the background.
struct ChecksumRow: View {
    let checksum: ArchiveChecksumModel
    /// The document's file.
    let url: URL?
    /// The document's current `ArchiveModel`: a different one (a revert) checks the file again.
    let documentID: ObjectIdentifier
    /// Changes with each save of the archive and each move of its file.
    let generation: Int
    /// A save is writing the file.
    let isSaving: Bool
    /// The document has edits the file on disk doesn't have yet.
    let hasPendingChanges: Bool

    private struct Source: Hashable {
        let url: URL?
        let documentID: ObjectIdentifier
        let generation: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent {
                trailing
            } label: {
                VStack(alignment: .leading) {
                    Text("SHA-256", tableName: "Shared")
                    if hasPendingChanges {
                        Text(ArchiveChecksumModel.pendingEditsNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if case let .value(hex) = checksum.state {
                Text(verbatim: hex)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if let hex = checksum.copyText {
                Button {
                    UIPasteboard.general.string = hex
                } label: {
                    Label { Text("Copy SHA-256", tableName: "Shared") } icon: { Image(systemName: "doc.on.doc") }
                }
            }
        }
        .task(id: Source(url: url, documentID: documentID, generation: generation)) { await checksum.update(url: url) }
    }

    @ViewBuilder private var trailing: some View {
        switch checksum.state {
        case .unavailable:
            Text(ArchiveChecksumModel.unavailableText)
                .foregroundStyle(.secondary)
        case .idle:
            Button { checksum.calculate() } label: { Text("Calculate", tableName: "Shared") }
                .buttonStyle(.borderless)
                .disabled(isSaving)
        case let .computing(fraction):
            HStack {
                ProgressView(value: fraction)
                    .frame(width: 100)
                    .accessibilityLabel(Text("Calculating SHA-256", tableName: "Shared"))
                Button { checksum.cancel() } label: {
                    Label { Text("Cancel Calculation", tableName: "Shared") } icon: { Image(systemName: "xmark.circle.fill") }
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
        case .value:
            EmptyView()
        case let .failed(message):
            VStack(alignment: .trailing) {
                Text(verbatim: message)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
                Button { checksum.calculate() } label: { Text("Calculate", tableName: "Shared") }
                    .buttonStyle(.borderless)
                    .disabled(isSaving)
            }
        }
    }
}

/// The SHA-256 of a document's file, read under a file coordination (`.withoutChanges`: a reader that doesn't ask
/// the open document to save first) and, when the URL needs it, security-scoped access, both held until the
/// hash is done. `FileDigest` is async and a coordination block is not, so the block waits on a semaphore on a
/// dispatch thread of its own, never on the cooperative pool. Cancelling the calling task cancels the hash, or
/// the coordination itself while it still waits for a writer (`NSFileCoordinator.cancel()`); either way it
/// throws `CancellationError`.
enum CoordinatedDigest {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var coordinator: NSFileCoordinator?
        private var cancelled = false
        private var outcome: Result<String, any Error>?

        func set(_ task: Task<Void, Never>) {
            lock.lock(); self.task = task; let cancelNow = cancelled; lock.unlock()
            if cancelNow { task.cancel() }
        }
        /// Keeps the coordinator to cancel; false when already cancelled (don't coordinate at all). One
        /// cancelled between this and the coordination starting may not stop the wait for a writer, but the
        /// hash then stops as soon as it starts (`set`).
        func set(_ coordinator: NSFileCoordinator) -> Bool {
            lock.lock(); defer { lock.unlock() }
            self.coordinator = coordinator
            return !cancelled
        }
        func cancel() {
            lock.lock(); cancelled = true; let task = task; let coordinator = coordinator; lock.unlock()
            coordinator?.cancel()
            task?.cancel()
        }
        func finish(_ result: Result<String, any Error>) {
            lock.lock(); outcome = result; lock.unlock()
        }
        var result: Result<String, any Error>? {
            lock.lock(); defer { lock.unlock() }
            return outcome
        }
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
    }

    /// - Parameter willCoordinate: called on the dispatch thread right before the coordination starts (tests).
    static func sha256(of url: URL, progress: @escaping @Sendable (Double) -> Void,
                       willCoordinate: @escaping @Sendable () -> Void = {}) async throws -> String {
        let box = Box()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let coordinator = NSFileCoordinator(filePresenter: nil)
                    guard box.set(coordinator) else { return continuation.resume(throwing: CancellationError()) }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    var coordinationError: NSError?
                    var ran = false
                    willCoordinate()
                    coordinator.coordinate(readingItemAt: url, options: .withoutChanges,
                                           error: &coordinationError) { readURL in
                        ran = true
                        let done = DispatchSemaphore(value: 0)
                        // The coordination block can't be async: hash on a task of its own, wait on the semaphore.
                        box.set(Task.detached(priority: .userInitiated) {
                            do {
                                box.finish(.success(try await FileDigest.sha256(of: readURL, progress: progress)))
                            } catch {
                                box.finish(.failure(error))
                            }
                            done.signal()
                        })
                        done.wait()
                    }
                    if ran, let result = box.result {
                        continuation.resume(with: result)
                    } else if box.isCancelled {
                        // The coordination was cancelled while it waited (NSUserCancelledError).
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: coordinationError ?? CocoaError(.fileReadUnknown))
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}

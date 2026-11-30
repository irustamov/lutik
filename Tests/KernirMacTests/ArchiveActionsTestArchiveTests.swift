import Foundation
import Testing
import os
@testable import Kernir
import KernirCore

/// A reader whose `test(progress:)` returns or throws what it is given, or suspends until its task is
/// cancelled. Entries come from a `FakeReader`.
private struct TestingReader: ArchiveReading {
    enum Behavior: Sendable {
        case report(ArchiveTestReport)
        case fail(ArchiveError)
        case suspend
        /// Waits for the gate, cancelled or not (a read that doesn't stop at once), then ends cancelled.
        case hold(ReleaseGate)
    }

    let base: FakeReader
    let behavior: Behavior
    let probe: TestingReaderProbe

    init(_ behavior: Behavior, entries: [ArchiveEntry] = [], probe: TestingReaderProbe = TestingReaderProbe()) {
        base = FakeReader(entries: entries,
                          url: URL(fileURLWithPath: "/tmp/kernir-test-archive-\(UUID().uuidString).rar"))
        self.behavior = behavior
        self.probe = probe
    }

    var url: URL { base.url }
    var format: ArchiveFormat { base.format }
    var entries: [ArchiveEntry] { base.entries }
    var isEncrypted: Bool { base.isEncrypted }

    func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
        throw ArchiveError.notImplemented
    }

    func extractToTemporaryFile(_ path: String) async throws -> URL {
        throw ArchiveError.notImplemented
    }

    func test(progress: ArchiveProgressHandler?) async throws -> ArchiveTestReport {
        probe.start()
        switch behavior {
        case .report(let report):
            return report
        case .fail(let error):
            throw error
        case .suspend:
            do {
                try await Task.sleep(for: .seconds(120))
            } catch {
                probe.cancel()
                throw error
            }
            throw ArchiveError.io("unreachable")
        case .hold(let gate):
            await gate.wait()
            throw CancellationError()
        }
    }
}

/// Holds `wait()` until `release()`, which may come first.
private final class ReleaseGate: Sendable {
    private let state = OSAllocatedUnfairLock<(released: Bool, waiter: CheckedContinuation<Void, Never>?)>(
        initialState: (released: false, waiter: nil))

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let releasedAlready = state.withLock { state in
                if state.released { return true }
                state.waiter = continuation
                return false
            }
            if releasedAlready { continuation.resume() }
        }
    }

    func release() {
        let waiter = state.withLock { state in
            state.released = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }
}

private final class TestingReaderProbe: Sendable {
    private let counts = OSAllocatedUnfairLock(initialState: (started: 0, cancelled: 0))

    var started: Int { counts.withLock { $0.started } }
    var cancelled: Int { counts.withLock { $0.cancelled } }

    func start() { counts.withLock { $0.started += 1 } }
    func cancel() { counts.withLock { $0.cancelled += 1 } }
}

/// File > Test Archive on `ArchiveActions`: Remember in Keychain keeps an entered password only once the test
/// read with it, a save under the test stops it, and Select in Window under a search.
@Suite(.serialized) @MainActor
struct ArchiveActionsTestArchiveTests {
    private static let service = "com.kernir.app.tests.test-archive-password"

    private static let clean = ArchiveTestReport(checkedCount: 2, failures: [], notChecked: [],
                                                 coverage: .dataChecksums)
    private static let wrongPassword = ArchiveTestReport(
        checkedCount: 2,
        failures: [ArchiveTestFailure(path: "secret.txt", error: .wrongPassword, sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)
    private static let allWrongPassword = ArchiveTestReport(
        checkedCount: 0,
        failures: [ArchiveTestFailure(path: "secret.txt", error: .wrongPassword, sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)

    /// Polls until `condition` holds, for at most about five seconds; the caller asserts the outcome.
    private func wait(for condition: () -> Bool) async {
        for _ in 0..<1_000 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func entry(_ path: String, isDirectory: Bool = false) -> ArchiveEntry {
        ArchiveEntry(path: path, isDirectory: isDirectory, size: isDirectory ? nil : 1,
                     compressedSize: isDirectory ? nil : 1, modificationDate: nil)
    }

    /// Runs the test of `reader` with `password` entered (Remember in Keychain on), to its end, and returns
    /// what the Keychain then has for the archive.
    private func remembered(after reader: TestingReader, password: String = "pw", remember: Bool = true) async throws -> String? {
        let url = reader.url
        defer { KeychainPasswordStore.remove(for: url, service: Self.service) }
        return try await PresentedErrors.expectingNone {
            let document = try ArchiveDocument(type: "public.zip-archive")
            let actions = ArchiveActions(document: document)
            actions.runTest(reader, entered: EnteredTestPassword(password: password, remember: remember,
                                                                  keychainService: Self.service))
            #expect(document.state.progress != nil)
            await wait { !actions.hasRunningTasks }
            #expect(!actions.hasRunningTasks)
            #expect(reader.probe.started == 1)
            #expect(document.state.progress == nil)
            return KeychainPasswordStore.password(for: url, service: Self.service)
        }
    }

    // MARK: - Password

    /// A zip opens without a password: entries failing with a wrong password mean it was wrong for them, and
    /// it isn't kept, whether no entry read (asks again) or some did (the results show).
    @Test func wrongPasswordRowsKeepNothingInTheKeychain() async throws {
        #expect(try await remembered(after: TestingReader(.report(Self.allWrongPassword))) == nil)
        #expect(try await remembered(after: TestingReader(.report(Self.wrongPassword))) == nil)
    }

    @Test func aThrownPasswordErrorKeepsNothingInTheKeychain() async throws {
        #expect(try await remembered(after: TestingReader(.fail(.wrongPassword))) == nil)
        #expect(try await remembered(after: TestingReader(.fail(.passwordRequired))) == nil)
    }

    /// A test that couldn't tell (another error) keeps nothing either.
    @Test func anotherErrorKeepsNothingInTheKeychain() async throws {
        #expect(try await remembered(after: TestingReader(.fail(.io("gone")))) == nil)
    }

    @Test func aPasswordTheTestReadWithIsKept() async throws {
        #expect(try await remembered(after: TestingReader(.report(Self.clean))) == "pw")
    }

    @Test func aRightPasswordWithoutRememberIsNotKept() async throws {
        #expect(try await remembered(after: TestingReader(.report(Self.clean)), remember: false) == nil)
    }

    // MARK: - Save during the test

    /// A save puts up its own progress sheet and may replace the file: the test stops at once, and nothing
    /// shows or stays running.
    @Test func aSaveUnderTheTestCancelsIt() async throws {
        try await PresentedErrors.expectingNone {
            let probe = TestingReaderProbe()
            let reader = TestingReader(.suspend, probe: probe)
            let document = try ArchiveDocument(type: "public.zip-archive")
            let actions = ArchiveActions(document: document)
            defer { actions.cancelAll() }

            actions.runTest(reader)
            await wait { probe.started == 1 }
            #expect(probe.started == 1)

            let save = OperationProgress(title: "Saving", fraction: nil, cancel: nil)
            document.state.progress = save
            await wait { probe.cancelled == 1 && !actions.hasRunningTasks }

            #expect(probe.cancelled == 1)
            #expect(!actions.hasRunningTasks)
            #expect(document.state.progress?.id == save.id)
        }
    }

    /// Progress updates of the test's own sheet don't stop it.
    @Test func itsOwnProgressDoesNotCancelTheTest() async throws {
        try await PresentedErrors.expectingNone {
            let probe = TestingReaderProbe()
            let reader = TestingReader(.suspend, probe: probe)
            let document = try ArchiveDocument(type: "public.zip-archive")
            let actions = ArchiveActions(document: document)
            defer { actions.cancelAll() }

            actions.runTest(reader)
            await wait { probe.started == 1 }
            let id = try #require(document.state.progress?.id)
            document.state.applyProgress(0.5, for: id)
            for _ in 0..<20 { await Task.yield() }

            #expect(probe.cancelled == 0)
            #expect(actions.hasRunningTasks)
            #expect(document.state.progress?.id == id)
        }
    }

    /// After the test's own progress updates, a save still stops it: the watch re-arms on each update.
    @Test func aSaveAfterItsOwnProgressStillCancelsTheTest() async throws {
        try await PresentedErrors.expectingNone {
            let probe = TestingReaderProbe()
            let reader = TestingReader(.suspend, probe: probe)
            let document = try ArchiveDocument(type: "public.zip-archive")
            let actions = ArchiveActions(document: document)
            defer { actions.cancelAll() }

            actions.runTest(reader)
            await wait { probe.started == 1 }
            let id = try #require(document.state.progress?.id)
            document.state.applyProgress(0.5, for: id)
            for _ in 0..<20 { await Task.yield() }
            #expect(probe.cancelled == 0)

            let save = OperationProgress(title: "Saving", fraction: nil, cancel: nil)
            document.state.progress = save
            await wait { probe.cancelled == 1 && !actions.hasRunningTasks }

            #expect(probe.cancelled == 1)
            #expect(!actions.hasRunningTasks)
            #expect(document.state.progress?.id == save.id)
        }
    }

    /// A save stops the test, but its read may still be finishing after the save's sheet went: no second
    /// test starts until it ends.
    @Test func noSecondTestWhileACancelledReadFinishes() async throws {
        try await PresentedErrors.expectingNone {
            let gate = ReleaseGate()
            let probe = TestingReaderProbe()
            let reader = TestingReader(.hold(gate), probe: probe)
            let document = try ArchiveDocument(type: "public.zip-archive")
            document.fileURL = reader.url
            document.state.model = ArchiveModel(reader: reader, undoManager: nil)
            let actions = ArchiveActions(document: document)
            defer {
                gate.release()
                actions.cancelAll()
            }
            #expect(actions.canTestArchive)

            actions.testArchive()
            await wait { probe.started == 1 }
            #expect(!actions.canTestArchive)

            document.state.progress = OperationProgress(title: "Saving", fraction: nil, cancel: nil)
            await wait { actions.testTask?.isCancelled == true }
            #expect(actions.testTask?.isCancelled == true)
            document.state.progress = nil
            #expect(!actions.canTestArchive)
            actions.testArchive()
            #expect(probe.started == 1)

            gate.release()
            await wait { !actions.hasRunningTasks }
            #expect(actions.testTask == nil)
            #expect(actions.canTestArchive)
            #expect(probe.started == 1)
        }
    }

    // MARK: - Select in Window

    private func document(searching query: String = "") throws -> ArchiveDocument {
        let document = try ArchiveDocument(type: "public.zip-archive")
        let reader = FakeReader(entries: [entry("a.txt"), entry("dir", isDirectory: true),
                                          entry("dir/sub", isDirectory: true), entry("dir/sub/b.txt"),
                                          entry("other.txt")])
        document.state.model = ArchiveModel(reader: reader, undoManager: nil)
        document.state.searchText = query
        return document
    }

    /// Only the affected paths the listing still has (unsaved edits may have renamed or removed some).
    @Test func selectablePathsAreTheAffectedOnesStillListed() throws {
        let document = try document()
        let actions = ArchiveActions(document: document)
        #expect(actions.selectableTestPaths(["a.txt", "dir/sub/b.txt", "gone.txt"]) == ["a.txt", "dir/sub/b.txt"])
        #expect(actions.selectableTestPaths(["gone.txt"]).isEmpty)
    }

    @Test func selectInWindowOpensTheFoldersAbove() throws {
        let document = try document()
        let actions = ArchiveActions(document: document)
        document.state.selection = ["other.txt"]

        actions.selectTestPaths(["dir/sub/b.txt", "gone.txt"])

        #expect(document.state.selection == ["dir/sub/b.txt"])
        #expect(document.state.expanded.isSuperset(of: ["dir", "dir/sub"]))
    }

    /// Under a search, only the affected rows it shows; the search stays.
    @Test func selectInWindowUnderASearchSelectsTheRowsItShows() throws {
        let document = try document(searching: "b.txt")
        let actions = ArchiveActions(document: document)

        actions.selectTestPaths(["a.txt", "dir/sub/b.txt"])

        #expect(document.state.selection == ["dir/sub/b.txt"])
        #expect(document.state.searchText == "b.txt")
    }

    /// A search that hides every affected row clears, the folders open before it open again with those
    /// above the rows, and the rows are selected.
    @Test func selectInWindowClearsASearchThatHidesThemAll() throws {
        let document = try document(searching: "other")
        document.state.expandedBeforeSearch = ["kept"]
        let actions = ArchiveActions(document: document)

        actions.selectTestPaths(["a.txt", "dir/sub/b.txt"])

        #expect(document.state.searchText.isEmpty)
        #expect(document.state.expandedBeforeSearch == nil)
        #expect(document.state.expanded == ["kept", "dir", "dir/sub"])
        #expect(document.state.selection == ["a.txt", "dir/sub/b.txt"])
    }

    /// Clearing the search also opens the folders above a row being renamed, as the view does
    /// (`ArchiveWindowView.expansionAfterSearch`), so its field shows.
    @Test func selectInWindowClearingASearchKeepsTheRenamedRowShown() throws {
        let document = try document(searching: "other")
        document.state.expandedBeforeSearch = ["kept"]
        document.state.renamingPath = "dir/sub/b.txt"
        let actions = ArchiveActions(document: document)

        actions.selectTestPaths(["a.txt"])

        #expect(document.state.searchText.isEmpty)
        #expect(document.state.expanded == ["kept", "dir", "dir/sub"])
        #expect(document.state.selection == ["a.txt"])
    }
}

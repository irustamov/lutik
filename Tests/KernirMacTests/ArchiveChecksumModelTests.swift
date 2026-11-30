import Foundation
import Testing
@testable import Kernir

/// ArchiveChecksumModel: the state machine behind the Info views' SHA-256 row.
@MainActor
struct ArchiveChecksumModelTests {
    private let file = URL(fileURLWithPath: "/tmp/kernir-checksum-test/a.zip")
    private let other = URL(fileURLWithPath: "/tmp/kernir-checksum-test/b.zip")

    /// A hasher the test drives: it reports what it is told, and finishes or fails on command.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, any Error>?
        private var report: (@Sendable (Double) -> Void)?
        private var started: (count: Int, waiter: CheckedContinuation<Void, Never>)?
        private var _urls: [URL] = []
        var urls: [URL] { lock.lock(); defer { lock.unlock() }; return _urls }

        func hasher() -> ArchiveChecksumModel.Hasher {
            { url, progress in
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, any Error>) in
                        self.lock.lock()
                        self._urls.append(url)
                        self.continuation = c
                        self.report = progress
                        var waiter: CheckedContinuation<Void, Never>?
                        if let started = self.started, self._urls.count >= started.count {
                            waiter = started.waiter
                            self.started = nil
                        }
                        self.lock.unlock()
                        waiter?.resume()
                    }
                } onCancel: {
                    self.lock.lock(); let c = self.continuation; self.continuation = nil; self.lock.unlock()
                    c?.resume(throwing: CancellationError())
                }
            }
        }

        /// Waits until the hasher has been started `count` times in all.
        func waitUntilStarted(_ count: Int = 1) async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if _urls.count >= count { lock.unlock(); c.resume() } else { started = (count, c); lock.unlock() }
            }
        }

        func progress(_ fraction: Double) { lock.lock(); let r = report; lock.unlock(); r?(fraction) }
        func finish(_ hex: String) { lock.lock(); let c = continuation; continuation = nil; lock.unlock(); c?.resume(returning: hex) }
        func fail(_ error: any Error) { lock.lock(); let c = continuation; continuation = nil; lock.unlock(); c?.resume(throwing: error) }
    }

    /// Waits (up to a deadline, 5 s) until the model has made the main-actor hops the condition looks for.
    private func settle(timeout: Duration = .seconds(5), until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Returns once the main-actor hops already queued (as a progress report's) have run: a negative check waits
    /// on this, queued after the event it checks, instead of on a state change that must not come.
    private func drainMainActor() async {
        await Task { @MainActor in }.value
    }

    /// After an ignored late result: a new calculation (the hasher's `run`-th start) whose value must be shown.
    /// Its result comes back the way the ignored one did, after it, so once it shows the ignored one has had its say.
    private func calculateAgain(_ model: ArchiveChecksumModel, gate: Gate, run: Int, url: URL) async {
        model.calculate()
        await gate.waitUntilStarted(run)
        gate.finish("fresh")
        await settle { model.state == .value("fresh") }
        #expect(model.state == .value("fresh"))
        #expect(gate.urls.last == url)
    }

    /// A value the test changes while the model reads it.
    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Value
        init(_ value: Value) { _value = value }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return _value }
            set { lock.lock(); _value = newValue; lock.unlock() }
        }
    }

    /// A file whose modification date the test moves.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds = 1.0
        var date: Date { lock.lock(); defer { lock.unlock() }; return Date(timeIntervalSince1970: seconds) }
        func advance() { lock.lock(); seconds += 10; lock.unlock() }
    }

    private func make(url: URL?, gate: Gate, date: @escaping @Sendable (URL) -> Date? = { _ in Date(timeIntervalSince1970: 1) })
        -> ArchiveChecksumModel {
        ArchiveChecksumModel(url: url, hasher: gate.hasher(), stampOf: { url in
            date(url).map { ArchiveChecksumModel.FileStamp(modificationDate: $0, size: 3, identifier: NSNumber(value: 1)) }
        })
    }

    @Test func nilURLIsUnavailableAndCalculateDoesNothing() {
        let gate = Gate()
        let model = make(url: nil, gate: gate)
        #expect(model.state == .unavailable)
        model.calculate()
        #expect(model.state == .unavailable)
        #expect(model.copyText == nil)
    }

    @Test func savedFileStartsIdle() {
        let model = make(url: file, gate: Gate())
        #expect(model.state == .idle)
        #expect(model.copyText == nil)
    }

    @Test func calculateGoesThroughComputingToValue() async {
        let gate = Gate()
        let model = make(url: file, gate: gate)
        model.calculate()
        #expect(model.state == .computing(0))
        await gate.waitUntilStarted()
        gate.progress(0.5)
        await settle { model.state == .computing(0.5) }
        #expect(model.state == .computing(0.5))
        gate.finish("abc123")
        await settle { model.state == .value("abc123") }
        #expect(model.state == .value("abc123"))
        #expect(model.copyText == "abc123")
        #expect(gate.urls == [file])
    }

    @Test func lateProgressNeverMovesBackwards() async {
        let gate = Gate()
        let model = make(url: file, gate: gate)
        model.calculate()
        await gate.waitUntilStarted()
        gate.progress(0.6)
        await settle { model.state == .computing(0.6) }
        gate.progress(0.3)
        await drainMainActor()
        #expect(model.state == .computing(0.6))
        gate.finish("x")
        await settle { model.state == .value("x") }
    }

    @Test func cancelReturnsToIdleAndIgnoresALateResult() async {
        let gate = Gate()
        let model = make(url: file, gate: gate)
        model.calculate()
        await gate.waitUntilStarted()
        model.cancel()
        #expect(model.state == .idle)
        gate.finish("late")
        await calculateAgain(model, gate: gate, run: 2, url: file)
    }

    @Test func cancelWhenIdleOrDoneChangesNothing() async {
        let gate = Gate()
        let model = make(url: file, gate: gate)
        model.cancel()
        #expect(model.state == .idle)
        model.calculate()
        await gate.waitUntilStarted()
        gate.finish("done")
        await settle { model.state == .value("done") }
        model.cancel()
        #expect(model.state == .value("done"))
    }

    @Test func cancellationFromTheHasherEndsIdleNotFailed() async {
        let gate = Gate()
        let model = make(url: file, gate: gate)
        model.calculate()
        await gate.waitUntilStarted()
        gate.fail(CancellationError())
        await settle { model.state == .idle }
        #expect(model.state == .idle)
    }

    @Test func failureMessagesAreReadable() async {
        for (error, expected) in [
            (FileDigest.Error.fileChanged as any Error, ArchiveChecksumModel.message(for: FileDigest.Error.fileChanged)),
            (FileDigest.Error.notRegularFile, ArchiveChecksumModel.message(for: FileDigest.Error.notRegularFile)),
        ] {
            let gate = Gate()
            let model = make(url: file, gate: gate)
            model.calculate()
            await gate.waitUntilStarted()
            gate.fail(error)
            await settle { model.state == .failed(expected) }
            #expect(model.state == .failed(expected))
        }
        #expect(ArchiveChecksumModel.message(for: FileDigest.Error.fileChanged).contains("changed"))
        #expect(ArchiveChecksumModel.message(for: FileDigest.Error.notRegularFile).contains("file"))
        let io = POSIXError(.EACCES)
        #expect(ArchiveChecksumModel.message(for: io).contains(io.localizedDescription))
    }

    @Test func calculateAgainAfterFailure() async {
        let gate = Gate()
        let model = make(url: file, gate: gate)
        model.calculate()
        await gate.waitUntilStarted()
        gate.fail(POSIXError(.EIO))
        await settle { if case .failed = model.state { true } else { false } }
        guard case .failed = model.state else { Issue.record("expected failed"); return }
        model.calculate()
        #expect(model.state == .computing(0))
    }

    @Test func newURLCancelsAndResets() async {
        let gate = Gate()
        let model = make(url: file, gate: gate)
        model.calculate()
        await gate.waitUntilStarted()
        await model.update(url: other)
        #expect(model.state == .idle)
        gate.finish("stale")
        #expect(model.state == .idle)
        await calculateAgain(model, gate: gate, run: 2, url: other)
    }

    @Test func valueIsForgottenWhenTheURLChangesOrDisappears() async {
        let gate = Gate()
        let model = make(url: file, gate: gate)
        model.calculate()
        await gate.waitUntilStarted()
        gate.finish("v")
        await settle { model.state == .value("v") }
        await model.update(url: file)
        #expect(model.state == .value("v"))
        await model.update(url: other)
        #expect(model.state == .idle)
        await model.update(url: nil)
        #expect(model.state == .unavailable)
        await model.update(url: file)
        #expect(model.state == .idle)
    }

    @Test func newModificationDateResetsTheValue() async {
        let clock = Clock()
        let gate = Gate()
        let model = make(url: file, gate: gate, date: { _ in clock.date })
        model.calculate()
        await gate.waitUntilStarted()
        gate.finish("v1")
        await settle { model.state == .value("v1") }
        await model.update(url: file)
        #expect(model.state == .value("v1"))
        clock.advance()
        await model.update(url: file)
        #expect(model.state == .idle)
    }

    @Test func newModificationDateWhileHashingCancelsAndForgets() async {
        let clock = Clock()
        let gate = Gate()
        let model = make(url: file, gate: gate, date: { _ in clock.date })
        model.calculate()
        await gate.waitUntilStarted()
        clock.advance()
        await model.update(url: file)
        #expect(model.state == .idle)
        gate.finish("stale")
        #expect(model.state == .idle)
        #expect(model.copyText == nil)
        await calculateAgain(model, gate: gate, run: 2, url: file)
    }

    @Test func unchangedFileKeepsAFailureAndAUnreadableDateNeverResets() async {
        let failing = Gate()
        let failed = make(url: file, gate: failing)
        failed.calculate()
        await failing.waitUntilStarted()
        failing.fail(POSIXError(.EIO))
        await settle { if case .failed = failed.state { true } else { false } }
        guard case .failed = failed.state else { Issue.record("expected failed"); return }
        let failure = failed.state
        await failed.update(url: file)
        #expect(failed.state == failure)

        let gate = Gate()
        let model = make(url: file, gate: gate, date: { _ in nil })
        model.calculate()
        await gate.waitUntilStarted()
        gate.finish("v")
        await settle { model.state == .value("v") }
        await model.update(url: file)
        #expect(model.state == .value("v"))
    }

    /// A file replaced by another with the old modification date (`cp -p`, `rsync -t`): another size or another
    /// identity is another file.
    @Test func anotherSizeOrIdentityWithTheSameDateResets() async {
        typealias Stamp = ArchiveChecksumModel.FileStamp
        let date = Date(timeIntervalSince1970: 1)
        for replaced in [Stamp(modificationDate: date, size: 4, identifier: NSNumber(value: 1)),
                         Stamp(modificationDate: date, size: 3, identifier: NSNumber(value: 2))] {
            let current = Locked(Stamp(modificationDate: date, size: 3, identifier: NSNumber(value: 1)))
            let gate = Gate()
            let model = ArchiveChecksumModel(url: file, hasher: gate.hasher(), stampOf: { _ in current.value })
            model.calculate()
            await gate.waitUntilStarted()
            gate.finish("v")
            await settle { model.state == .value("v") }
            await model.update(url: file)
            #expect(model.state == .value("v"))
            current.value = replaced
            await model.update(url: file)
            #expect(model.state == .idle)
        }
    }

    /// The default stamp, on a real file replaced by another with the same contents' length and modification date.
    @Test func realFileReplacedWithTheSameDateResets() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kernir-checksum-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("a.bin")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try Data("abc".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let model = ArchiveChecksumModel(url: url)
        model.calculate()
        await settle { model.copyText != nil }
        #expect(model.copyText == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        await model.update(url: url)
        #expect(model.copyText != nil)
        try Data("abd".utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        await model.update(url: url)
        #expect(model.state == .idle)
    }

    /// The default stamp, on a real file rewritten in place (same identity) with the same size and its
    /// modification date put back: the attribute change date (ctime) tells it.
    @Test func realFileRewrittenInPlaceWithTheSameSizeAndDateResets() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kernir-checksum-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("a.bin")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try Data("abc".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let model = ArchiveChecksumModel(url: url)
        model.calculate()
        await settle { model.copyText != nil }
        #expect(model.copyText == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        await model.update(url: url)
        #expect(model.copyText != nil)
        let before = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data("abd".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let after = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(after[.systemFileNumber] as? Int == before)
        #expect(after[.size] as? Int == 3)
        #expect(after[.modificationDate] as? Date == date)
        await model.update(url: url)
        #expect(model.state == .idle)
    }

    /// The file's stamp (a stat, which can block on a slow volume) is read off the main actor, for Calculate and
    /// for a later check of the file.
    @Test func stampIsReadOffTheMainActor() async {
        let onMain = Locked<[Bool]>([])
        let gate = Gate()
        let model = ArchiveChecksumModel(url: file, hasher: gate.hasher(), stampOf: { _ in
            onMain.value.append(Thread.isMainThread)
            return ArchiveChecksumModel.FileStamp(modificationDate: Date(timeIntervalSince1970: 1), size: 3,
                                                  identifier: NSNumber(value: 1))
        })
        model.calculate()
        await gate.waitUntilStarted()
        gate.finish("v")
        await settle { model.state == .value("v") }
        await model.update(url: file)
        #expect(model.state == .value("v"))
        #expect(onMain.value == [false, false])
    }

    @Test func copyTextIsTheHexOnly() async {
        let gate = Gate()
        let model = make(url: file, gate: gate)
        model.calculate()
        await gate.waitUntilStarted()
        #expect(model.copyText == nil)
        gate.finish(String(repeating: "ab", count: 32))
        await settle { model.copyText != nil }
        #expect(model.copyText == String(repeating: "ab", count: 32))
    }

    @Test func realFileHashesThroughTheDefaultHasher() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kernir-checksum-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("a.bin")
        try Data("abc".utf8).write(to: url)
        let model = ArchiveChecksumModel(url: url)
        await model.update(url: url)
        model.calculate()
        await settle { model.copyText != nil }
        #expect(model.copyText == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    // MARK: - Stamps the test hands out

    /// A file stamp whose modification date is `seconds`.
    private func stamp(_ seconds: Double) -> ArchiveChecksumModel.FileStamp {
        ArchiveChecksumModel.FileStamp(modificationDate: Date(timeIntervalSince1970: seconds), size: 3,
                                       identifier: NSNumber(value: 1))
    }

    /// A `stampOf` the test drives: while held, each read (numbered from 1, on its dispatch queue) waits until the
    /// test releases it with the stamp it returns; otherwise it returns the current stamp at once.
    private final class StampGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isHeld = false
        private let current: ArchiveChecksumModel.FileStamp?
        private var reads = 0
        private var blocked: [Int: DispatchSemaphore] = [:]
        private var answers: [Int: ArchiveChecksumModel.FileStamp?] = [:]
        private var arrived: (count: Int, waiter: CheckedContinuation<Void, Never>)?

        init(_ stamp: ArchiveChecksumModel.FileStamp?) { current = stamp }

        var readCount: Int { lock.lock(); defer { lock.unlock() }; return reads }

        func read(_ url: URL) -> ArchiveChecksumModel.FileStamp? {
            lock.lock()
            reads += 1
            let index = reads
            var waiter: CheckedContinuation<Void, Never>?
            if let arrived, reads >= arrived.count {
                waiter = arrived.waiter
                self.arrived = nil
            }
            guard isHeld else {
                lock.unlock()
                waiter?.resume()
                return current
            }
            let semaphore = DispatchSemaphore(value: 0)
            blocked[index] = semaphore
            lock.unlock()
            waiter?.resume()
            semaphore.wait()
            lock.lock()
            defer { lock.unlock() }
            return answers.removeValue(forKey: index) ?? current
        }

        func hold() { lock.lock(); isHeld = true; lock.unlock() }

        /// Lets read `index` return `stamp`.
        func release(_ index: Int, returning stamp: ArchiveChecksumModel.FileStamp?) {
            lock.lock()
            answers[index] = stamp
            let semaphore = blocked.removeValue(forKey: index)
            lock.unlock()
            semaphore?.signal()
        }

        /// Reads pass again; any still waiting return the current stamp.
        func open() {
            lock.lock()
            isHeld = false
            let waiting = blocked.values
            blocked = [:]
            lock.unlock()
            waiting.forEach { $0.signal() }
        }

        /// Waits until `count` reads in all have started.
        func waitUntilRead(_ count: Int) async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if reads >= count { lock.unlock(); c.resume() } else { arrived = (count, c); lock.unlock() }
            }
        }
    }

    /// A check of the file while a hash still has to read its stamp returns at once: that hash reads the file
    /// there now, so nothing is reset and the file isn't read for the check.
    @Test(.timeLimit(.minutes(1))) func updateWhileTheStampIsPendingKeepsTheRun() async {
        let stamps = StampGate(stamp(1))
        stamps.hold()
        let gate = Gate()
        let model = ArchiveChecksumModel(url: file, hasher: gate.hasher(), stampOf: { stamps.read($0) })
        model.calculate()
        await stamps.waitUntilRead(1)
        await model.update(url: file)
        #expect(model.state == .computing(0))
        #expect(stamps.readCount == 1)
        stamps.release(1, returning: stamp(1))
        await gate.waitUntilStarted()
        gate.finish("v")
        await settle { model.state == .value("v") }
        #expect(model.state == .value("v"))
    }

    /// Another URL while a same-URL check awaits its stamp: the check, ending later with another stamp, doesn't
    /// take the model back to its old URL.
    @Test(.timeLimit(.minutes(1))) func urlChangeWhileACheckAwaitsItsStampWins() async {
        let stamps = StampGate(stamp(1))
        let gate = Gate()
        let model = ArchiveChecksumModel(url: file, hasher: gate.hasher(), stampOf: { stamps.read($0) })
        model.calculate()
        await gate.waitUntilStarted()
        gate.finish("v")
        await settle { model.state == .value("v") }
        stamps.hold()
        let checking = Task { await model.update(url: file) }
        await stamps.waitUntilRead(2)
        await model.update(url: other)
        #expect(model.state == .idle)
        stamps.release(2, returning: stamp(2))
        await checking.value
        #expect(model.state == .idle)
        stamps.open()
        await calculateAgain(model, gate: gate, run: 2, url: other)
    }

    /// A check that read its stamp before a newer hash read its own (Cancel, then Calculate) leaves that hash be:
    /// the newer stamp is the file's.
    @Test(.timeLimit(.minutes(1))) func checkOlderThanANewerRunsStampKeepsTheRun() async {
        let stamps = StampGate(stamp(1))
        let gate = Gate()
        let model = ArchiveChecksumModel(url: file, hasher: gate.hasher(), stampOf: { stamps.read($0) })
        model.calculate()
        await gate.waitUntilStarted()
        stamps.hold()
        let checking = Task { await model.update(url: file) }
        await stamps.waitUntilRead(2)
        model.cancel()
        model.calculate()
        await stamps.waitUntilRead(3)
        stamps.release(3, returning: stamp(2))
        await gate.waitUntilStarted(2)
        stamps.release(2, returning: stamp(1))
        await checking.value
        #expect(model.isComputing)
        gate.finish("w")
        await settle { model.state == .value("w") }
        #expect(model.state == .value("w"))
        stamps.open()
    }
}

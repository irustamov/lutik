import Foundation
import KernirCore
import Testing
@testable import Kernir

/// A `FakeReader` whose test returns `report`.
private struct DamagedReader: ArchiveReading {
    let base: FakeReader
    let report: ArchiveTestReport

    var url: URL { base.url }
    var volumeURLs: [URL] { base.volumeURLs }
    var format: ArchiveFormat { base.format }
    var entries: [ArchiveEntry] { base.entries }
    var isEncrypted: Bool { base.isEncrypted }
    var encryption: ArchiveEncryption { base.encryption }
    var compressionMethod: ArchiveCompressionMethod? { base.compressionMethod }
    var nameEncoding: ArchiveNameEncoding { base.nameEncoding }
    var legacyNameEncoding: String.Encoding? { base.legacyNameEncoding }
    var comment: ArchiveComment? { base.comment }

    func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
        try await base.extract(paths, to: directory, progress: progress)
    }

    func extractToTemporaryFile(_ path: String) async throws -> URL {
        try await base.extractToTemporaryFile(path)
    }

    func test(progress: ArchiveProgressHandler?) async throws -> ArchiveTestReport { report }
}

private enum Undamaged {
    static func entry(_ path: String, isDirectory: Bool = false) -> ArchiveEntry {
        ArchiveEntry(path: path, isDirectory: isDirectory, size: isDirectory ? nil : 1,
                     compressedSize: isDirectory ? nil : 1, modificationDate: nil)
    }

    /// A folder holding one damaged and one good file, plus a nested good folder (one file, one empty folder).
    static let listing = [
        entry("docs", isDirectory: true),
        entry("docs/bad.txt"),
        entry("docs/good.txt"),
        entry("docs/nested", isDirectory: true),
        entry("docs/nested/ok.txt"),
        entry("docs/nested/empty", isDirectory: true),
    ]

    static let damaged = ArchiveTestReport(
        checkedCount: 3,
        failures: [ArchiveTestFailure(path: "docs/bad.txt", error: .corrupted("ZIP bad CRC"), sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)

    static let expected: Set<String> = ["docs/good.txt", "docs/nested/ok.txt", "docs/nested/empty"]
}

/// Extract Undamaged Items… on the iOS Test Archive result: the offer, the request the folder picker answers, and
/// the extraction through Extract's own flow. In `ScreenStateTests` for its `.serialized`: `ArchiveDocument.engine`
/// is a process-wide test seam.
extension ScreenStateTests {
    private func openDamaged(_ report: ArchiveTestReport = Undamaged.damaged) async throws -> ScreenState {
        let url = try Fixture.copy("zip/deflate.zip")
        ArchiveDocument.engine = DocumentEngine(
            open: { url, _ in DamagedReader(base: FakeReader(entries: Undamaged.listing, url: url), report: report) },
            write: { _, _, _, _, _, _ in throw ArchiveError.notImplemented })
        defer { ArchiveDocument.engine = .live }
        let document = ArchiveDocument(fileURL: url, keychainService: "com.kernir.app.tests.\(UUID().uuidString)")
        #expect(await document.openOnMain())
        #expect(document.session.model != nil)
        return ScreenState(document: document)
    }

    private func undamagedDestination() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveExtractUndamagedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func undamagedContents(_ directory: URL) -> Set<String> {
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        var paths = Set<String>()
        let base = directory.resolvingSymlinksInPath().path + "/"
        while let url = enumerator?.nextObject() as? URL {
            paths.insert(String(url.resolvingSymlinksInPath().path.dropFirst(base.count)))
        }
        return paths
    }

    /// Damage offers the good files and empty folders of the tested listing; the button closes the sheet, the
    /// folder picked afterwards gets only them (never the damaged file, never a folder passed whole).
    @Test func extractUndamagedWritesOnlyTheGoodItems() async throws {
        let state = try await openDamaged()
        await state.testArchive()
        let sheet = try #require(state.archiveTest.sheet)
        #expect(sheet.undamaged == .paths(Undamaged.expected))
        #expect(sheet.tested != nil)

        #expect(state.extractUndamagedItems() == Undamaged.expected.sorted())
        #expect(state.archiveTest.sheet == nil)
        state.testSheetDidDismiss()
        #expect(state.awaitsUndamagedFolder)

        let folder = try undamagedDestination()
        defer { try? FileManager.default.removeItem(at: folder) }
        await state.extractUndamagedItems(to: folder)
        #expect(undamagedContents(folder)
                == ["docs", "docs/good.txt", "docs/nested", "docs/nested/ok.txt", "docs/nested/empty"])
        #expect(state.alert == nil)
        #expect(state.progress == nil)
        #expect(!state.awaitsUndamagedFolder)
        await state.document.closeOnMain()
    }

    /// Edits made before the test (the result's note) or while the sheet is up: disabled with the Mac's note, and
    /// the button extracts nothing.
    @Test func editsDisableExtractUndamaged() async throws {
        let state = try await openDamaged()
        let model = try #require(state.model)
        _ = try model.newFolder(in: "")
        await state.testArchive()
        #expect(state.archiveTest.sheet?.undamaged == .needsSave)
        #expect(state.archiveTest.sheet?.undamaged.note == ArchiveUndamagedExtraction.needsSaveNote)
        #expect(state.extractUndamagedItems() == nil)
        await state.document.closeOnMain()

        let other = try await openDamaged()
        await other.testArchive()
        #expect(other.archiveTest.sheet?.undamaged == .paths(Undamaged.expected))
        _ = try #require(other.model).newFolder(in: "")
        #expect(other.extractUndamagedItems() == nil)
        #expect(other.archiveTest.sheet?.undamaged == .needsSave)
        #expect(!other.awaitsUndamagedFolder)
        await other.document.closeOnMain()
    }

    /// The archive changed while the folder picker was up: nothing is written, and the alert says to test again.
    @Test func aChangeBeforeThePickExtractsNothing() async throws {
        let state = try await openDamaged()
        await state.testArchive()
        #expect(state.extractUndamagedItems() != nil)
        _ = try #require(state.model).newFolder(in: "")

        let folder = try undamagedDestination()
        defer { try? FileManager.default.removeItem(at: folder) }
        await state.extractUndamagedItems(to: folder)
        #expect(undamagedContents(folder).isEmpty)
        #expect(state.alert?.message == ArchiveUndamagedExtraction.needsSaveNote)
        await state.document.closeOnMain()
    }

    /// A retest's reader, opened with a password the user entered, isn't the model's: disabled with its note.
    @Test func aRetestWithAnEnteredPasswordIsNotExtracted() async throws {
        let state = try await openDamaged()
        let reader = try #require(state.model?.reader)
        state.showTestOutcome(ArchiveTestOutcome(result: .success(Undamaged.damaged), isCancelled: false,
                                                 archiveName: state.name, format: .zip, hasUnsavedChanges: false),
                              reader: reader)
        #expect(state.archiveTest.sheet?.undamaged == .readWithEnteredPassword)
        #expect(state.archiveTest.sheet?.undamaged.note
                == "Items read with the password you entered can’t be extracted from this window.")
        #expect(state.extractUndamagedItems() == nil)
        await state.document.closeOnMain()
    }

    /// Every entry affected (a single-stream archive's damage): no button.
    @Test func everythingDamagedHidesExtractUndamaged() async throws {
        let all = ArchiveTestReport(
            checkedCount: 0,
            failures: [ArchiveTestFailure(path: "docs/bad.txt", error: .corrupted("xz"),
                                          sameBlockPaths: Undamaged.listing.map(\.path).filter { $0 != "docs/bad.txt" })],
            notChecked: [], coverage: .dataChecksums)
        let state = try await openDamaged(all)
        await state.testArchive()
        #expect(state.archiveTest.sheet != nil)
        #expect(state.archiveTest.sheet?.undamaged == .unavailable)
        #expect(state.archiveTest.sheet?.undamaged.showsButton == false)
        await state.document.closeOnMain()
    }

    /// Save's test of the original (ScreenState+TestBeforeReplace.swift) finds damage: the save is refused and
    /// the result shows no "Extract Undamaged Items…" at all. Test Archive afterwards, with the same unsaved
    /// edits, offers it disabled with its note, as before.
    @Test func aSaveTimeTestHidesExtractUndamaged() async throws {
        let state = try await openDamaged()
        let (defaults, suite) = makeTestDefaults("KernirIOSTests.SaveTimeUndamaged")
        defer { removeTestDefaults(defaults, suite: suite) }
        TestBeforeReplaceSettings(defaults: defaults).policy = .alwaysTest
        state.testBeforeReplaceDefaults = defaults
        _ = try #require(state.model).newFolder(in: "")
        try await waitUntil { state.hasChanges }

        await state.save()
        let sheet = try #require(state.archiveTest.sheet)
        guard case .result = sheet.content else {
            Issue.record("expected the damage list, got \(sheet.content)")
            await state.document.closeOnMain()
            return
        }
        #expect(sheet.undamaged == .unavailable)
        #expect(sheet.undamaged.showsButton == false)
        #expect(sheet.undamaged.note == nil)
        #expect(state.extractUndamagedItems() == nil)
        #expect(state.hasChanges)

        state.closeTestSheet()
        state.testSheetDidDismiss()
        await state.testArchive()
        #expect(state.archiveTest.sheet?.undamaged == .needsSave)
        #expect(state.archiveTest.sheet?.undamaged.note == ArchiveUndamagedExtraction.needsSaveNote)
        await state.document.closeOnMain()
    }

    /// A save starting or the document going drops a request still waiting for its folder.
    @Test func cancellingTheTestDropsTheUndamagedRequest() async throws {
        let state = try await openDamaged()
        await state.testArchive()
        #expect(state.extractUndamagedItems() != nil)
        state.cancelArchiveTest()
        #expect(!state.awaitsUndamagedFolder)
        await state.document.closeOnMain()
    }

    // MARK: - Extract Undamaged: the request and its folder

    /// The result sheet's "Extract Undamaged Items…" tapped: the request waits for its folder.
    private func requestUndamaged(_ state: ScreenState) throws {
        try #require(state.extractUndamagedItems() == Undamaged.expected.sorted())
        state.testSheetDidDismiss()
        try #require(state.awaitsUndamagedFolder)
    }

    /// A request whose picker never came up is dropped by the next test, before its sheet: closing that sheet
    /// brings up no picker for the old paths. A result shown afterwards drops one too.
    @Test func aStaleRequestIsDroppedByTheNextTest() async throws {
        let state = try await openDamaged()
        await state.testArchive()
        try requestUndamaged(state)

        await state.testArchive()
        #expect(state.archiveTest.undamagedExtraction == nil)
        state.closeTestSheet()
        state.testSheetDidDismiss()
        #expect(!state.awaitsUndamagedFolder)

        await state.testArchive()
        try requestUndamaged(state)
        let model = try #require(state.model)
        let reader = try #require(model.reader)
        state.showTestOutcome(ArchiveTestOutcome(result: .success(Undamaged.damaged), isCancelled: false,
                                                 archiveName: state.name, format: .zip, hasUnsavedChanges: false),
                              reader: reader, tested: TestedArchiveModel(model))
        #expect(state.archiveTest.undamagedExtraction == nil)
        await state.document.closeOnMain()
    }

    /// The picker's safety net (`FolderScreen.closeUndamagedPickerLater`): a picker that went without calling back,
    /// or never came up, leaves no request behind; with the result sheet up there is none to drop.
    @Test func aPickerThatNeverCameUpDropsTheRequest() async throws {
        let state = try await openDamaged()
        await state.testArchive()
        state.undamagedPickerDidClose()
        #expect(state.archiveTest.sheet != nil)

        try requestUndamaged(state)
        state.undamagedPickerDidClose()
        #expect(!state.awaitsUndamagedFolder)
        #expect(state.archiveTest.undamagedExtraction == nil)
        await state.document.closeOnMain()
    }

    /// Cancel in the picker: nothing is waiting any more, and nothing is extracted.
    @Test func cancellingThePickerExtractsNothing() async throws {
        let state = try await openDamaged()
        await state.testArchive()
        try requestUndamaged(state)
        state.cancelUndamagedExtraction()
        #expect(!state.awaitsUndamagedFolder)
        #expect(state.alert == nil)
        await state.document.closeOnMain()
    }

    /// A tap while saving leaves the archive as tested: the button stays enabled with a note to try again, not
    /// "Save or revert…"; once the save is over the tap asks for a folder. After the pick, busy says busy too.
    @Test func busyIsNotNeedsSave() async throws {
        let state = try await openDamaged()
        let model = try #require(state.model)
        await state.testArchive()
        // The save's own hook would take the sheet down (`cancelArchiveTestForSave`): a save already under way.
        state.session.saveDidStart = nil
        state.session.saveFraction = 0.5
        #expect(state.extractUndamagedItems() == nil)
        #expect(state.archiveTest.sheet?.undamaged == .paths(Undamaged.expected))
        #expect(state.archiveTest.sheet?.undamagedBusyNote == "The archive is being saved. Try again.")
        #expect(state.undamagedExtractionRefusal(TestedArchiveModel(model)) == "The archive is being saved. Try again.")
        state.session.saveFraction = nil
        #expect(state.extractUndamagedItems() == Undamaged.expected.sorted())

        state.testSheetDidDismiss()
        let request = state.takeUndamagedExtraction()
        #expect(request != nil)
        state.session.saveFraction = 0.5
        let folder = try undamagedDestination()
        defer { try? FileManager.default.removeItem(at: folder) }
        await state.extractUndamagedItems(request, to: folder)
        #expect(undamagedContents(folder).isEmpty)
        #expect(state.alert?.message == "The archive is being saved. Try again.")
        state.session.saveFraction = nil
        await state.document.closeOnMain()
    }

    /// A save starting while the picker is up drops the request: the folder picked then gets nothing, and the
    /// alert says to test again rather than nothing at all.
    @Test func aRequestDroppedWhileThePickerWasUpSaysSo() async throws {
        let state = try await openDamaged()
        await state.testArchive()
        try requestUndamaged(state)
        state.cancelArchiveTest()
        let folder = try undamagedDestination()
        defer { try? FileManager.default.removeItem(at: folder) }
        await state.extractUndamagedItems(to: folder)
        #expect(undamagedContents(folder).isEmpty)
        #expect(state.alert?.message == ArchiveUndamagedExtraction.needsSaveNote)
        await state.document.closeOnMain()
    }

    /// The model lists none of the offered paths: the tap hides the button rather than doing nothing with it
    /// still enabled.
    @Test func noMatchingPathsHidesTheButton() async throws {
        let state = try await openDamaged()
        let model = try #require(state.model)
        let other = DamagedReader(
            base: FakeReader(entries: [Undamaged.entry("elsewhere/bad.txt"), Undamaged.entry("elsewhere/fine.txt")],
                             url: state.document.fileURL),
            report: ArchiveTestReport(
                checkedCount: 2,
                failures: [ArchiveTestFailure(path: "elsewhere/bad.txt", error: .corrupted("ZIP bad CRC"),
                                              sameBlockPaths: [])],
                notChecked: [], coverage: .dataChecksums))
        state.showTestOutcome(ArchiveTestOutcome(result: .success(other.report), isCancelled: false,
                                                 archiveName: state.name, format: .zip, hasUnsavedChanges: false),
                              reader: other, tested: TestedArchiveModel(model))
        #expect(state.archiveTest.sheet?.undamaged.isEnabled == true)
        #expect(state.extractUndamagedItems() == nil)
        #expect(state.archiveTest.sheet?.undamaged == .unavailable)
        #expect(state.archiveTest.undamagedExtraction == nil)
        await state.document.closeOnMain()
    }

    /// An edit made while a conflict question is up: once the questions are answered nothing is written, and the
    /// alert says to test again.
    @Test func aChangeDuringTheConflictQuestionsExtractsNothing() async throws {
        let state = try await openDamaged()
        state.extractionAlertSettle = .zero
        state.extractionAlertFallback = nil
        await state.testArchive()
        try requestUndamaged(state)

        let folder = try undamagedDestination()
        defer { try? FileManager.default.removeItem(at: folder) }
        let existing = folder.appendingPathComponent("docs/good.txt")
        try FileManager.default.createDirectory(at: existing.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("old".utf8).write(to: existing)
        await state.extractUndamagedItems(to: folder)
        let question = try #require(state.extractionQuestion)

        _ = try #require(state.model).newFolder(in: "")
        state.answerExtractionConflict(.replace, forAll: true, at: question.index)
        state.extractionAlertDidGo()
        await state.nextQuestion?.value
        #expect(state.extractionQuestion == nil)
        #expect(state.pendingExtraction == nil)
        #expect(state.alert?.message == ArchiveUndamagedExtraction.needsSaveNote)
        #expect(undamagedContents(folder) == ["docs", "docs/good.txt"])
        #expect(try String(contentsOf: existing, encoding: .utf8) == "old")
        await state.document.closeOnMain()
    }
}

import Foundation
import Testing
import os
@testable import Kernir
import KernirCore

/// A `FakeReader` that records the paths each `extract` call gets and, with `failAfterFirst`, writes the first
/// selected entry and then fails as a damaged entry would.
private struct RecordingReader: ArchiveReading {
    let base: FakeReader
    let failAfterFirst: Bool
    let calls = OSAllocatedUnfairLock(initialState: [[String]?]())

    init(entries: [ArchiveEntry], failAfterFirst: Bool = false) {
        base = FakeReader(entries: entries,
                          url: URL(fileURLWithPath: "/tmp/kernir-extract-undamaged-\(UUID().uuidString).zip"))
        self.failAfterFirst = failAfterFirst
    }

    var url: URL { base.url }
    var format: ArchiveFormat { base.format }
    var entries: [ArchiveEntry] { base.entries }
    var isEncrypted: Bool { base.isEncrypted }

    func extract(_ paths: [String]?, to directory: URL, progress: ArchiveProgressHandler?) async throws {
        calls.withLock { $0.append(paths) }
        guard failAfterFirst else {
            try await base.extract(paths, to: directory, progress: progress)
            return
        }
        if let first = paths?.first { try await base.extract([first], to: directory, progress: nil) }
        throw ArchiveError.corrupted("ZIP bad CRC")
    }

    func extractToTemporaryFile(_ path: String) async throws -> URL {
        try await base.extractToTemporaryFile(path)
    }
}

/// "Extract Undamaged Items…" on the Test Archive damage sheet: which paths go to Extract, from the listing of
/// the tested file, and when the button shows.
@Suite @MainActor
struct ArchiveExtractUndamagedTests {
    private static func entry(_ path: String, isDirectory: Bool = false) -> ArchiveEntry {
        ArchiveEntry(path: path, isDirectory: isDirectory, size: isDirectory ? nil : 1,
                     compressedSize: isDirectory ? nil : 1, modificationDate: nil)
    }

    /// A folder holding one damaged and one good file, plus a nested good folder (one file, one empty folder).
    private static let listing = [
        entry("docs", isDirectory: true),
        entry("docs/bad.txt"),
        entry("docs/good.txt"),
        entry("docs/nested", isDirectory: true),
        entry("docs/nested/ok.txt"),
        entry("docs/nested/empty", isDirectory: true),
    ]

    private static let damaged = ArchiveTestReport(
        checkedCount: 3,
        failures: [ArchiveTestFailure(path: "docs/bad.txt", error: .corrupted("ZIP bad CRC"), sameBlockPaths: [])],
        notChecked: [], coverage: .dataChecksums)

    private static let expected: Set<String> = ["docs/good.txt", "docs/nested/ok.txt", "docs/nested/empty"]

    private static func summary(_ report: ArchiveTestReport = damaged) -> ArchiveTestSummary {
        ArchiveTestSummary(report: report, archiveName: "x.zip", format: .zip, appName: "Lutik")
    }

    private func document(_ reader: some ArchiveReading) throws -> ArchiveDocument {
        let document = try ArchiveDocument(type: "public.zip-archive")
        document.state.model = ArchiveModel(reader: reader, undoManager: nil)
        return document
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveExtractUndamagedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func contents(_ directory: URL) -> Set<String> {
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        var paths = Set<String>()
        let base = directory.resolvingSymlinksInPath().path + "/"
        while let url = enumerator?.nextObject() as? URL {
            paths.insert(String(url.resolvingSymlinksInPath().path.dropFirst(base.count)))
        }
        return paths
    }

    // MARK: - The paths

    /// Files and empty folders only: the damaged file is left out, and neither its folder nor the nested
    /// folder is passed (Extract takes a folder with everything below it).
    @Test func thePathsAreTheGoodFilesAndEmptyFoldersOfTheTestedListing() throws {
        let reader = RecordingReader(entries: Self.listing)
        let offer = ArchiveTestOutcome.undamagedExtraction(Self.summary(), testedEntries: reader.entries,
                                                            hasUnsavedChanges: false, testedWindowsReader: true)
        #expect(offer == .paths(Self.expected))
        // ArchiveActions holds its document weakly.
        let document = try document(reader)
        let actions = ArchiveActions(document: document)
        #expect(actions.undamagedPathsToExtract(Self.expected) == Self.expected)
    }

    /// The listing is the tested file's: an entry it lacks is never offered, whatever the window lists.
    @Test func onlyTheTestedListingIsOffered() {
        let tested = Array(Self.listing.prefix(3))  // "docs", "docs/bad.txt", "docs/good.txt"
        let offer = ArchiveTestOutcome.undamagedExtraction(Self.summary(), testedEntries: tested,
                                                            hasUnsavedChanges: false, testedWindowsReader: true)
        #expect(offer == .paths(["docs/good.txt"]))
    }

    /// Never a path the window lists as a folder with anything in it, nor one it doesn't list.
    @Test func theWindowNeverGetsAFolderWithContentsOrAMissingPath() throws {
        // ArchiveActions holds its document weakly.
        let document = try document(RecordingReader(entries: Self.listing))
        let actions = ArchiveActions(document: document)
        #expect(actions.undamagedPathsToExtract(["docs", "docs/nested", "gone.txt", "docs/good.txt"])
                == ["docs/good.txt"])
        // An empty request would extract everything: none at all instead.
        #expect(actions.undamagedPathsToExtract(["docs", "gone.txt"]).isEmpty)
    }

    /// Through the window's staged extraction, the reader gets exactly the good files and the empty folder,
    /// and only they land in the destination.
    @Test func theStagedExtractionWritesOnlyTheUndamagedItems() async throws {
        let reader = RecordingReader(entries: Self.listing)
        let document = try document(reader)
        let actions = ArchiveActions(document: document)
        let paths = actions.undamagedPathsToExtract(Self.expected)
        let output = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        try await document.state.model?.extract(ArchiveActions.topmost(paths), to: output, progress: nil)

        let calls = reader.calls.withLock { $0 }
        #expect(calls.count == 1)
        #expect(Set(calls.first.flatMap { $0 } ?? []) == Self.expected)
        #expect(contents(output) == ["docs", "docs/good.txt", "docs/nested", "docs/nested/ok.txt",
                                     "docs/nested/empty"])
    }

    /// An entry failing mid-extraction leaves nothing in the destination.
    @Test func aFailureMidExtractionLeavesNoPartialOutput() async throws {
        let reader = RecordingReader(entries: Self.listing, failAfterFirst: true)
        let document = try document(reader)
        let output = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        await #expect(throws: ArchiveError.self) {
            try await document.state.model?.extract(ArchiveActions.topmost(Self.expected), to: output,
                                                    progress: nil)
        }
        #expect(contents(output).isEmpty)
    }

    // MARK: - When it shows

    /// With unsaved edits, Extract would write the edited items, not the tested file's: the button shows
    /// disabled, with a note to save.
    @Test func unsavedEditsDisableIt() {
        let offer = ArchiveTestOutcome.undamagedExtraction(Self.summary(), testedEntries: Self.listing,
                                                            hasUnsavedChanges: true, testedWindowsReader: true)
        #expect(offer == .needsSave)
        #expect(offer.showsButton)
        #expect(!offer.isEnabled)
        #expect(offer.note == "Save or revert the archive, then test it again to extract its undamaged items.")
        let ready = ArchiveTestOutcome.undamagedExtraction(Self.summary(), testedEntries: Self.listing,
                                                            hasUnsavedChanges: false, testedWindowsReader: true)
        #expect(ready.showsButton)
        #expect(ready.isEnabled)
        #expect(ready.note == nil)
    }

    /// A clean result has no button, with or without unsaved edits.
    @Test func aCleanResultHidesIt() {
        let clean = ArchiveTestReport(checkedCount: 4, failures: [], notChecked: [], coverage: .dataChecksums)
        for edited in [false, true] {
            let offer = ArchiveTestOutcome.undamagedExtraction(Self.summary(clean), testedEntries: Self.listing,
                                                                hasUnsavedChanges: edited, testedWindowsReader: true)
            #expect(offer == .unavailable)
            #expect(!offer.showsButton)
            #expect(offer.note == nil)
        }
    }

    /// No damage (only items needing a password), or nothing undamaged: no button.
    @Test func noDamageOrNothingUndamagedHidesIt() {
        let passwordOnly = ArchiveTestReport(
            checkedCount: 2,
            failures: [ArchiveTestFailure(path: "docs/bad.txt", error: .passwordRequired, sameBlockPaths: [])],
            notChecked: [], coverage: .dataChecksums)
        #expect(ArchiveTestOutcome.undamagedExtraction(Self.summary(passwordOnly), testedEntries: Self.listing,
                                                        hasUnsavedChanges: false, testedWindowsReader: true) == .unavailable)
        let allDamaged = ArchiveTestReport(
            checkedCount: 0,
            failures: [ArchiveTestFailure(path: "docs/bad.txt", error: .corrupted("CRC error"),
                                          sameBlockPaths: ["docs/good.txt"])],
            notChecked: [], coverage: .dataChecksums)
        let offer = ArchiveTestOutcome.undamagedExtraction(Self.summary(allDamaged),
                                                            testedEntries: Array(Self.listing.prefix(3)),
                                                            hasUnsavedChanges: true, testedWindowsReader: true)
        #expect(offer == .unavailable)
        #expect(!offer.showsButton)
        #expect(offer.note == nil)
    }

    /// A retest with an entered password read with a reader of its own, not the window's: Extract would read
    /// with the window's reader (its password), so the button shows disabled, with its own note.
    @Test func aRetestWithAnEnteredPasswordIsNotOffered() throws {
        let offer = ArchiveTestOutcome.undamagedExtraction(Self.summary(), testedEntries: Self.listing,
                                                            hasUnsavedChanges: false, testedWindowsReader: false)
        #expect(offer == .readWithEnteredPassword)
        #expect(offer.showsButton)
        #expect(!offer.isEnabled)
        #expect(offer.note == "Items read with the password you entered can’t be extracted from this window.")
        // Saving wouldn't help: the entered password's note wins over the unsaved one.
        #expect(ArchiveTestOutcome.undamagedExtraction(Self.summary(), testedEntries: Self.listing,
                                                        hasUnsavedChanges: true, testedWindowsReader: false)
                == .readWithEnteredPassword)
        // Through the window's offer: no tested model (the retest's reader) is that case too.
        let reader = RecordingReader(entries: Self.listing)
        let document = try document(reader)
        let actions = ArchiveActions(document: document)
        let model = try #require(document.state.model)
        #expect(actions.undamagedExtraction(Self.summary(), testedEntries: reader.entries, note: nil, tested: nil)
                == .readWithEnteredPassword)
        #expect(actions.undamagedExtraction(Self.summary(), testedEntries: reader.entries, note: nil,
                                            tested: TestedArchiveModel(model))
                == .paths(Self.expected))
    }

    /// The window's offer counts as unsaved: the outcome's note, the document's edits, or a model that changed
    /// or was replaced since the test began.
    @Test func theOfferSeesEditsAndAChangedModel() throws {
        let reader = RecordingReader(entries: Self.listing)
        let document = try document(reader)
        let actions = ArchiveActions(document: document)
        let model = try #require(document.state.model)
        let tested = TestedArchiveModel(model)
        func offer(note: String? = nil) -> ArchiveTestOutcome.UndamagedExtraction {
            actions.undamagedExtraction(Self.summary(), testedEntries: reader.entries, note: note, tested: tested)
        }
        #expect(offer() == .paths(Self.expected))
        #expect(offer(note: "Tested the saved file.") == .needsSave)
        document.updateChangeCount(.changeDone)
        #expect(offer() == .needsSave)
        document.updateChangeCount(.changeCleared)
        _ = try model.newFolder(in: "")
        #expect(offer() == .needsSave)
        document.state.model = ArchiveModel(reader: reader, undoManager: nil)
        #expect(actions.undamagedExtraction(Self.summary(), testedEntries: reader.entries, note: nil,
                                            tested: TestedArchiveModel(model)) == .needsSave)
    }

    /// A save's test that kept the original (`refusedSave`): no Extract Undamaged Items…, saved or not. Its
    /// "Save or revert…" note would contradict the result's "Not saved…" one.
    @Test func aRefusedSaveOffersNoExtraction() throws {
        let reader = RecordingReader(entries: Self.listing)
        let document = try document(reader)
        let actions = ArchiveActions(document: document)
        let tested = TestedArchiveModel(try #require(document.state.model))
        #expect(actions.undamagedExtraction(Self.summary(), testedEntries: reader.entries, note: nil, tested: tested)
                == .paths(Self.expected))
        #expect(actions.undamagedExtraction(Self.summary(), testedEntries: reader.entries,
                                            note: TestBeforeReplaceSettings.notSavedLine, tested: tested,
                                            refusedSave: true) == .unavailable)
        document.updateChangeCount(.changeDone)
        #expect(actions.undamagedExtraction(Self.summary(), testedEntries: reader.entries,
                                            note: TestBeforeReplaceSettings.notSavedUseSaveAsNote, tested: tested,
                                            refusedSave: true) == .unavailable)
    }

    // MARK: - Extracting

    /// The window's unsaved edits since the sheet came up keep it from extracting.
    @Test func editsAfterTheTestExtractNothing() throws {
        let reader = RecordingReader(entries: Self.listing)
        let document = try document(reader)
        let actions = ArchiveActions(document: document)
        let tested = TestedArchiveModel(try #require(document.state.model))
        document.updateChangeCount(.changeDone)
        #expect(!actions.canExtractUndamaged(tested))
        #expect(actions.extractUndamagedItems(Self.expected, tested: tested) == nil)
        document.updateChangeCount(.changeCleared)
        #expect(actions.canExtractUndamaged(tested))
        #expect(actions.extractUndamagedItems(Self.expected, tested: tested) == Self.expected)
    }

    /// Another model in the window (Revert to Saved, another file), or the same one changed or saved since the
    /// test, extracts nothing: Extract would write items the test never read.
    @Test func aStaleOrDifferentModelExtractsNothing() throws {
        let reader = RecordingReader(entries: Self.listing)
        let document = try document(reader)
        let actions = ArchiveActions(document: document)
        let model = try #require(document.state.model)

        let changed = TestedArchiveModel(model)
        _ = try model.newFolder(in: "")
        #expect(!document.isDocumentEdited)
        #expect(!actions.canExtractUndamaged(changed))
        #expect(actions.extractUndamagedItems(Self.expected, tested: changed) == nil)

        let saved = TestedArchiveModel(model)
        model.didSave(reader: reader)
        #expect(!actions.canExtractUndamaged(saved))
        #expect(actions.extractUndamagedItems(Self.expected, tested: saved) == nil)

        let replaced = TestedArchiveModel(model)
        #expect(actions.canExtractUndamaged(replaced))
        document.state.model = ArchiveModel(reader: reader, undoManager: nil)
        #expect(!actions.canExtractUndamaged(replaced))
        #expect(actions.extractUndamagedItems(Self.expected, tested: replaced) == nil)
    }

    /// Option-Extract (next to the archive, no folder panel) checks the condition up front: when it no longer
    /// holds, nothing starts, no folder is made beside the archive and the reader gets no calls.
    @Test func extractNextToTheArchiveChecksTheCondition() async throws {
        let reader = RecordingReader(entries: Self.listing)
        // ArchiveActions holds its document weakly.
        let document = try document(reader)
        let folder = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        document.fileURL = folder.appendingPathComponent("x.zip")
        let actions = ArchiveActions(document: document)

        actions.extract(Self.expected, nextToArchive: true, while: { false })
        await Task.yield()

        #expect(contents(folder).isEmpty)
        #expect(document.state.progress == nil)
        #expect(reader.calls.withLock { $0 }.isEmpty)
    }

    /// No path left once the window's listing is applied: nothing starts (an empty request means everything).
    @Test func anEmptyListStartsNothing() throws {
        let reader = RecordingReader(entries: Self.listing)
        let document = try document(reader)
        let actions = ArchiveActions(document: document)
        let tested = TestedArchiveModel(try #require(document.state.model))
        #expect(actions.extractUndamagedItems(["docs", "gone.txt"], tested: tested) == nil)
        #expect(actions.extractUndamagedItems([], tested: tested) == nil)
    }

    /// An NFC and an NFD spelling of one item reach Extract once, as the window spells it.
    @Test func spellingsOfOneItemAreExtractedOnce() throws {
        let nfc = "docs/caf\u{E9}.txt", nfd = "docs/cafe\u{301}.txt"
        let reader = RecordingReader(entries: [Self.entry("docs", isDirectory: true), Self.entry(nfc)])
        // ArchiveActions holds its document weakly.
        let document = try document(reader)
        let actions = ArchiveActions(document: document)
        let paths = actions.undamagedPathsToExtract([nfc, nfd])
        #expect(paths.count == 1)
        #expect(paths.first.map { Array($0.unicodeScalars) } == Array(nfc.unicodeScalars))
    }
}

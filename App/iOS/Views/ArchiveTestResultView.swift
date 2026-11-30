import SwiftUI

/// Test Archive's result when something couldn't be read: the counts, each failing item with its reason,
/// what wasn't checked and what the test could vouch for (`ArchiveTestSummary`), with Copy Report and Done.
struct ArchiveTestResultView: View {
    let summary: ArchiveTestSummary
    /// "Tested the saved file…" (`ArchiveTestOutcome.unsavedChangesNote`), or after Save's test of the original
    /// "Not saved…" (`TestBeforeReplaceSettings.notSavedUseSaveACopyNote`); nil without either.
    let note: String?
    let offersPassword: Bool
    /// Whether "Extract Undamaged Items…" shows, enabled or disabled with its note (the section's footer).
    let undamaged: ArchiveUndamagedExtraction
    /// Under the enabled button after a tap while busy (`ArchiveTestSheet.undamagedBusyNote`).
    var undamagedBusyNote: String?
    let extractUndamaged: () -> Void
    let copyReport: () -> Void
    let enterPassword: () -> Void
    let done: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(summary.title)
                        .font(.headline)
                    Text(summary.checkedLine)
                    if let line = summary.damagedLine { Text(line) }
                    if let line = summary.undecryptableLine { Text(line) }
                }
                if !summary.rows.isEmpty {
                    Section {
                        ForEach(summary.rows) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.path)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(row.reason)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                if let sameBlock = row.sameBlockNote {
                                    Text(sameBlock)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                Section {
                    if let line = summary.notCheckedLine { Text(line) }
                    Text(summary.coverageLine)
                        .foregroundStyle(.secondary)
                    if let note {
                        Text(note)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    if undamaged.showsButton {
                        Button(String(localized: "Extract Undamaged Items…",
                                      comment: "Button of the Test Archive result sheet when some items are damaged: closes it and extracts every item the test read without errors, asking where as Extract… does."),
                               action: extractUndamaged)
                            .disabled(!undamaged.isEnabled)
                    }
                    if offersPassword {
                        Button(String(localized: "Enter Password…",
                                      comment: "Button of the Test Archive result sheet when some items need a password: asks for it, then tests the archive again."),
                               action: enterPassword)
                    }
                    Button(String(localized: "Copy Report",
                                  comment: "Button of the Test Archive result sheet: copies the whole result as text."),
                           action: copyReport)
                } footer: {
                    if let note = undamaged.note ?? undamagedBusyNote { Text(note) }
                }
            }
            .navigationTitle(summary.archiveName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: done)
                }
            }
        }
    }
}

/// Test Archive's sheet on a folder level (`ScreenState.archiveTest`): the result, or the password prompt
/// (the app's `PasswordSheet`). Up once the progress sheet has gone, on the level on screen.
struct ArchiveTestSheetPresenter: ViewModifier {
    let state: ScreenState
    let isVisible: Bool
    /// Extract Undamaged Items…'s folder picker, once the result sheet has gone.
    let chooseUndamagedFolder: () -> Void

    func body(content: Content) -> some View {
        content.sheet(item: sheet, onDismiss: {
            state.testSheetDidDismiss()
            if state.awaitsUndamagedFolder { chooseUndamagedFolder() }
        }) { sheet in
            switch sheet.content {
            case .result(let summary, let note, let offersPassword):
                ArchiveTestResultView(summary: summary, note: note, offersPassword: offersPassword,
                                      undamaged: sheet.undamaged, undamagedBusyNote: sheet.undamagedBusyNote,
                                      extractUndamaged: { _ = state.extractUndamagedItems() },
                                      copyReport: { state.copyTestReport(summary) },
                                      enterPassword: { state.askForTestPassword(sheet.reader) },
                                      done: { state.closeTestSheet() })
            case .password:
                PasswordSheet(name: state.name, error: state.archiveTest.passwordError, hint: nil,
                              unlock: { await state.testWithPassword($0, remember: $1) },
                              cancel: { state.closeTestSheet() })
            }
        }
    }

    /// Swiping the result down closes it as Done does.
    private var sheet: Binding<ArchiveTestSheet?> {
        Binding(get: { isVisible && state.canShowTestSheet ? state.archiveTest.sheet : nil },
                set: { if $0 == nil, isVisible { state.closeTestSheet() } })
    }
}

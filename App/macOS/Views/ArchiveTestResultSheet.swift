import SwiftUI

/// File > Test Archive's result when something couldn't be read: the counts, each failing item with its
/// reason, what wasn't checked and what the test could vouch for (`ArchiveTestSummary`).
struct ArchiveTestResultSheet: View {
    let summary: ArchiveTestSummary
    /// "Tested the saved file…" (`ArchiveTestOutcome.unsavedChangesNote`); nil without unsaved changes.
    let note: String?
    let offersPassword: Bool
    let canSelectInWindow: Bool
    /// Whether "Extract Undamaged Items…" shows (on a row of its own), enabled or with its note.
    let undamaged: ArchiveTestOutcome.UndamagedExtraction
    let extractUndamaged: () -> Void
    let copyReport: () -> Void
    let selectInWindow: () -> Void
    let enterPassword: () -> Void
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(summary.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.checkedLine)
                if let line = summary.damagedLine { Text(line) }
                if let line = summary.undecryptableLine { Text(line) }
            }
            if !summary.rows.isEmpty {
                List(summary.rows) { row in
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
                .listStyle(.bordered)
                .frame(minHeight: 120, idealHeight: 200)
            }
            if let line = summary.notCheckedLine { Text(line) }
            Text(summary.coverageLine)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let note {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if undamaged.showsButton {
                VStack(alignment: .leading, spacing: 4) {
                    Button(String(localized: "Extract Undamaged Items…",
                                  comment: "Button of the Test Archive result sheet when some items are damaged: closes it and extracts every item the test read without errors, asking where as Extract… does."),
                           action: extractUndamaged)
                        .disabled(!undamaged.isEnabled)
                    if let note = undamaged.note {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Button(String(localized: "Copy Report",
                              comment: "Button of the Test Archive result sheet: copies the whole result as text."),
                       action: copyReport)
                if canSelectInWindow {
                    Button(String(localized: "Select in Window",
                                  comment: "Button of the Test Archive result sheet: closes it and selects the damaged or unchecked items in the archive window."),
                           action: selectInWindow)
                }
                Spacer()
                if offersPassword {
                    Button(String(localized: "Enter Password…",
                                  comment: "Button of the Test Archive result sheet when some items need a password: asks for it, then tests the archive again."),
                           action: enterPassword)
                }
                Button(String(localized: "OK", comment: "Alert button that only closes the alert."), action: done)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        // Esc closes it, as OK does, even with nothing focused (no rows).
        .background {
            Button(action: done) { EmptyView() }
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }
}

/// The password prompt for Test Archive: the app's `PasswordSheet`, showing the error `attempt` returns
/// (nil when the password opened the archive, and the sheet goes).
struct ArchiveTestPasswordSheet: View {
    let name: String
    let attempt: (_ password: String, _ remember: Bool) async -> String?
    let cancel: () -> Void

    @State private var error: String?

    /// - Parameter initialError: shown from the start: the test asks again after a wrong password.
    init(name: String, initialError: String? = nil,
         attempt: @escaping (_ password: String, _ remember: Bool) async -> String?,
         cancel: @escaping () -> Void) {
        self.name = name
        self.attempt = attempt
        self.cancel = cancel
        _error = State(initialValue: initialError)
    }

    var body: some View {
        PasswordSheet(name: name, error: error, open: { password, remember in
            error = await attempt(password, remember)
        }, cancel: cancel)
    }
}

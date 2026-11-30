import AppKit
import SwiftUI

/// The SHA-256 row of the Info popover: a Calculate button, then a progress bar with a cancel button, then a Copy
/// button with the selectable hash on a line of its own under the label. A document that was never saved says so
/// instead. The hash is of the file on disk, so a save (`generation`) or a document read again (`documentID`)
/// checks the file, and a changed file (another identity, size or modification date) makes it Calculate again
/// (`ArchiveChecksumModel.update`).
struct ChecksumRow: View {
    /// The window state of the document whose file is hashed; its file URL is read when needed (a move or rename
    /// while the popover is open changes it).
    let state: ArchiveWindowState
    /// The document's current `ArchiveModel`: a different one (a revert) checks the file again.
    let documentID: ObjectIdentifier
    /// Changes with each save of the archive.
    let generation: Int
    /// The document has edits the file on disk doesn't have yet.
    let hasPendingChanges: Bool

    /// The file on disk of the document that owns `state`; nil for one never saved.
    @MainActor static func fileURL(of state: ArchiveWindowState) -> URL? {
        NSDocumentController.shared.documents.lazy.compactMap { $0 as? ArchiveDocument }.first { $0.state === state }?.fileURL
    }

    /// Made once, the first time it is needed (`model(url:)`), not in `init`, which runs on every update of the
    /// popover; nil until then, shown as the state a new model starts in.
    @State private var checksum: ArchiveChecksumModel?

    @MainActor init(state: ArchiveWindowState, documentID: ObjectIdentifier, generation: Int, hasPendingChanges: Bool) {
        self.state = state
        self.documentID = documentID
        self.generation = generation
        self.hasPendingChanges = hasPendingChanges
    }

    /// The model, made with the file at `url` the first time.
    private func model(url: URL?) -> ArchiveChecksumModel {
        if let checksum { return checksum }
        let made = ArchiveChecksumModel(url: url)
        checksum = made
        return made
    }

    private struct Source: Hashable {
        let url: URL?
        let documentID: ObjectIdentifier
        let generation: Int
    }

    var body: some View {
        let url = Self.fileURL(of: state)
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent {
                trailing(url: url)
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
            if case let .value(hex) = checksumState(url: url) {
                Text(verbatim: hex)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
        .task(id: Source(url: url, documentID: documentID, generation: generation)) {
            await model(url: url).update(url: url)
        }
        .onDisappear { checksum?.cancel() }
    }

    /// The model's state; before it is made, the state a new one starts in.
    private func checksumState(url: URL?) -> ArchiveChecksumModel.State {
        checksum?.state ?? (url == nil ? .unavailable : .idle)
    }

    /// Checks the file, which may have moved since the popover opened, then hashes it.
    private func calculate() {
        Task {
            let url = Self.fileURL(of: state)
            let checksum = model(url: url)
            await checksum.update(url: url)
            checksum.calculate()
        }
    }

    @ViewBuilder private func trailing(url: URL?) -> some View {
        switch checksumState(url: url) {
        case .unavailable:
            Text(ArchiveChecksumModel.unavailableText)
                .foregroundStyle(.secondary)
        case .idle:
            Button { calculate() } label: { Text("Calculate", tableName: "Shared") }
        case let .computing(fraction):
            HStack {
                ProgressView(value: fraction)
                    .frame(width: 140)
                    .accessibilityLabel(Text("Calculating SHA-256", tableName: "Shared"))
                Button { checksum?.cancel() } label: {
                    Label { Text("Cancel Calculation", tableName: "Shared") } icon: { Image(systemName: "xmark.circle.fill") }
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
        case let .value(hex):
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hex, forType: .string)
            } label: {
                Label { Text("Copy SHA-256", tableName: "Shared") } icon: { Image(systemName: "doc.on.doc") }
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
        case let .failed(message):
            VStack(alignment: .trailing) {
                Text(verbatim: message)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
                Button { calculate() } label: { Text("Calculate", tableName: "Shared") }
            }
        }
    }
}

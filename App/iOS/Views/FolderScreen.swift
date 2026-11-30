import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// One folder level of an open archive. The root level shares the document view controller's
/// navigation item, so it sets no title: the document title shows the archive's name.
struct FolderScreen: View {
    @Bindable var state: ScreenState
    let path: String
    let isRoot: Bool

    /// Only the level on screen presents sheets and alerts; the levels under it in the
    /// navigation stack can't.
    @State private var isVisible = false
    /// The Files picker is up, for `importPurpose`. One picker serves both purposes: a second
    /// `.fileImporter` on the same view would not come up.
    @State private var isImporting = false
    @State private var importPurpose = ImportPurpose.add
    /// The Photos picker is up. It is presented from here, not from a `PhotosPicker` inside the Add
    /// menu: the menu dismisses itself on tap and takes that picker with it (nothing came up on iPad).
    @State private var isPickingPhotos = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    /// More > Text Encoding…'s sheet is up.
    @State private var isChoosingNameEncoding = false
    /// Compact width (iPhone) gets the short subtitle: "14 items · 415 KB", without "uncompressed".
    /// Follows horizontal size class: iPad Slide Over and narrow Split View
    /// get the short form too, and a large iPhone in landscape (regular) gets the long one.
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// More > Sort By, the same on every level.
    @AppStorage(FolderSortOrder.defaultsKey) private var sortOrder = FolderSortOrder.default
    /// The level's sorted rows, kept between body rebuilds that don't change them.
    @State private var sortedRows = SortedLevelCache()
    /// The list's rows (`ArchiveListView`), kept as `sortedRows` keeps the sorted ones.
    @State private var listRows = ArchiveListRowCache()

    init(state: ScreenState, path: String, isRoot: Bool) {
        self.state = state
        self.path = path
        self.isRoot = isRoot
    }

    /// The level with its file mover, titles, search, toolbar, sheets and first alerts; `body` adds
    /// the rest (split for the type checker).
    private var contentWithSheets: some View {
        contentWithInfo
            // Apart from `.fileImporter`: like two importers (see `isImporting`), two file pickers on one
            // view may not both come up. The Photos picker is apart too, in `contentWithInfo`.
            .fileMover(isPresented: movingCopy, file: state.movingCopy) { result in
                if case .failure(let error) = result {
                    state.copyMoveDidFinish(error: error)
                } else {
                    state.copyMoveDidFinish(moved: true)
                }
            } onCancellation: {
                state.copyMoveDidFinish()
            }
            .modifier(Titles(title: isRoot ? nil : folderName, subtitle: state.subtitle(for: path, compact: sizeClass == .compact)))
            .modifier(Search(text: $state.searchText, isPresented: searchPresented, isEnabled: state.model != nil))
            .toolbar {
                if state.model != nil { toolbar }
            }
            .onAppear {
                isVisible = true
                // A level coming on screen with Extract Here waiting on a picker that isn't up.
                closeExtractHerePickerLater()
            }
            .onDisappear {
                isVisible = false
                // Its sheet went with the level, without the binding's setter: it must not come
                // back up when the level is on screen again.
                isChoosingNameEncoding = false
                state.levelDidDisappear(path)
            }
            .sheet(isPresented: presented(state.isLocked)) {
                PasswordSheet(name: state.name, error: state.passwordError, hint: state.passwordHint,
                              offersRemember: state.offersRememberPassword,
                              unlock: { await state.unlock(password: $0, remember: $1) },
                              cancel: { state.cancelUnlock() })
            }
            // A preview or share sheet finished meanwhile waits for this sheet to go, and so do the
            // alerts (`ScreenState.canShowAlert`, `canShowReplacement`) and the conflict question
            // (`ScreenState.canShowExtractionQuestion`).
            .sheet(isPresented: presented(state.activeProgress != nil),
                   onDismiss: { state.progressSheetDidDismiss() }) {
                if let progress = state.activeProgress {
                    ProgressSheet(progress: progress)
                        .onAppear { state.progressSheetDidAppear() }
                }
            }
            // Its operation has ended: should the sheet's `onDismiss` be lost, its fallback takes the
            // sheet as gone (`ScreenState.progressSheetFallback`).
            .onChange(of: state.activeProgress == nil) { _, ended in
                if ended { state.progressDidEnd() }
            }
            // Text Encoding's choices; the archive is read again once the sheet has gone.
            .modifier(TextEncodingSheetPresenter(state: state, isPresented: choosingNameEncoding))
            // Save As Copy's options. Once the sheet has gone, a confirmed copy is written.
            .sheet(item: saveAsCopyRequest, onDismiss: {
                Task { await state.saveOptionsSheetDidDismiss() }
            }) { request in
                SaveOptionsSheet(purpose: .saveAsCopy, settings: request.settings,
                                 onCancel: { state.cancelSaveAsCopy() },
                                 onConfirm: { state.confirmSaveAsCopy($0) })
            }
            // Alerts wait for the progress sheet to go, until it has finished going away: one can't come
            // up over it, nor while it goes.
            .alert(state.presentedAlert?.title ?? "",
                   isPresented: presented(state.canShowAlert),
                   presenting: state.presentedAlert) { _ in
                Button("OK") { state.dismissAlert() }
            } message: { alert in
                Text(alert.message)
            }
            .alert(state.pendingReplacement?.title ?? "",
                   isPresented: presented(state.canShowReplacement),
                   presenting: state.pendingReplacement) { _ in
                Button("Replace", role: .destructive) { state.confirmReplacement() }
                Button("Cancel", role: .cancel) { state.cancelReplacement() }
            }
    }

    var body: some View {
        contentWithSheets
            // A nested archive's Done (or ⌘W) with unsaved edits (#6, `ScreenState.requestDone`).
            .modifier(DoneAlert(state: state, isPresented: presented(state.isDoneAlertShown)))
            // Rename, and New Folder's name: Cancel keeps the name (and a new folder, as Files does).
            .modifier(RenameAlert(state: state, isPresented: presented(state.canShowRename)))
            // Save in an archive with Mac metadata asks once whether to keep it (`MacMetadataSaveQuestion`).
            .modifier(MacMetadataQuestionAlert(state: state, isPresented: presented(state.canShowMacMetadataQuestion)))
            // Save over the original asks first whether to test it, as the setting says (Ask).
            .modifier(TestBeforeReplaceAlert(state: state, isPresented: presented(state.canShowTestBeforeReplaceQuestion)))
            // Extract into a folder that already has these names: one question per item, as Finder asks.
            // Each question is an alert of its own: an answer takes it away, and the next one comes
            // only once the alert's condition has gone false, here, and UIKit has had a moment to take
            // it down (`ScreenState.extractionAlertSettle`). Not from the binding's setter: UIKit calls
            // it while still dismissing, or not at all.
            .modifier(ExtractionConflictAlert(state: state, isPresented: Binding(
                get: { showsExtractionQuestion }, set: { _ in })))
            .onChange(of: showsExtractionQuestion) { _, shows in
                if !shows { state.extractionAlertDidGo() }
            }
            .fileImporter(isPresented: $isImporting, allowedContentTypes: importPurpose.contentTypes,
                          allowsMultipleSelection: importPurpose == .add) { result in
                imported(result, for: importPurpose)
            } onCancellation: {
                if importPurpose == .extractHere { Task { await state.extractHereFolderPicked(nil) } }
                if importPurpose == .extractUndamaged { state.cancelUndamagedExtraction() }
            }
            .onChange(of: isImporting) { _, importing in
                if !importing { closeUndamagedPickerLater() }
            }
            // Choose Folder… starts in the folder that holds the parts; Extract Here's picker for
            // the archive's folder starts there.
            .fileDialogDefaultDirectory(defaultDirectory)
            // Extract Here asks for a folder (`ScreenState.extractHereRequest`): the archive's, or
            // any after a read-only error. Its menu items and ⌥⌘E get here, and the alerts' OK and
            // Choose Another Folder… once the alert has gone.
            .modifier(ExtractHereFlow(state: state, isVisible: isVisible, isImporting: isImporting,
                                      presentPicker: presentExtractHerePicker,
                                      pickerDidClose: closeExtractHerePickerLater))
            // `ScreenState.present` holds the preview back until the progress sheet has gone.
            // It swipes through this level's files as listed, each extracted only when shown.
            .background(FilePreview(url: state.previewFolder == path ? state.previewURL : nil,
                                    makeQueue: { state.previewQueue(listing: items) },
                                    dismiss: { state.previewURL = nil },
                                    canEdit: { state.allowsEditing },
                                    saveEdit: { state.savePreviewEdit($0, edited: $1) }))
            .onChange(of: pickedPhotos) { _, items in
                guard !items.isEmpty else { return }
                pickedPhotos = []
                Task { await state.addPhotos(items, to: path) }
            }
    }

    private func imported(_ result: Result<[URL], any Error>, for purpose: ImportPurpose) {
        switch (result, purpose) {
        case (.success(let urls), .add):
            state.add(urls, to: path)
        case (.success(let urls), .extract(let paths)):
            guard let folder = urls.first else { return }
            Task { await state.extract(paths, to: folder) }
        case (.success(let urls), .extractUndamaged):
            guard let folder = urls.first else { return state.cancelUndamagedExtraction() }
            // Taken now, before `closeUndamagedPickerLater` a turn later.
            let request = state.takeUndamagedExtraction()
            Task { await state.extractUndamagedItems(request, to: folder) }
        case (.success(let urls), .grantFolder):
            guard let folder = urls.first else { return }
            Task { await state.grantFolder(folder) }
        case (.success(let urls), .extractHere):
            Task { await state.extractHereFolderPicked(urls.first) }
        case (.failure(let error), .add):
            state.alert = AlertContent(title: String(localized: "Couldn't add files"),
                                       message: error.localizedDescription)
        case (.failure(let error), .extract), (.failure(let error), .extractUndamaged):
            state.cancelUndamagedExtraction()
            state.alert = AlertContent(title: String(localized: "Couldn't extract"),
                                       message: error.localizedDescription)
        case (.failure(let error), .grantFolder):
            state.alert = AlertContent(title: String(localized: "Couldn't open the folder"),
                                       message: error.localizedDescription)
        case (.failure(let error), .extractHere):
            state.cancelExtractHere()
            state.alert = AlertContent(title: String(localized: "Couldn't extract"),
                                       message: error.localizedDescription)
        }
    }

    /// Where the Files picker opens: the parts' folder for Choose Folder…, the archive's folder for
    /// Extract Here's first pick, else where the system likes.
    private var defaultDirectory: URL? {
        switch importPurpose {
        case .grantFolder: state.volumeError?.folder
        case .extractHere: state.extractHereRequest?.step == .grant ? state.extractHereRequest?.folder : nil
        case .add, .extract, .extractUndamaged: nil
        }
    }

    /// Brings up the Files picker Extract Here's request waits on (`.grant`, `.otherFolder`), on
    /// the level on screen, unless the picker is already up.
    private func presentExtractHerePicker() {
        guard isVisible, !isImporting, state.extractHereRequest?.waitsOnPicker == true else { return }
        #if DEBUG
        // UI tests: the folder from `-KernirExtractHereGrant`, as if picked in Files, once per launch.
        if state.extractHereRequest?.step == .grant, let folder = ExtractHereTestHooks.takeGrant() {
            Task { await state.extractHereFolderPicked(folder) }
            return
        }
        #endif
        importPurpose = .extractHere
        isImporting = true
    }

    /// The safety net for a picker that never came up, or went without calling back: a turn
    /// later, so the picker's own callbacks (which hand the pick or the cancel over in a task of
    /// their own) are handled first, and only if no picker is up by then, Extract Here's request
    /// is cancelled if it still waits on one (`ScreenState.extractHerePickerDidClose`).
    /// Cancelling, not bringing the picker up again: that can't tell a picker that failed from one
    /// whose answer is still on its way, so it could come back after Cancel, or again and again.
    private func closeExtractHerePickerLater() {
        Task {
            guard !isImporting else { return }
            state.extractHerePickerDidClose()
        }
    }

    /// Asks for a destination folder, then extracts `paths` (nil: everything) into it. Nothing while
    /// Extract's conflict questions are open or another operation runs (`ScreenState.canExtract`).
    private func chooseExtractionFolder(for paths: [String]?) {
        guard state.canExtract else { return }
        #if DEBUG
        // UI tests: the folder from `-KernirExtractDestination`, as if picked in Files.
        if let folder = SceneDelegate.extractDestination {
            return imported(.success([folder]), for: .extract(paths))
        }
        #endif
        importPurpose = .extract(paths)
        isImporting = true
    }

    /// The test result sheet has gone after Extract Undamaged Items… (`ScreenState.awaitsUndamagedFolder`): asks
    /// for a destination folder as Extract does, then extracts the undamaged items into it.
    private func chooseUndamagedExtractionFolder() {
        guard state.awaitsUndamagedFolder else { return }
        guard state.canExtract, !isImporting else { return state.cancelUndamagedExtraction() }
        #if DEBUG
        // UI tests: the folder from `-KernirExtractDestination`, as if picked in Files.
        if let folder = SceneDelegate.extractDestination {
            return imported(.success([folder]), for: .extractUndamaged)
        }
        #endif
        importPurpose = .extractUndamaged
        isImporting = true
    }

    /// Extract Undamaged Items…'s safety net, as Extract Here's (`closeExtractHerePickerLater`): a turn after the
    /// picker went, a request still waiting on it is dropped (`ScreenState.undamagedPickerDidClose`), so a
    /// picker that went without calling back, or never came up, leaves nothing for a later result sheet.
    private func closeUndamagedPickerLater() {
        Task {
            guard !isImporting else { return }
            state.undamagedPickerDidClose()
        }
    }

    /// Asks for the folder that holds the other parts of a split archive.
    private func chooseGrantFolder() {
        importPurpose = .grantFolder
        isImporting = true
    }

    private func share(_ paths: [String], from anchor: ShareAnchor) {
        Task { await state.share(paths, from: anchor) }
    }

    private var folderName: String {
        state.model?.item(at: path)?.name ?? (path as NSString).lastPathComponent
    }

    private var items: [ArchiveItem] {
        guard let model = state.model else { return [] }
        return sortedRows.rows(of: model, path: path, searchText: state.searchText, order: sortOrder)
    }

    @ViewBuilder private var content: some View {
        if let model = state.model {
            let items = items
            ArchiveListView(state: state, path: path,
                            rows: listRows.rows(items, of: model, path: path, searchText: state.searchText,
                                                order: sortOrder) {
                                ArchiveListRow(item: $0, detail: state.rowDetail(for: $0),
                                               spokenDetail: state.rowSpokenDetail(for: $0))
                            },
                            isSelecting: state.isSelecting, selection: state.selection, canEdit: state.canEdit,
                            emptyState: .forLevel(rowCount: items.count, searchText: state.searchText,
                                                  canEdit: state.canEdit),
                            extractTo: { chooseExtractionFolder(for: $0) }, shareRequest: state.shareRequest)
                // Under the bars, as a List's rows scroll, but not under the keyboard: the collection
                // view doesn't inset for it, so the search's last results would sit behind it.
                .ignoresSafeArea(.container)
        } else if let volumeError = state.volumeError {
            ContentUnavailableView {
                Label(volumeError.errorDescription ?? "", systemImage: "square.stack.3d.up.slash")
            } description: {
                Text(volumeError.recoverySuggestion ?? "")
            } actions: {
                if volumeError.offersGrantAccess {
                    Button("Choose Folder…") { chooseGrantFolder() }
                        .buttonStyle(.borderedProminent)
                        .disabled(state.isGrantingFolder)
                }
                // Reopening reads every part, and may download them first: show it's working.
                if state.isGrantingFolder {
                    ProgressView()
                }
            }
        } else if case .loading = state.session.phase {
            ProgressView()
        } else {
            Color.clear
        }
    }

    /// The share sheet for `state.shareRequest`.
    @ViewBuilder private var shareSheet: some View {
        if let request = state.shareRequest {
            ShareSheet(activityItems: request.urls) { [state] in
                state.shareRequest = nil
            }
            .presentationDetents([.medium, .large])
        }
    }

    /// Shown while the share request points at `anchor`. `ScreenState.present` holds the
    /// request back until the progress sheet has gone.
    private func sharePresented(from anchor: ShareAnchor) -> Binding<Bool> {
        Binding(get: { state.shareRequest?.anchor == anchor },
                set: { if !$0, state.shareRequest?.anchor == anchor { state.shareRequest = nil } })
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        // A nested archive (#6) is full screen over its parent: Done, at its root, in place of Back.
        if isRoot && state.isNestedCopy {
            ToolbarItem(placement: .topBarLeading) {
                Button("Done") { state.requestDone() }
                    .accessibilityIdentifier("nestedDone")
            }
        }
        if state.canEdit {
            ToolbarItemGroup(placement: .bottomBar) {
                Menu("Add", systemImage: "plus") {
                    Button("Choose Files…", systemImage: "folder") {
                        importPurpose = .add
                        isImporting = true
                    }
                    Button("Photos…", systemImage: "photo.on.rectangle") {
                        isPickingPhotos = true
                    }
                    Button("New Folder", systemImage: "folder.badge.plus") {
                        state.newFolder(in: path)
                    }
                    // Into the folder on screen. The system paste control: the system hands the items over,
                    // with no paste prompt. A long press on the list's empty space has Paste too
                    // (`ArchiveEmptySpaceMenu`).
                    PasteButton(supportedContentTypes: ScreenState.pasteContentTypes) { providers in
                        nonisolated(unsafe) let given = providers
                        Task { @MainActor in state.startPaste(given, into: path) }
                    }
                    .disabled(!state.canPaste)
                }
                .disabled(!state.canAdd)
                Button("Move…", systemImage: "folder") {
                    state.beginMove(state.moveTargets())
                }
                .disabled(!state.canMoveSelection)
                Button("Delete", systemImage: "trash", role: .destructive) {
                    state.delete(state.deleteTargets())
                }
                .disabled(!state.canDeleteSelection)
            }
        }
        if #available(iOS 26.0, *) {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        }
        if state.isSelecting {
            ToolbarItem(placement: .bottomBar) {
                Button("Share", systemImage: "square.and.arrow.up") {
                    share(state.extractTargets() ?? [], from: .toolbar(path))
                }
                .disabled(state.selection.isEmpty || !state.allowsPresenting)
                .popover(isPresented: sharePresented(from: .toolbar(path))) {
                    shareSheet
                }
            }
        }
        ToolbarItem(placement: .bottomBar) {
            // The selection while selecting, else everything. A plain menu: no primary
            // action, no long press.
            Menu("Extract", systemImage: "arrow.down.doc") {
                Button("Extract Here", systemImage: "arrow.down.doc") {
                    Task { await state.extractHere(state.extractTargets()) }
                }
                .disabled(!state.canExtractHere)
                Button("Extract To…", systemImage: "folder") {
                    chooseExtractionFolder(for: state.extractTargets())
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled((state.isSelecting && state.selection.isEmpty) || !state.canExtract)
        }
        // Undo, Redo and Save are UIKit items pinned to the bar on every level (TrailingEditItems).
        ToolbarItem(placement: .secondaryAction) {
            Button(state.isSelecting ? "Done" : "Select",
                   systemImage: state.isSelecting ? "checkmark" : "checkmark.circle") {
                state.isSelecting.toggle()
            }
        }
        ToolbarItem(placement: .secondaryAction) {
            FolderSortMenu(order: $sortOrder)
        }
        ToolbarItem(placement: .secondaryAction) {
            // Text, not an icon: on iPad secondary items show inline, and the copy icon was unclear.
            Button("Save a Copy…") {
                state.beginSaveAsCopy()
            }
            .disabled(!state.canSaveAsCopy)
        }
        ToolbarItem(placement: .secondaryAction) {
            TextEncodingButton(state: state, isPresented: $isChoosingNameEncoding)
        }
        ToolbarItem(placement: .secondaryAction) {
            Button("Info", systemImage: "info.circle") {
                state.showInfo()
            }
            .disabled(!state.canShowInfo)
        }
    }

    /// The conflict question's alert is up on this level: on screen, and nothing else in the way, the
    /// progress sheet included until it has finished going away (`ScreenState.canShowExtractionQuestion`).
    /// The one place that checks `isVisible` for it, so the alert's binding takes it as it is (not
    /// through `presented`) and the `onChange` sees the level leave the screen.
    private var showsExtractionQuestion: Bool {
        isVisible && state.canShowExtractionQuestion
    }

    /// Save As Copy's options sheet, on the level on screen. Dismissal comes from the sheet's buttons.
    private var saveAsCopyRequest: Binding<SaveAsCopyRequest?> {
        Binding(get: { isVisible ? state.saveAsCopyRequest : nil }, set: { _ in })
    }

    /// `content` with the Info sheet: the archive's rows and its comment, and the Photos picker (Add >
    /// Photos…; what it picks is added in `body`). Out of `body`'s chain, which is at the type
    /// checker's limit; the Photos picker also stays apart from `.fileImporter`, as `.fileMover` does:
    /// two pickers on one view may not both come up.
    private var contentWithInfo: some View {
        content
            .sheet(isPresented: showingInfo) {
                ArchiveInfoSheet(state: state)
            }
            // Move…'s folders. Move Here's move runs once the sheet has gone, so its Replace question can come up.
            .sheet(item: moveRequest, onDismiss: { state.moveSheetDidDismiss() }) { request in
                MoveSheet(state: state, request: request)
            }
            // Test Archive's result or password sheet, once the progress sheet has gone.
            .modifier(ArchiveTestSheetPresenter(state: state, isVisible: isVisible,
                                                chooseUndamagedFolder: chooseUndamagedExtractionFolder))
            .photosPicker(isPresented: $isPickingPhotos, selection: $pickedPhotos,
                          matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
    }

    /// The Move sheet, on the level on screen. Swiping it down cancels.
    private var moveRequest: Binding<MoveRequest?> {
        Binding(get: { isVisible ? state.moveRequest : nil },
                set: { if $0 == nil, isVisible { state.cancelMove() } })
    }

    /// The Info sheet, on the level on screen. Swiping it down closes it as Done does.
    private var showingInfo: Binding<Bool> {
        Binding(get: { isVisible && state.isShowingInfo },
                set: { if !$0, isVisible { state.closeInfo() } })
    }

    /// Text Encoding's sheet, on the level on screen. Swiping it down or Cancel closes it.
    private var choosingNameEncoding: Binding<Bool> {
        Binding(get: { isVisible && isChoosingNameEncoding },
                set: { if !$0 { isChoosingNameEncoding = false } })
    }

    /// The file mover for the copy Save As Copy wrote, on the level on screen. It reports how it
    /// ended through its callbacks, so the setter does nothing.
    private var movingCopy: Binding<Bool> {
        presented(state.movingCopy != nil)
    }

    /// The search field's active state, for the level on screen only: Find (⌘F) activates the
    /// search of the level the user sees.
    private var searchPresented: Binding<Bool> {
        Binding(get: { isVisible && state.isSearchPresented },
                set: { if isVisible { state.isSearchPresented = $0 } })
    }

    /// A presentation binding for this level: shown while `condition` holds and the level is
    /// on screen. Dismissal comes from the state, so the setter does nothing.
    private func presented(_ condition: Bool) -> Binding<Bool> {
        Binding(get: { isVisible && condition }, set: { _ in })
    }
}

/// A nested archive's Done (or ⌘W) with unsaved edits (#6, `ScreenState.requestDone`): Save…,
/// Don't Save, Cancel.
private struct DoneAlert: ViewModifier {
    let state: ScreenState
    let isPresented: Binding<Bool>

    func body(content: Content) -> some View {
        content.alert(title, isPresented: isPresented) {
            Button(String(localized: "Save…",
                          comment: "Button in the alert shown by Done on an archive opened from inside another archive: saves a copy of it elsewhere (asks where), then closes it. Verb.")) {
                state.doneAlertSave()
            }
            Button(String(localized: "Don't Save",
                          comment: "Button in the alert shown by Done on an archive opened from inside another archive: closes it and drops the unsaved edits. Destructive."),
                   role: .destructive) {
                state.doneAlertDiscard()
            }
            Button("Cancel", role: .cancel) { state.doneAlertCancel() }
        } message: {
            Text("Your changes will be lost if you don't save them.",
                 comment: "Message of the alert shown by Done on an archive opened from inside another archive, when it has unsaved edits.")
        }
    }

    private var title: String {
        String(localized: "Do you want to save the changes made to “\(state.name)”?",
               comment: "Title of the alert shown by Done (or Close, ⌘W) on an archive opened from inside another archive, when it has unsaved edits. %@ = the inner archive's file name.")
    }
}

/// Rename's name alert, and New Folder's (`ScreenState.renameRequest`): a text field, Cancel and Save.
/// Save is off while the field is empty.
private struct RenameAlert: ViewModifier {
    let state: ScreenState
    let isPresented: Binding<Bool>
    /// The last request's kind: Save and Cancel clear the request before the alert has gone, and its
    /// title stays as it was meanwhile.
    @State private var wasNewFolder = false

    private var isNewFolder: Bool { state.renameRequest?.isNewFolder ?? wasNewFolder }

    func body(content: Content) -> some View {
        content.alert(isNewFolder ? String(localized: "New Folder") : String(localized: "Rename"),
                      isPresented: isPresented, presenting: state.renameRequest) { _ in
            TextField("Name", text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) { state.cancelRename() }
            Button("Save") { state.commitRename(text.wrappedValue) }
                .disabled(state.renameCheck(text.wrappedValue) == .invalid(.empty))
        }
        .onChange(of: state.renameRequest?.isNewFolder) { _, kind in
            if let kind { wasNewFolder = kind }
        }
    }

    private var text: Binding<String> {
        Binding(get: { state.renameRequest?.text ?? "" }, set: { state.renameRequest?.text = $0 })
    }
}

/// The question Extract asks for each item already in the picked folder: Keep Both /
/// Replace, "for All" while 2+ remain, Stop.
private struct ExtractionConflictAlert: ViewModifier {
    let state: ScreenState
    let isPresented: Binding<Bool>

    func body(content: Content) -> some View {
        content.alert(state.extractionQuestion?.title ?? "", isPresented: isPresented,
                      presenting: state.extractionQuestion) { question in
            // Each answer names the question it answers, so it can never land on the next one.
            Button("Keep Both") { state.answerExtractionConflict(.keepBoth, at: question.index) }
            Button("Replace", role: .destructive) { state.answerExtractionConflict(.replace, at: question.index) }
            if question.offersApplyToAll {
                Button("Keep Both for All") {
                    state.answerExtractionConflict(.keepBoth, forAll: true, at: question.index)
                }
                Button("Replace for All", role: .destructive) {
                    state.answerExtractionConflict(.replace, forAll: true, at: question.index)
                }
            }
            Button("Stop", role: .cancel) { state.stopExtraction() }
        } message: { question in
            Text(question.message)
        }
    }
}

/// Extract Here's picker and alerts on a level: the picker comes up when the request steps to it
/// (`presentPicker`), and a request still waiting on it when it goes is cancelled (`pickerDidClose`).
/// The alert works as the conflict alert: it waits for the progress sheet to have gone and for any
/// other alert or question (`ScreenState.canShowExtractHereAlert`); a button answers (Cancel clears
/// the request), and once the alert's condition has gone false, here, and UIKit has had a moment to
/// take it down, the answer moves on to its picker (`ScreenState.extractHereAlertDidGo`). Not from
/// the binding's setter: UIKit calls it while still dismissing, or not at all.
private struct ExtractHereFlow: ViewModifier {
    let state: ScreenState
    let isVisible: Bool
    let isImporting: Bool
    let presentPicker: () -> Void
    let pickerDidClose: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: state.extractHereRequest?.step) { _, _ in
                presentPicker()
            }
            .onChange(of: isImporting) { _, importing in
                if !importing { pickerDidClose() }
            }
            .modifier(ExtractHereAlert(state: state, isPresented: Binding(
                get: { showsAlert }, set: { _ in })))
            .onChange(of: showsAlert) { _, shows in
                if !shows { state.extractHereAlertDidGo() }
            }
    }

    /// The alert is up on this level: on screen, and nothing else in the way.
    private var showsAlert: Bool {
        isVisible && state.canShowExtractHereAlert
    }
}

/// Extract Here's questions (`ScreenState.extractHereAlert`): a pick that doesn't hold the
/// archive (OK asks again), or a read-only volume (Choose Another Folder… or Cancel). The picker an
/// answer leads to comes once the alert has gone (`ExtractHereFlow`'s `onChange`).
private struct ExtractHereAlert: ViewModifier {
    let state: ScreenState
    let isPresented: Binding<Bool>

    func body(content: Content) -> some View {
        content.alert(state.extractHereAlert?.title ?? "", isPresented: isPresented,
                      presenting: state.extractHereAlert) { _ in
            if state.extractHereRequest?.step == .readOnly {
                Button("Choose Another Folder…") { state.chooseAnotherFolderForExtractHere() }
            } else {
                Button("OK") { state.pickAgainForExtractHere() }
            }
            Button("Cancel", role: .cancel) { state.cancelExtractHere() }
        } message: { alert in
            Text(alert.message)
        }
    }
}

/// The question an explicit Save asks in an archive with `__MACOSX` or `._*` entries: Keep or Remove saves and
/// remembers the answer for the whole archive, Cancel saves nothing. Keep is the preferred action because it loses
/// nothing.
private struct MacMetadataQuestionAlert: ViewModifier {
    let state: ScreenState
    let isPresented: Binding<Bool>

    func body(content: Content) -> some View {
        content.alert(String(localized: "“\(state.name)” contains Mac metadata",
                             comment: "Title of the alert shown before saving an archive that contains Mac metadata (__MACOSX folders and ._ files); the buttons Keep, Remove and Cancel follow. %@ = the archive's name."),
                      isPresented: isPresented) {
            Button {
                if state.takeMacMetadataAnswer(remove: false) { Task { _ = await state.commitSave() } }
            } label: {
                Text("Keep", comment: "Button in the “… contains Mac metadata” alert: saves the archive and keeps the Mac metadata (__MACOSX folders and ._ files) in it. Verb; the default button.")
            }
            .keyboardShortcut(.defaultAction)
            // SwiftUI alert actions may drop these; the UI tests find the buttons by label.
            .accessibilityIdentifier("macMetadataKeep")
            Button(role: .destructive) {
                if state.takeMacMetadataAnswer(remove: true) { Task { _ = await state.commitSave() } }
            } label: {
                Text("Remove", comment: "Button in the “… contains Mac metadata” alert: saves the archive without the Mac metadata (__MACOSX folders, ._ files and .DS_Store files); removed files can’t be restored. Verb; destructive button.")
            }
            .accessibilityIdentifier("macMetadataRemove")
            Button("Cancel", role: .cancel) { state.cancelMacMetadataQuestion() }
                .accessibilityIdentifier("macMetadataCancel")
        } message: {
            Text("""
                Finder adds __MACOSX folders and ._ files to archives made on a Mac. Other apps don’t need \
                them. Remove them, along with any .DS_Store files, when saving? Removed files can’t be \
                restored. Lutik remembers your choice for this archive.
                """, comment: "__MACOSX, ._ and .DS_Store are file names; don't translate.")
        }
    }
}

/// The question Save asks before writing over the original when the setting is Ask: Test and Save, Save Without
/// Testing, or Always Test (an iOS alert has no "Don't ask again" box; the Save options sheet changes it back).
private struct TestBeforeReplaceAlert: ViewModifier {
    let state: ScreenState
    let isPresented: Binding<Bool>

    func body(content: Content) -> some View {
        content.alert(String(localized: "Test “\(state.name)” before replacing it?",
                             comment: "Alert before a save replaces the original archive. %@ = the archive's name."),
                      isPresented: isPresented) {
            Button {
                answer(.test)
            } label: {
                Text("Test and Save", comment: "Alert before a save replaces the original archive: the default button. Tests the original, then saves if it has no damage.")
            }
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("testBeforeReplaceTest")
            Button {
                answer(.saveWithoutTesting)
            } label: {
                Text("Save Without Testing", comment: "Alert before a save replaces the original archive: saves at once.")
            }
            .accessibilityIdentifier("testBeforeReplaceSave")
            Button {
                answer(.alwaysTest)
            } label: {
                Text("Always Test", comment: "Alert before a save replaces the original archive: tests the original now and before every later save, then saves if it has no damage. Also a choice of the “Before replacing an archive” picker.")
            }
            .accessibilityIdentifier("testBeforeReplaceAlways")
            Button("Cancel", role: .cancel) { state.cancelTestBeforeReplaceQuestion() }
                .accessibilityIdentifier("testBeforeReplaceCancel")
        } message: {
            Text("Saving writes the archive again; items in a damaged original that can’t be read would be lost.",
                 comment: "Alert before a save replaces the original archive: why to test it first.")
        }
    }

    /// Taken in the button's action, as the Mac metadata answer is, so the alert can't show again first.
    private func answer(_ answer: ScreenState.TestBeforeReplaceAnswer) {
        guard let testing = state.takeTestBeforeReplaceAnswer(answer) else { return }
        Task { await state.saveAfterTestBeforeReplaceAnswer(testing: testing) }
    }
}

/// What the Files picker is choosing.
private enum ImportPurpose: Equatable {
    /// Files and folders to add.
    case add
    /// The folder to extract these paths (nil: everything) into.
    case extract([String]?)
    /// The folder for Extract Undamaged Items… (`ScreenState.archiveTest.undamagedExtraction`).
    case extractUndamaged
    /// The folder that holds the other parts of a split archive.
    case grantFolder
    /// Extract Here's folder: the archive's (kept as a grant), or any after a read-only error.
    case extractHere

    var contentTypes: [UTType] {
        self == .add ? [.item, .folder] : [.folder]
    }
}

/// Search only once the archive is listed, not over a password prompt or an error.
/// On an iPad at compact width (Split View, Slide Over) the field stays under the bar on every
/// level: the automatic drawer hides it on a pushed level until the list is pulled down, while
/// iPhone shows it on every level (iOS 26, in the bottom bar). Elsewhere the system places it.
/// One `.searchable` call with a computed placement, at the root and on pushed levels, so a
/// window crossing compact/regular keeps the level (scroll position, popovers, file mover)
/// instead of building it again. iOS 26 only: that is where this was seen and verified.
/// `CompactWidthUITests.testCompactExtractPicker` guards Extract's Files picker at the root.
private struct Search: ViewModifier {
    @Binding var text: String
    @Binding var isPresented: Bool
    let isEnabled: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var keepsFieldOnScreen: Bool {
        guard #available(iOS 26.0, *) else { return false }
        return UIDevice.current.userInterfaceIdiom == .pad && sizeClass == .compact
    }

    func body(content: Content) -> some View {
        if isEnabled {
            content.searchable(text: $text, isPresented: $isPresented,
                               placement: keepsFieldOnScreen ? .navigationBarDrawer(displayMode: .always) : .automatic)
        } else {
            content
        }
    }
}

/// Title for pushed levels, subtitle (iOS 26) for every level.
private struct Titles: ViewModifier {
    let title: String?
    let subtitle: String

    func body(content: Content) -> some View {
        let titled = Group {
            if let title {
                content.navigationTitle(title)
            } else {
                content
            }
        }
        if #available(iOS 26.0, *) {
            titled.navigationSubtitle(subtitle)
        } else {
            titled
        }
    }
}

import AppIntents
import Foundation

/// One entry of an archive as a Shortcuts value (List Archive Contents' output), so a shortcut can
/// filter by Path, Name, Is Folder, Size, Date Modified or Encrypted. Its text form is the path.
///
/// The items only exist for the run that listed them: nothing stores them and an id (position and
/// path) means nothing without its archive. `TransientAppEntity` says exactly that, but it is macOS 15 /
/// iOS 18; on the macOS 14 / iOS 17 floor this is a plain `AppEntity` whose query resolves no ids.
/// Shortcuts keeps a returned entity's properties in the shortcut's variables, so later actions
/// (If, Filter, Get Details) read them without asking the query.
struct ArchiveItemEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: LocalizedStringResource("Archive Item", table: "Intents"))
    }

    static var defaultQuery: ArchiveItemQuery { ArchiveItemQuery() }

    /// "<index>:<path>": the entry's position in the listing, then its path in the archive. The
    /// position keeps two entries with one path (an archive may hold both) apart. Unique only within
    /// one listing, and the query is empty, so no intent may take an `ArchiveItemEntity` as a parameter.
    let id: String

    @Property(title: LocalizedStringResource("Path", table: "Intents"))
    var path: String

    @Property(title: LocalizedStringResource("Name", table: "Intents"))
    var name: String

    @Property(title: LocalizedStringResource("Is Folder", table: "Intents"))
    var isFolder: Bool

    /// Uncompressed size in bytes; none for folders and when the archive doesn't say.
    @Property(title: LocalizedStringResource("Size", table: "Intents"))
    var size: Int?

    @Property(title: LocalizedStringResource("Date Modified", table: "Intents"))
    var modified: Date?

    @Property(title: LocalizedStringResource("Encrypted", table: "Intents"))
    var isEncrypted: Bool

    /// `item` at `index` in its listing (List Archive Contents' order).
    init(item: ShortcutArchiveItem, index: Int) {
        id = "\(index):\(item.path)"
        path = item.path
        name = item.name
        isFolder = item.isFolder
        size = item.size.map { Int(clamping: $0) }
        modified = item.modified
        isEncrypted = item.isEncrypted
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: LocalizedStringResource("\(path)", table: "Intents"))
    }
}

/// `ArchiveItemEntity`'s query: items are never stored, so no id resolves (see the entity).
struct ArchiveItemQuery: EntityQuery {
    func entities(for identifiers: [ArchiveItemEntity.ID]) async throws -> [ArchiveItemEntity] { [] }
}

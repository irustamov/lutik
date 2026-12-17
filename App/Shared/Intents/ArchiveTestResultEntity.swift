import AppIntents
import Foundation

/// Test Archive's output as a Shortcuts value: a shortcut can branch on Is Intact and show or save
/// the Report. Its text form is the headline ("No problems found in “x.zip”", "“x.zip” is damaged").
///
/// A result only exists for the run that made it: nothing stores it and its id (a fresh UUID)
/// means nothing later. As with `ArchiveItemEntity`, `TransientAppEntity` is macOS 15 / iOS 18, so on
/// the macOS 14 / iOS 17 floor this is a plain `AppEntity` whose query resolves no ids, and no
/// intent may take an `ArchiveTestResultEntity` as a parameter. Shortcuts keeps a returned
/// entity's properties in the shortcut's variables, so later actions read them without the query.
struct ArchiveTestResultEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: LocalizedStringResource("Archive Test Result", table: "Intents"))
    }

    static var defaultQuery: ArchiveTestResultQuery { ArchiveTestResultQuery() }

    /// A fresh UUID per result: the query is empty (see the type).
    let id: String

    @Property(title: LocalizedStringResource("Is Intact", table: "Intents"))
    var isIntact: Bool

    /// The app's Copy Report text: the headline, the counts, each damaged path with its reason.
    @Property(title: LocalizedStringResource("Report", table: "Intents"))
    var report: String

    /// The report's first line, the text form.
    let headline: String

    init(result: ShortcutTestResult) {
        id = UUID().uuidString
        headline = result.headline
        isIntact = result.isIntact
        report = result.report
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: LocalizedStringResource("\(headline)", table: "Intents"))
    }
}

/// `ArchiveTestResultEntity`'s query: results are never stored, so no id resolves (see the entity).
struct ArchiveTestResultQuery: EntityQuery {
    func entities(for identifiers: [ArchiveTestResultEntity.ID]) async throws -> [ArchiveTestResultEntity] { [] }
}

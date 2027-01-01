import AppIntents
import WidgetKit

/// A chat you can pick while setting up a widget.
struct Pick: AppEntity {
    var id: String
    var name: String
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Chat"
    static var defaultQuery = Picks()
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct Picks: EntityStringQuery {
    private var all: [Pick] { Glance.load().items.map { Pick(id: $0.id, name: $0.name) } }
    func entities(for ids: [String]) async throws -> [Pick] {
        let l = all
        return ids.map { i in l.first { $0.id == i } ?? Pick(id: i, name: "Chat") }
    }
    func entities(matching s: String) async throws -> [Pick] { all.filter { $0.name.localizedCaseInsensitiveContains(s) } }
    func suggestedEntities() async throws -> [Pick] { all }
}

@available(iOS 17.0, *)
struct ChoosePeople: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "People"
    static var description = IntentDescription("Pick who is one tap away.")
    @Parameter(title: "People", size: [.systemSmall: 2, .systemMedium: 4, .systemLarge: 8]) var people: [Pick]?
}

@available(iOS 17.0, *)
struct ChoosePerson: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "One person"
    static var description = IntentDescription("Pick a person or group.")
    @Parameter(title: "Chat") var person: Pick?
}

enum Show: String, AppEnum {
    case recent, unread, pinned
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Chats"
    static var caseDisplayRepresentations: [Show: DisplayRepresentation] = [.recent: "Recent", .unread: "Unread", .pinned: "Pinned"]
}
@available(iOS 17.0, *)
struct ChooseChats: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Chats"
    static var description = IntentDescription("Pick which chats to list.")
    @Parameter(title: "Show", default: .recent) var show: Show
}

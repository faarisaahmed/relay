import AppIntents
import SwiftUI
import WidgetKit

@main
struct RelayWidgets: WidgetBundle {
    var body: some Widget { PeopleWidget(); PersonWidget(); ChatsWidget(); UnreadWidget(); ShortcutsWidget() }
}

// MARK: when they change

struct Moment<C>: TimelineEntry { var date = Date(); var glance: Glance; var choice: C; var old = false }

/// The app asks for a new picture whenever something changes. An hour without
/// news, the time of the last news shows.
func moments<C>(_ c: C) -> Timeline<Moment<C>> {
    let g = Glance.load(), now = Date(), stale = g.at.addingTimeInterval(3600)
    var l = [Moment(date: now, glance: g, choice: c, old: stale <= now && !g.items.isEmpty)]
    if stale > now { l.append(Moment(date: stale, glance: g, choice: c, old: true)) }
    return Timeline(entries: l, policy: .never)
}

struct Chosen<I: WidgetConfigurationIntent>: AppIntentTimelineProvider {
    func placeholder(in c: Context) -> Moment<I> { Moment(glance: .sample, choice: I()) }
    func snapshot(for i: I, in c: Context) async -> Moment<I> { let g = Glance.load(); return Moment(glance: g.items.isEmpty ? .sample : g, choice: i) }
    func timeline(for i: I, in c: Context) async -> Timeline<Moment<I>> { moments(i) }
}
struct Fixed: TimelineProvider {
    func placeholder(in c: Context) -> Moment<Int> { Moment(glance: .sample, choice: 0) }
    func getSnapshot(in c: Context, completion done: @escaping (Moment<Int>) -> Void) { let g = Glance.load(); done(Moment(glance: g.items.isEmpty ? .sample : g, choice: 0)) }
    func getTimeline(in c: Context, completion done: @escaping (Timeline<Moment<Int>>) -> Void) { done(moments(0)) }
}

extension Glance {
    /// Made-up people, for the gallery before there is anything to show.
    static let sample: Glance = {
        let p: [(String, Int, UInt32, UInt32)] = [("Alex", 2, 0x2962B8, 0x8DB4F5), ("Mum", 0, 0xA8327A, 0xEE93C8), ("Sam", 1, 0x2E7D32, 0x83CF87), ("Book club", 0, 0x8A5A00, 0xE3B457), ("Noor", 0, 0x6A48B8, 0xB9A2F2), ("Leo", 0, 0x00707A, 0x5CC8D3), ("Work", 3, 0xB2452F, 0xF0937F), ("Ana", 0, 0x5B6B00, 0xBFD062)]
        return Glance(items: p.enumerated().map { i, x in Item(id: "sample\(i)", name: x.0, unread: x.1, at: Date().addingTimeInterval(Double(-i) * 2400), tint: [x.2, x.3]) }, at: Date())
    }()

    func pick(_ l: [Pick]?, _ n: Int) -> [Item] {
        guard let l, !l.isEmpty else { return Array((items.filter { $0.pinned && !$0.group } + items.filter { !$0.pinned && !$0.group }).prefix(n)) }
        return l.prefix(n).map { p in items.first { $0.id == p.id } ?? Item(id: p.id, name: p.name) }
    }
}

// MARK: parts

extension Color {
    init(_ v: UInt32) { self.init(.sRGB, red: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255) }
}

struct Target<L: View>: View {
    let to: Glance.Place
    @ViewBuilder let label: L
    @Environment(\.widgetFamily) private var family
    var body: some View {
        if family == .systemSmall { Button(intent: OpenPlace(to)) { label.contentShape(Rectangle()) }.buttonStyle(.plain) } else { Link(destination: to.url) { label.contentShape(Rectangle()) } }
    }
}

struct Face: View {
    let item: Glance.Item
    let size: CGFloat
    let glance: Glance
    var badge = true
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }

    var body: some View {
        let paint = dark ? glance.dark : glance.light
        ZStack {
            if let n = item.face, let u = Glance.face(n), let i = UIImage(contentsOfFile: u.path) { photo(i) } else {
                let t = Color(item.tint[dark ? 1 : 0])
                t.opacity(0.2)
                if item.letters.isEmpty { Image(systemName: item.group ? "person.2.fill" : "person.fill").font(.system(size: size * 0.38)).foregroundStyle(t) } else { Text(item.letters).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(t) }
            }
        }
        .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: glance.shape == "circle" ? size / 2 : glance.shape == "rounded" ? size * 0.28 : size * 0.06, style: glance.shape == "circle" ? .circular : .continuous))
        .overlay(alignment: .topTrailing) { if badge && item.waiting { Count(n: item.unread, paint: paint).offset(x: size * 0.07, y: -size * 0.03) } }
    }
    @ViewBuilder private func photo(_ i: UIImage) -> some View {
        if #available(iOS 18.0, *) { Image(uiImage: i).resizable().widgetAccentedRenderingMode(.fullColor).scaledToFill() } else { Image(uiImage: i).resizable().scaledToFill() }
    }
}

struct Count: View {
    let n: Int
    let paint: Glance.Paint
    var body: some View {
        Group { if n > 0 { Text(n > 99 ? "99+" : "\(n)").font(.system(size: 12, weight: .bold)).padding(.horizontal, 5).frame(minWidth: 20, minHeight: 20) } else { Color.clear.frame(width: 13, height: 13) } }
            .foregroundStyle(Color(paint.onAccent)).background(Color(paint.accent), in: Capsule()).overlay(Capsule().stroke(Color(paint.back), lineWidth: 2)).fixedSize().widgetAccentable()
    }
}

struct Back: ViewModifier {
    let g: Glance
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View { content.containerBackground(for: .widget) { Color((scheme == .dark ? g.dark : g.light).back) } }
}

struct Empty: View {
    var text = "Open Relay to fill this in"
    var body: some View { VStack(spacing: 6) { Image(systemName: "message").font(.title2); Text(text).font(.footnote).multilineTextAlignment(.center) }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
}

func say(_ i: Glance.Item) -> String { i.name + (i.unread > 0 ? ", \(i.unread) unread" : i.waiting ? ", unread" : "") }

// MARK: people

struct PeopleWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "people", intent: ChoosePeople.self, provider: Chosen<ChoosePeople>()) { PeopleView(m: $0).modifier(Back(g: $0.glance)) }
            .configurationDisplayName("People").description("The people you pick, one tap from their chat.").supportedFamilies([.systemSmall, .systemMedium, .systemLarge]).contentMarginsDisabled()
    }
}

struct PeopleView: View {
    let m: Moment<ChoosePeople>
    @Environment(\.widgetFamily) private var family
    var body: some View {
        let n = family == .systemSmall ? 2 : family == .systemMedium ? 4 : 8, l = m.glance.pick(m.choice.people, n)
        if l.isEmpty { Empty().padding() } else if family == .systemLarge {
            Grid(horizontalSpacing: 10, verticalSpacing: 4) { ForEach(0..<(l.count + 1) / 2, id: \.self) { r in GridRow { wide(l[r * 2]); if r * 2 + 1 < l.count { wide(l[r * 2 + 1]) } else { Color.clear } } } }.padding(14)
        } else {
            HStack(spacing: 0) { ForEach(l) { tall($0, family == .systemSmall ? 62 : 64) } }.padding(.horizontal, family == .systemSmall ? 6 : 10)
        }
    }
    private func tall(_ i: Glance.Item, _ s: CGFloat) -> some View {
        Target(to: .chat(i.id)) { VStack(spacing: 8) { Face(item: i, size: s, glance: m.glance); Text(i.short).font(.system(size: 13, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8) }.frame(maxWidth: .infinity, maxHeight: .infinity) }.accessibilityLabel(say(i))
    }
    private func wide(_ i: Glance.Item) -> some View {
        Target(to: .chat(i.id)) {
            HStack(spacing: 10) { Face(item: i, size: 50, glance: m.glance); Text(i.short).font(.system(size: 14, weight: .semibold)).lineLimit(2).minimumScaleFactor(0.85); Spacer(minLength: 0) }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.accessibilityLabel(say(i))
    }
}

// MARK: one person

struct PersonWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "person", intent: ChoosePerson.self, provider: Chosen<ChoosePerson>()) { PersonView(m: $0).modifier(Back(g: $0.glance)) }
            .configurationDisplayName("One person").description("One chat, on your Home Screen or Lock Screen.").supportedFamilies([.systemSmall, .accessoryCircular])
    }
}

struct PersonView: View {
    let m: Moment<ChoosePerson>
    @Environment(\.widgetFamily) private var family
    var body: some View {
        if let i = m.glance.pick(m.choice.person.map { [$0] }, 1).first {
            Group {
                if family == .accessoryCircular {
                    ZStack { Face(item: i, size: 56, glance: m.glance, badge: false); if i.waiting { Circle().strokeBorder(lineWidth: 3.5) } }.widgetAccentable()
                } else {
                    VStack(spacing: 8) {
                        Face(item: i, size: 82, glance: m.glance)
                        VStack(spacing: 1) {
                            Text(i.short).font(.system(size: 16, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
                            Text(i.unread > 0 ? "\(i.unread) new" : i.waiting ? "Unread" : "All read").font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.widgetURL(Glance.Place.chat(i.id).url).accessibilityElement(children: .ignore).accessibilityLabel(say(i))
        } else { Empty() }
    }
}

// MARK: a list of chats

struct ChatsWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "chats", intent: ChooseChats.self, provider: Chosen<ChooseChats>()) { ChatsView(m: $0).modifier(Back(g: $0.glance)) }
            .configurationDisplayName("Chats").description("Your recent, unread or pinned chats.").supportedFamilies([.systemSmall, .systemMedium, .systemLarge]).contentMarginsDisabled()
    }
}

struct ChatsView: View {
    let m: Moment<ChooseChats>
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let g = m.glance, paint = scheme == .dark ? g.dark : g.light, rows = family == .systemLarge ? 6 : 3
        let all = m.choice.show == .unread ? g.unread : m.choice.show == .pinned ? g.items.filter(\.pinned) : g.items.sorted { $0.at > $1.at }
        VStack(spacing: 0) {
            if family != .systemSmall {
                HStack { Text(m.choice.show == .unread ? "Unread" : m.choice.show == .pinned ? "Pinned" : "Chats").font(.system(size: 13, weight: .bold)).foregroundStyle(Color(paint.accent)).widgetAccentable(); Spacer(); if m.old { Text("As of \(g.at, style: .time)").font(.caption2).foregroundStyle(.secondary) } }.padding(.bottom, 2)
            }
            if g.items.isEmpty { Empty() } else if all.isEmpty { Empty(text: m.choice.show == .pinned ? "No pinned chats" : "You're all caught up") } else {
                ForEach(all.prefix(rows)) { row($0, paint) }
                if all.count < rows { ForEach(all.count..<rows, id: \.self) { _ in Color.clear } }
            }
        }.padding(.horizontal, 14).padding(.vertical, family == .systemSmall ? 9 : 11)
    }
    private func row(_ i: Glance.Item, _ paint: Glance.Paint) -> some View {
        let small = family == .systemSmall
        return Target(to: .chat(i.id)) {
            HStack(spacing: small ? 8 : 10) {
                Face(item: i, size: small ? 32 : family == .systemLarge ? 40 : 33, glance: m.glance, badge: false)
                VStack(alignment: .leading, spacing: 0) {
                    Text(small ? i.short : i.name).font(.system(size: small ? 13 : 14, weight: i.waiting ? .semibold : .medium)).lineLimit(1)
                    if !small, let w = i.words { Text(w).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).privacySensitive() }
                }
                Spacer(minLength: 2)
                if !small { Text(time(i.at)).font(.caption2).foregroundStyle(.secondary) }
                if i.waiting { Count(n: i.unread, paint: paint) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.accessibilityLabel(say(i))
    }
    private func time(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? d.formatted(date: .omitted, time: .shortened) : abs(d.timeIntervalSinceNow) < 6 * 86400 ? d.formatted(.dateTime.weekday(.abbreviated)) : d.formatted(.dateTime.day().month(.abbreviated))
    }
}

// MARK: how many are unread

struct UnreadWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "unread", provider: Fixed()) { UnreadView(m: $0).modifier(Back(g: $0.glance)) }
            .configurationDisplayName("Unread").description("How many chats are waiting for you.").supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct UnreadView: View {
    let m: Moment<Int>
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let g = m.glance, l = g.unread, n = l.count, words = n == 0 ? "All caught up" : n == 1 ? "1 unread chat" : "\(n) unread chats"
        Group {
            switch family {
            case .accessoryInline: Label(words, systemImage: "message.fill")
            case .accessoryCircular: ZStack { AccessoryWidgetBackground(); VStack(spacing: 0) { Image(systemName: n > 0 ? "message.fill" : "message").font(.system(size: 15)); Text("\(n)").font(.system(size: 20, weight: .semibold)) }.widgetAccentable() }
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) { Label(words, systemImage: "message.fill").font(.headline).widgetAccentable(); Text(n == 0 ? "Nothing waiting" : l.prefix(3).map(\.short).joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary).lineLimit(2).privacySensitive() }.frame(maxWidth: .infinity, alignment: .leading)
            default:
                VStack(alignment: .leading, spacing: 2) {
                    Image(systemName: n > 0 ? "message.fill" : "checkmark.message").font(.system(size: 22)).foregroundStyle(Color((scheme == .dark ? g.dark : g.light).accent)).widgetAccentable()
                    Spacer()
                    Text("\(n)").font(.system(size: 44, weight: .bold, design: .rounded))
                    Text(n == 0 ? "All caught up" : n == 1 ? "unread chat" : "unread chats").font(.subheadline).foregroundStyle(.secondary)
                    if m.old { Text("As of \(g.at, style: .time)").font(.caption2).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }.widgetURL(Glance.Place.tab(0).url).accessibilityElement(children: .ignore).accessibilityLabel(words)
    }
}

// MARK: shortcuts

struct ShortcutsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "shortcuts", provider: Fixed()) { ShortcutsView(g: $0.glance).modifier(Back(g: $0.glance)) }
            .configurationDisplayName("Shortcuts").description("Start a chat, or go straight to updates, calls and starred messages.").supportedFamilies([.systemSmall, .systemMedium]).contentMarginsDisabled()
    }
}

struct ShortcutsView: View {
    let g: Glance
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    private let all: [(String, String, Glance.Place)] = [("New chat", "square.and.pencil", .new), ("Updates", "circle.dashed", .tab(1)), ("Calls", "phone.fill", .tab(4)), ("Starred", "star.fill", .starred)]
    var body: some View {
        if family == .systemSmall {
            Grid(horizontalSpacing: 8, verticalSpacing: 8) { GridRow { tile(0); tile(1) }; GridRow { tile(2); tile(3) } }.padding(12)
        } else { HStack(spacing: 10) { ForEach(0..<4, id: \.self) { tile($0) } }.padding(.horizontal, 14).padding(.vertical, 30) }
    }
    private func tile(_ i: Int) -> some View {
        let c = Color((scheme == .dark ? g.dark : g.light).accent), x = all[i]
        return Target(to: x.2) {
            VStack(spacing: 5) { Image(systemName: x.1).font(.system(size: 19, weight: .medium)).frame(height: 22); Text(x.0).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8) }
                .foregroundStyle(c).frame(maxWidth: .infinity, maxHeight: .infinity).background(c.opacity(0.12), in: RoundedRectangle(cornerRadius: 15, style: .continuous)).widgetAccentable()
        }.accessibilityLabel(x.0)
    }
}

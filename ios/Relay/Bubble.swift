import MapKit
import SwiftUI

struct RowView: View {
    let row: Row
    let chat: ChatModel?
    var flash = false
    let open: (Message) -> Void
    @EnvironmentObject var app: AppModel

    var body: some View {
        if let on = row.picked {
            HStack(spacing: 0) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3).foregroundStyle(on ? Theme.accent : Theme.faint).padding(.leading, 12)
                content.fontDesign(Theme.design).allowsHitTesting(false)
            }.background(on ? Theme.accent.opacity(0.1) : .clear).contentShape(Rectangle()).onTapGesture { if let m = row.message { chat?.pick(m) } }.accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        } else {
            content.fontDesign(Theme.design)
        }
    }

    @ViewBuilder private var content: some View {
        switch row.kind {
        case .day(let s): pill(s).padding(.vertical, 8)
        case .unread(let n):
            Text(n == 1 ? "1 unread message" : "\(n) unread messages").font(.footnote.weight(.semibold)).foregroundStyle(Theme.accent)
                .padding(.horizontal, 14).padding(.vertical, 6).background(Theme.bar, in: Capsule()).frame(maxWidth: .infinity)
                .background { Rectangle().fill(Theme.accent.opacity(0.28)).frame(height: 1).padding(.horizontal, 14) }.padding(.vertical, 9)
        case .message(let m) where m.kind == "system":
            pill(app.systemText(m.body)).padding(.vertical, 4)
        case .message(let m): bubble(m)
        case .album(let l): if let m = l.last { bubble(m, l) }
        }
    }

    @ViewBuilder private func bubble(_ m: Message, _ album: [Message] = []) -> some View {
            let look = Style.shared.look, right = m.mine && !look.oneSide, faces = look.groupAvatars && row.group && !m.mine
            HStack(alignment: .bottom, spacing: 6) {
                if right { Spacer(minLength: look.margin) }
                if faces { if row.last { Avatar(jid: m.sender, size: 28) } else { Color.clear.frame(width: 28, height: 1) } }
                VStack(alignment: right ? .trailing : .leading, spacing: 0) {
                    Bubble(m: m, row: row, chat: chat, right: right, album: album, open: open)
                    if let c = m.counts { if !c.isEmpty { counts(c).padding(.top, -5).padding(.horizontal, 8) } } else if let r = album.isEmpty ? m.reactions : album.flatMap({ $0.reactions ?? [] }), !r.isEmpty { reactions(r).padding(.top, -5).padding(.horizontal, 8).onTapGesture { chat?.reactors = m } }
                    if row.news, !m.isRevoked, m.seq > 0 {
                        Button { chat?.answer(m) } label: { (Text(Image(systemName: "bubble.left.and.bubble.right")) + Text("  " + (m.replies.map { $0 == 1 ? "1 reply" : "\($0) replies" } ?? "Reply"))).font(.footnote.weight(.medium)).foregroundStyle(Theme.accent).padding(.horizontal, 10).padding(.vertical, 6).background(Theme.theirs.opacity(0.9), in: Capsule()) }.buttonStyle(.press).padding(.top, 4)
                    }
                }
                if !right { Spacer(minLength: look.margin) }
            }
            .padding(.horizontal, look.shape == "tail" ? 13 : 10).padding(.top, row.first ? look.gap + 5 : look.gap)
            .background(flash ? Theme.accent.opacity(0.18) : .clear)
            .animation(.easeOut(duration: 0.4), value: flash)
    }

    private func pill(_ s: String) -> some View {
        Text(s).font(.caption.weight(.medium)).multilineTextAlignment(.center).foregroundStyle(Theme.faint)
            .padding(.horizontal, 12).padding(.vertical, 5).background(Theme.chip, in: RoundedRectangle(cornerRadius: 9)).padding(.horizontal, 36).frame(maxWidth: .infinity)
    }

    /// Channels only say how many reacted, not who.
    private func counts(_ c: [String: Int]) -> some View {
        let top = c.sorted { ($0.value, $1.key) > ($1.value, $0.key) }, total = c.values.reduce(0, +)
        return HStack(spacing: 3) {
            Text(top.prefix(4).map(\.key).joined()).font(.footnote)
            Text(total.formatted(.number.notation(.compactName))).font(.caption2.weight(.medium)).foregroundStyle(Theme.faint)
        }
        .padding(.horizontal, 7).padding(.vertical, 3).background(Theme.theirs, in: Capsule()).overlay(Capsule().stroke(Theme.canvas, lineWidth: 1.5))
        .accessibilityLabel("\(total) reactions")
    }

    private func reactions(_ r: [Reaction]) -> some View {
        var seen: [String] = []
        for x in r where !seen.contains(x.emoji) { seen.append(x.emoji) }
        return HStack(spacing: 2) {
            Text(seen.prefix(4).joined()).font(.footnote)
            if r.count > 1 { Text("\(r.count)").font(.caption2.weight(.medium)).foregroundStyle(Theme.faint) }
        }
        .padding(.horizontal, 7).padding(.vertical, 3).background(Theme.theirs, in: Capsule()).overlay(Capsule().stroke(Theme.canvas, lineWidth: 1.5))
        .accessibilityLabel("Reactions: " + r.map { "\($0.emoji) from \(app.name($0.sender))" }.joined(separator: ", "))
    }
}

/// Who reacted with what.
struct Reactors: View {
    let list: [Reaction]
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List(Array(list.enumerated()), id: \.offset) { _, r in HStack { Avatar(jid: r.sender, size: 38); Text(app.name(r.sender)); Spacer(); Text(r.emoji).font(.title2) } }
                .listStyle(.plain).navigationTitle(list.count == 1 ? "1 reaction" : "\(list.count) reactions").navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { dismiss() } }
        }.presentationDetents([.medium, .large])
    }
}

struct Bubble: View {
    let m: Message
    let row: Row
    let chat: ChatModel?
    let right: Bool
    var album: [Message] = []
    let open: (Message) -> Void
    @ObservedObject private var reveal = Reveal.shared
    @EnvironmentObject var app: AppModel
    @Environment(\.colorScheme) var scheme
    @ScaledMetric(relativeTo: .body) private var size = 17.0

    private var look: Look { Style.shared.look }
    private var ink: Theme.Ink { Theme.ink(mine: m.mine, dark: scheme == .dark) }
    private var bare: Bool { !m.isRevoked && (m.kind == "sticker" || (look.bigEmoji && m.kind == "text" && m.quote == nil && m.link == nil && Formatter.isBigEmoji(m.body))) }
    private var visual: Bool { !m.isRevoked && !m.once && ["image", "video", "ptv"].contains(m.kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let s = row.sender {
                (Text(s).font(.footnote.weight(.semibold)).foregroundColor(Theme.color(for: m.sender)) + Text(row.tag.map { "  " + $0 } ?? "").font(.caption).foregroundColor(ink.faint)).lineLimit(1)
                    .padding(.horizontal, visual ? 7 : 0).padding(.top, visual ? 3 : 0).padding(.bottom, visual ? 4 : 2)
            }
            if m.forwarded ?? false, !m.isRevoked {
                Label("Forwarded", systemImage: "arrowshape.turn.up.right").font(.caption2).foregroundStyle(ink.faint).padding(.horizontal, visual ? 7 : 0).padding(.bottom, 3)
            }
            if let q = m.quote, !m.isRevoked { QuoteView(q: q).onTapGesture { if q.chat == nil { chat?.go(to: q.id) } }.padding(.bottom, 4) }
            content
        }
        .padding(.horizontal, bare ? 0 : visual ? 4 : 11).padding(.vertical, bare ? 0 : visual ? 4 : 7)
        .clipShape(shape(tail: false))
        .foregroundStyle(bare ? Color.primary : ink.text ?? .primary)
        .environment(\.ink, bare ? nil : ink)
        // Judged by the bubble's own colour, so any combination stays readable.
        .environment(\.colorScheme, bare ? scheme : ink.dark ? .dark : .light)
        .background {
            if !bare {
                let s = shape(tail: look.shape == "tail" && row.last)
                if look.outline { s.stroke(Theme.faint.opacity(0.5), lineWidth: 1.4) }
                if look.shade { s.fill(LinearGradient(colors: [ink.fill, ink.shade], startPoint: .top, endPoint: .bottom)).shadow(color: .black.opacity(look.shadow ? 0.13 : 0), radius: look.shadow ? 3 : 0, y: look.shadow ? 1.5 : 0) }
                else if look.shadow { s.fill(ink.fill).shadow(color: .black.opacity(0.13), radius: 3, y: 1.5) } else { s.fill(ink.fill) }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func shape(tail: Bool) -> Corners { Corners(big: look.corner, small: look.shape == "joined" ? min(5, look.corner) : look.corner, mine: right, first: row.first, last: row.last, tail: tail, kind: look.shape) }

    @ViewBuilder private var content: some View {
        if m.isRevoked {
            line(Text("\(Image(systemName: "nosign")) \(m.mine ? "You deleted this message" : "This message was deleted")").italic().foregroundColor(ink.faint))
        } else if m.once && m.kind != "unsupported" {
            OnceCard(m: m, open: open)
        } else if !album.isEmpty {
            AlbumView(items: album, open: open)
        } else {
            switch m.kind {
            case "text":
                if bare {
                    VStack(alignment: .trailing, spacing: 0) { Text(m.body).font(.system(size: 46)); Meta(m: m).padding(3).background(Theme.canvas.opacity(0.8), in: Capsule()) }
                } else {
                    if let l = m.link, !m.hides { LinkCard(l: l, id: m.id).padding(.bottom, 5) }
                    words
                }
            case "image", "video", "ptv": VisualView(m: m, open: open); if !m.body.isEmpty { words.padding(.horizontal, 7).padding(.top, 5).padding(.bottom, 2) }
            case "sticker": VStack(alignment: .trailing, spacing: 0) { StickerView(m: m, side: 150); Meta(m: m).padding(3).background(Theme.canvas.opacity(0.8), in: Capsule()) }
            case "voice", "audio": VoiceView(m: m)
            case "document": DocumentView(m: m, open: open); if !m.body.isEmpty { words.padding(.top, 5) }
            case "location": PlaceView(m: m)
            case "contact": ContactView(m: m)
            case "poll": PollView(m: m, chat: chat)
            case "event": EventView(m: m)
            case "invite": InviteView(m: m)
            default: line(Text(m.body.isEmpty ? "This kind of message can only be opened in WhatsApp." : m.body).italic().foregroundColor(ink.faint))
            }
        }
    }

    @ViewBuilder private var words: some View {
        if m.hides && !reveal.shown.contains(m.key) {
            Button { reveal.show(m) } label: { line(Text("\(Image(systemName: "lock.fill")) Looks like \(Message.label(m.secret)). Tap to show").foregroundColor(ink.accent)) }.buttonStyle(.press)
        } else { plain }
    }

    private var plain: some View {
        let names = (m.mentions ?? []).map { let n = app.name($0); return n.hasPrefix("~") ? String(n.dropFirst()) : n } + (m.everyone ?? false ? ["all"] : [])
        return line(Text(Formatter.rich(app.readable(m.body, m.mentions), names: names, key: "\(m.id)|\(m.edited ?? false)|\(m.body.hashValue)|\(row.names)|\(Style.shared.version)|\(scheme)", accent: ink.accent)))
    }

    /// Text with the time tucked into the end of the last line, or below it
    /// when it doesn't fit. The invisible tail reserves exactly that space.
    private func line(_ t: Text) -> some View {
        (t + Text("\u{2004}\u{00A0}" + Meta.spacer(m)).font(.caption2).foregroundColor(.clear))
            .font(Theme.words(size * look.textScale)).fixedSize(horizontal: false, vertical: true).tint(ink.accent)
            .overlay(alignment: .bottomTrailing) { Meta(m: m).offset(x: 2, y: 2) }
    }
}

/// Time, edit and star marks, and delivery ticks.
struct Meta: View {
    let m: Message
    var light = false
    @Environment(\.ink) var ink
    @ObservedObject private var style = Style.shared

    static func views(_ n: Int) -> String { n.formatted(.number.notation(.compactName)) }
    static func spacer(_ m: Message) -> String {
        Clock.time(m.date).replacingOccurrences(of: " ", with: "\u{00A0}") + (m.edited ?? false ? "\u{00A0}Edited" : "") + (m.isStarred ? "\u{00A0}★" : "") + (m.isPinned ? "\u{00A0}★" : "") + (m.views.map { "\u{00A0}\u{00A0}\u{00A0}\u{00A0}" + Meta.views($0) } ?? "") + (m.mine ? "\u{00A0}\u{00A0}✓✓" : "")
    }

    var body: some View {
        HStack(spacing: 3) {
            if m.isPinned { Image(systemName: "pin.fill").font(.system(size: 8)).accessibilityLabel("Pinned") }
            if m.isStarred { Image(systemName: "star.fill").font(.system(size: 8)) }
            if m.edited ?? false { Text("Edited") }
            if let v = m.views { Image(systemName: "eye").font(.system(size: 9)); Text(Meta.views(v)).padding(.trailing, 2).accessibilityLabel("\(v) views") }
            Text(Clock.time(m.date))
            if m.mine { Ticks(status: m.status, light: light) }
        }
        .font(.caption2).foregroundStyle(light ? Color.white : ink?.faint ?? Theme.faint).lineLimit(1).fixedSize()
    }
}

struct Ticks: View {
    let status: Int
    var light = false
    @Environment(\.ink) var ink
    var body: some View {
        switch status {
        case Status.failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).accessibilityLabel("Not sent")
        case Status.pending: Image(systemName: "clock").accessibilityLabel("Sending")
        case Status.sent: Check().stroke(style: line).frame(width: 9, height: 8).accessibilityLabel("Sent")
        default:
            ZStack(alignment: .leading) {
                Check().stroke(style: line).frame(width: 9, height: 8)
                Check().stroke(style: line).frame(width: 9, height: 8).offset(x: 4.5)
            }
            .frame(width: 14, alignment: .leading)
            .foregroundStyle(status >= Status.read ? (light ? Theme.read : ink?.read ?? Theme.read) : light ? .white : ink?.faint ?? Theme.faint)
            .accessibilityLabel(status >= Status.read ? "Read" : "Delivered")
        }
    }
    private var line: StrokeStyle { StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round) }
    private struct Check: Shape {
        func path(in r: CGRect) -> Path {
            Path { p in
                p.move(to: CGPoint(x: r.minX + 0.5, y: r.midY + 0.5))
                p.addLine(to: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY - 0.8))
                p.addLine(to: CGPoint(x: r.maxX - 0.5, y: r.minY + 0.8))
            }
        }
    }
}

/// Rounded on the outside, tighter where messages from one person stack up.
struct Corners: Shape {
    let big: CGFloat, small: CGFloat
    let mine: Bool, first: Bool, last: Bool
    var tail = false
    var kind = ""
    func path(in r: CGRect) -> Path {
        if kind == "cut" { return Self.cut(r, big, flip: mine) }
        let top = first ? big : small, bottom = last ? big : small
        let tl = mine ? big : top, tr = mine ? top : big, bl = mine ? big : bottom, br = mine ? bottom : big
        let m = min(r.width, r.height) / 2
        return Path { p in
            p.move(to: CGPoint(x: r.midX, y: r.minY))
            p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.midY), radius: min(tr, m))
            p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.midX, y: r.maxY), radius: min(br, m))
            p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.midY), radius: min(bl, m))
            p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.midX, y: r.minY), radius: min(tl, m))
            p.closeSubpath()
            guard tail else { return }
            if mine {
                p.move(to: CGPoint(x: r.maxX, y: r.maxY - 15))
                p.addQuadCurve(to: CGPoint(x: r.maxX + 6, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY - 4))
                p.addQuadCurve(to: CGPoint(x: r.maxX - 15, y: r.maxY - 4), control: CGPoint(x: r.maxX - 5, y: r.maxY + 1))
            } else {
                p.move(to: CGPoint(x: r.minX + 15, y: r.maxY - 4))
                p.addQuadCurve(to: CGPoint(x: r.minX - 6, y: r.maxY), control: CGPoint(x: r.minX + 5, y: r.maxY + 1))
                p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - 15), control: CGPoint(x: r.minX, y: r.maxY - 4))
            }
            p.closeSubpath()
        }
    }
}

struct QuoteView: View {
    let q: Quote
    var fill = false
    @Environment(\.ink) var ink
    @EnvironmentObject var app: AppModel
    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5).fill(Theme.color(for: q.sender)).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name(q.sender) + (q.chat == statusChat ? " · Status" : "")).font(.footnote.weight(.semibold)).foregroundStyle(Theme.color(for: q.sender)).lineLimit(1)
                Text(app.systemText(q.text ?? "", at: true)).font(.footnote).foregroundStyle((ink?.faint ?? Theme.faint)).lineLimit(2)
            }
            if fill { Spacer(minLength: 0) }
        }
        .fixedSize(horizontal: false, vertical: true).padding(.vertical, 5).padding(.leading, 6).padding(.trailing, 10)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct LinkCard: View {
    let l: LinkInfo
    let id: String
    @EnvironmentObject var app: AppModel
    @Environment(\.ink) var ink
    @Environment(\.openURL) var openURL
    var body: some View {
        Button { if let u = URL(string: l.url) { openURL(u) } } label: {
            HStack(spacing: 10) {
                if let i = app.files.thumb("link" + id, l.thumb) { Image(uiImage: i).resizable().scaledToFill().frame(width: 58, height: 58).clipShape(RoundedRectangle(cornerRadius: 7)) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(l.title ?? l.url).font(.subheadline.weight(.semibold)).lineLimit(2)
                    if let d = l.desc, !d.isEmpty { Text(d).font(.caption).foregroundStyle((ink?.faint ?? Theme.faint)).lineLimit(2) }
                    Text(URL(string: l.url)?.host ?? "").font(.caption2).foregroundStyle((ink?.faint ?? Theme.faint))
                }
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading).padding(8).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.press)
    }
}

/// Photos and videos in the chat, sized before they load so nothing jumps.
struct VisualView: View {
    let m: Message
    let open: (Message) -> Void
    @EnvironmentObject var app: AppModel
    @State private var image: UIImage?
    @State private var wanted = false
    @State private var clip: URL?
    private var gif: Bool { m.media?.gif ?? false }
    private var loops: Bool { gif && Loop.allowed }
    private var waiting: Bool { (!video || loops) && !wanted && image == nil && clip == nil && !m.mine && !app.files.has(m) && Saver.shared.holdsBack }
    @State private var failed = false

    private var size: CGSize { Self.size(m) }
    static func size(_ m: Message) -> CGSize {
        let w = CGFloat(max(m.media?.w ?? 0, 0)), h = CGFloat(max(m.media?.h ?? 0, 0)), wide: CGFloat = 262
        guard m.kind != "ptv" else { return CGSize(width: 210, height: 210) }
        guard w > 0, h > 0 else { return CGSize(width: wide, height: 200) }
        return CGSize(width: wide, height: min(max(wide * h / w, 120), 340))
    }
    static func side(_ m: Message) -> CGFloat { let s = size(m); return max(s.width, s.height) * 3 }
    private var side: CGFloat { Self.side(m) }
    private var video: Bool { m.kind != "image" }

    var body: some View {
        ZStack {
            Theme.chip
            // The blurred one stays underneath, so the sharp one fades in over it.
            if let t = app.files.thumb(m.id, m.media?.thumb) { Image(uiImage: t).resizable().scaledToFill().blur(radius: 7) }
            if let i = image ?? app.files.cached("\(m.chat)|\(m.id)|\(Int(side))") { Image(uiImage: i).resizable().scaledToFill().transition(.opacity) }
            if let clip, loops { Loop(url: clip) }
            if let p = app.uploads[m.id] {
                ProgressView(value: p).progressViewStyle(.circular).tint(.white).padding(12).background(.black.opacity(0.45), in: Circle())
            } else if video && !loops {
                Image(systemName: "play.fill").font(.title2).foregroundStyle(.white).padding(15).background(.black.opacity(0.45), in: Circle())
            } else if failed {
                Label("Tap to load", systemImage: "arrow.down.circle").font(.footnote.weight(.medium)).foregroundStyle(.white).padding(9).background(.black.opacity(0.5), in: Capsule())
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .bottomLeading) { if video, clip == nil, gif || m.media?.duration ?? 0 > 0 { Text(gif ? "GIF" : Clock.length(m.media?.duration ?? 0)).font(.caption2).foregroundStyle(.white).padding(7).shadow(radius: 2) } }
        .overlay(alignment: .bottomTrailing) { if m.body.isEmpty { Meta(m: m, light: true).padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.35), in: Capsule()).padding(5) } }
        .clipShape(RoundedRectangle(cornerRadius: m.kind == "ptv" ? 105 : 13))
        .contentShape(Rectangle())
        .overlay { if waiting { Image(systemName: "arrow.down").font(.headline).foregroundStyle(.white).frame(width: 46, height: 46).background(.black.opacity(0.5), in: Circle()).allowsHitTesting(false) } }
        .onTapGesture { if waiting { wanted = true; Task { await load() } } else if failed { failed = false; Task { await load() } } else { open(m) } }
        .task(id: m.id) { await load() }
        .accessibilityLabel(gif ? "GIF" : video ? "Video" : "Photo").accessibilityAddTraits(.isButton)
    }

    private func load() async {
        if waiting { return }
        if loops, clip == nil { do { clip = try await app.files.file(m, app.api) } catch is CancellationError {} catch { failed = true } }
        guard !video, image == nil else { return }
        do {
            let here = app.files.cached("\(m.chat)|\(m.id)|\(Int(side))") != nil, i = try await app.files.image(m, side: side, app.api)
            if here { image = i } else { withAnimation(.easeOut(duration: 0.25)) { image = i } }
        } catch is CancellationError {} catch { failed = true }
    }
}

struct StickerView: View {
    let m: Message
    let side: CGFloat
    @EnvironmentObject var app: AppModel
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let i = image ?? app.files.cached("\(m.chat)|\(m.id)|\(Int(side * 2.5))") { Animated(image: i).transition(.opacity) } else { RoundedRectangle(cornerRadius: 18).fill(Theme.chip.opacity(0.6)) }
        }
        .frame(width: side, height: side)
        .task(id: m.id) { let i = try? await app.files.image(m, side: side * 2.5, app.api); withAnimation(.easeOut(duration: 0.2)) { image = i } }
        .accessibilityLabel("Sticker")
    }
    struct Animated: UIViewRepresentable {
        let image: UIImage
        func makeUIView(context: Context) -> UIImageView {
            let v = UIImageView()
            v.contentMode = .scaleAspectFit
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            return v
        }
        func updateUIView(_ v: UIImageView, context: Context) { if v.image !== image { v.image = image } }
    }
}

struct DocumentView: View {
    let m: Message
    let open: (Message) -> Void
    @EnvironmentObject var app: AppModel
    @State private var busy = false
    @Environment(\.ink) var ink
    private var tint: Color { ink?.accent ?? Theme.accent }
    var body: some View {
        Button { busy = true; open(m); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { busy = false } } label: {
            HStack(spacing: 10) {
                Image(systemName: "doc.fill").font(.title2).foregroundStyle(tint).frame(width: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.media?.file ?? "Document").font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
                    Text([((m.media?.file ?? "") as NSString).pathExtension.uppercased(), m.media?.size.map(fileSize) ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle((ink?.faint ?? Theme.faint))
                }
                Spacer(minLength: 4)
                if let p = app.uploads[m.id] { ProgressView(value: p).progressViewStyle(.circular) } else if busy && !app.files.has(m) { ProgressView() }
            }
            .frame(width: 236).padding(.vertical, 3)
        }.buttonStyle(.press)
        if m.body.isEmpty { HStack { Spacer(); Meta(m: m) }.frame(width: 236) }
    }
}

struct PlaceView: View {
    let m: Message
    @Environment(\.ink) var ink
    @Environment(\.openURL) var openURL
    @Environment(\.colorScheme) var scheme
    @State private var map: UIImage?
    var body: some View {
        if let l = m.location {
            Button { if let u = URL(string: "https://maps.apple.com/?ll=\(l.lat),\(l.lng)&q=\((l.name ?? "Location").addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")") { openURL(u) } } label: {
                VStack(alignment: .leading, spacing: 5) {
                    ZStack {
                        Theme.chip
                        if let map { Image(uiImage: map).resizable().scaledToFill() }
                        Image(systemName: "mappin.circle.fill").font(.title).foregroundStyle(.white, .red)
                    }.frame(width: 240, height: 130).clipShape(RoundedRectangle(cornerRadius: 10))
                    if l.live ?? false { Text("Live location").font(.subheadline.weight(.medium)) }
                    if let n = l.name { Text(n).font(.subheadline.weight(.medium)) }
                    if let a = l.addr { Text(a).font(.caption).foregroundStyle((ink?.faint ?? Theme.faint)) }
                    HStack { Spacer(); Meta(m: m) }
                }.frame(width: 240)
            }.buttonStyle(.press)
            .task(id: m.id + "\(scheme)") {
                let o = MKMapSnapshotter.Options()
                o.traitCollection = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
                o.region = MKCoordinateRegion(center: .init(latitude: l.lat, longitude: l.lng), latitudinalMeters: 700, longitudinalMeters: 700)
                o.size = CGSize(width: 240, height: 130)
                map = try? await MKMapSnapshotter(options: o).start().image
            }
        }
    }
}

struct PollView: View {
    let m: Message
    let chat: ChatModel?
    @EnvironmentObject var app: AppModel
    @State private var voters = false
    @State private var adding = false
    @State private var option = ""
    @Environment(\.ink) var ink
    private var tint: Color { ink?.accent ?? Theme.accent }
    var body: some View {
        if let p = m.poll {
            let total = Set(p.options.flatMap { $0.voters ?? [] }).count
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name).font(.body.weight(.semibold))
                    Text((p.ended ? "Ended" : p.multi ?? false ? "Choose one or more" : "Choose one") + ((p.end ?? 0) > 0 && !p.ended ? " · ends " + Clock.full(Date(timeIntervalSince1970: Double(p.end!) / 1000)) : "") + (p.hide ?? false ? " · votes are private" : "")).font(.caption).foregroundStyle((ink?.faint ?? Theme.faint))
                }
                ForEach(p.options, id: \.name) { o in
                    let n = o.voters?.count ?? 0, mine = o.voters?.contains(app.me) ?? false
                    Button { Haptic.pick(); chat?.vote(m, o.name) } label: {
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: mine ? "checkmark.circle.fill" : "circle").foregroundStyle(mine ? tint : (ink?.faint ?? Theme.faint))
                            VStack(spacing: 5) {
                                HStack(alignment: .top) { Text(o.name).font(.subheadline).multilineTextAlignment(.leading); Spacer(); Text("\(n)").font(.caption.monospacedDigit()).foregroundStyle((ink?.faint ?? Theme.faint)) }
                                GeometryReader { g in
                                    ZStack(alignment: .leading) { Capsule().fill(Color.primary.opacity(0.1)); Capsule().fill(tint).frame(width: total == 0 ? 0 : g.size.width * CGFloat(n) / CGFloat(total)) }
                                }.frame(height: 5)
                            }
                        }
                    }.buttonStyle(.press).disabled(p.ended).animation(.easeOut(duration: 0.25), value: n)
                }
                if p.open ?? false && !p.ended && p.options.count < 12 { Button { option = ""; adding = true } label: { Label("Add an option", systemImage: "plus.circle") }.font(.footnote.weight(.medium)).buttonStyle(.borderless).foregroundStyle(tint) }
                HStack {
                    if total > 0 && p.hide != true { Button("View votes") { voters = true }.font(.footnote.weight(.medium)).buttonStyle(.borderless).foregroundStyle(tint) }
                    Spacer()
                    Meta(m: m)
                }
            }
            .frame(width: 246)
            .alert("Add an option", isPresented: $adding) { TextField("Option", text: $option); Button("Add") { let t = option; app.run { try await $0.act("poll/add", ["chat": .s(m.chat), "id": .s(m.id), "text": .s(t)]) } }; Button("Cancel", role: .cancel) {} }
            .sheet(isPresented: $voters) {
                NavigationStack {
                    List(p.options, id: \.name) { o in
                        Section("\(o.name) (\(o.voters?.count ?? 0))") { ForEach(o.voters ?? [], id: \.self) { v in HStack { Avatar(jid: v, size: 34); Text(app.name(v)) } } }
                    }
                    .navigationTitle(p.name).navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { voters = false } }
                }.environmentObject(app)
            }
        }
    }
}

struct ContactView: View {
    let m: Message
    @EnvironmentObject var app: AppModel
    @Environment(\.ink) var ink
    private var tint: Color { ink?.accent ?? Theme.accent }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array((m.contacts ?? []).enumerated()), id: \.offset) { _, c in
                let n = Self.number(c.vcard)
                HStack(spacing: 10) {
                    Avatar(jid: n.jid ?? c.name, size: 38, label: c.name)
                    VStack(alignment: .leading) { Text(c.name).font(.subheadline.weight(.medium)); if let s = n.shown { Text(s).font(.caption).foregroundStyle((ink?.faint ?? Theme.faint)) } }
                    Spacer(minLength: 0)
                    if let j = n.jid { Button("Message") { app.push(.chat(j)) }.font(.footnote.weight(.semibold)).buttonStyle(.borderless).foregroundStyle(tint) }
                }
            }
            HStack { Spacer(); Meta(m: m) }
        }.frame(width: 246)
    }

    static func number(_ v: String) -> (jid: String?, shown: String?) {
        for l in v.components(separatedBy: .newlines) where l.uppercased().contains("TEL") {
            let shown = l.split(separator: ":").last.map(String.init)
            if let r = l.range(of: "waid=") {
                let d = l[r.upperBound...].prefix(while: \.isNumber)
                if !d.isEmpty { return (d + "@s.whatsapp.net", shown) }
            }
            return (nil, shown)
        }
        return (nil, nil)
    }
}

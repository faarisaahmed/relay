import SwiftUI

/// The scrolling message list. A UIKit table recycles its rows, which keeps
/// long chats smooth, and it is flipped upside down so the newest message is
/// the natural resting place and older ones load without the view jumping.
struct MessageTable: UIViewControllerRepresentable {
    @ObservedObject var chat: ChatModel
    var onHold: (Message, UIImage, CGRect) -> Void
    var onOpen: (Message) -> Void
    var onAway: (Bool) -> Void

    func makeUIViewController(context: Context) -> TableController { TableController(chat) }

    func updateUIViewController(_ c: TableController, context: Context) {
        c.onHold = onHold; c.onOpen = onOpen; c.onAway = onAway
        c.show(chat.rows)
        if let j = chat.jump, j != c.lastJump { c.go(j) }
    }
}

final class TableController: UITableViewController, UIGestureRecognizerDelegate {
    private let chat: ChatModel
    private var source: UITableViewDiffableDataSource<Int, String>!
    private var rows: [String: Row] = [:]
    private var order: [String] = []
    private(set) var lastJump: ChatModel.Jump?
    private var flash: String?
    private var away = false
    private var following = false // on the way to the newest message, until there or touched
    private var waiting: String? // where to start, once there is a size to work with
    private var rowsShown: [String] = []
    var onHold: (Message, UIImage, CGRect) -> Void = { _, _, _ in }
    var onOpen: (Message) -> Void = { _ in }
    var onAway: (Bool) -> Void = { _ in }

    init(_ c: ChatModel) { chat = c; super.init(style: .plain) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.transform = CGAffineTransform(scaleX: 1, y: -1)
        tableView.separatorStyle = .none
        tableView.backgroundColor = .clear
        tableView.allowsSelection = false
        tableView.keyboardDismissMode = .interactive
        tableView.contentInsetAdjustmentBehavior = .never
        tableView.contentInset = UIEdgeInsets(top: 6, left: 0, bottom: 8, right: 0)
        tableView.estimatedRowHeight = 64
        tableView.scrollsToTop = false
        tableView.showsVerticalScrollIndicator = false
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        source = UITableViewDiffableDataSource(tableView: tableView) { [weak self] t, i, id in
            let cell = t.dequeueReusableCell(withIdentifier: "row", for: i)
            self?.fill(cell, id)
            return cell
        }
        source.defaultRowAnimation = .fade
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
        hold.minimumPressDuration = 0.28
        tableView.addGestureRecognizer(hold)
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(swiped))
        swipe.delegate = self
        tableView.addGestureRecognizer(swipe)
        let twice = UITapGestureRecognizer(target: self, action: #selector(doubled))
        twice.numberOfTapsRequired = 2
        twice.cancelsTouchesInView = false
        tableView.addGestureRecognizer(twice)
    }

    private func fill(_ cell: UITableViewCell, _ id: String) {
        cell.backgroundColor = .clear
        guard let row = rows[id] else { return }
        cell.contentConfiguration = UIHostingConfiguration { [chat] in
            RowView(row: row, chat: chat, flash: flash == id, open: { [weak self] in self?.onOpen($0) })
                .environmentObject(chat.app).environment(\.openURL, Links.action(chat.app))
        }.margins(.all, 0)
        // After, because setting the configuration replaces the content view.
        cell.contentView.transform = CGAffineTransform(scaleX: 1, y: -1)
    }

    func show(_ new: [Row]) {
        guard isViewLoaded || !new.isEmpty else { return }
        loadViewIfNeeded()
        var next: [String: Row] = [:]
        next.reserveCapacity(new.count)
        var ids: [String] = [], dirty: [String] = []
        ids.reserveCapacity(new.count)
        for r in new where next[r.id] == nil {
            next[r.id] = r
            ids.append(r.id)
            if let old = rows[r.id], old != r { dirty.append(r.id) }
        }
        guard ids != order || !dirty.isEmpty else { return }
        // Only a message arriving at the bottom is worth animating.
        let animate = !order.isEmpty && ids != order && ids.count - order.count < 3 && ids.last == order.last && !away && view.window != nil
        // Someone reading further up shouldn't be moved by new arrivals.
        let arrived = !order.isEmpty && ids.first != order.first
        let sent = arrived && new.first?.message.map { $0.mine && $0.status == Status.pending } ?? false
        let hold = away && arrived && !sent && !following && ids.last == order.last
        let before = tableView.contentSize.height, offset = tableView.contentOffset.y
        // What you send is always shown, and so is a new message when you're at the newest.
        // The box shrinking in the same moment would otherwise leave it below the edge.
        if sent || arrived && offset < 40 && !tableView.isTracking { following = true }
        rows = next
        order = ids
        var s = NSDiffableDataSourceSnapshot<Int, String>()
        s.appendSections([0])
        s.appendItems(ids)
        s.reconfigureItems(dirty)
        // A reaction or an edit changes a bubble's height; let it grow instead of snap.
        let grow = ids == rowsShown && dirty.count < 4 && !away && view.window != nil && !tableView.isDragging && !tableView.isDecelerating
        rowsShown = ids
        source.apply(s, animatingDifferences: animate || grow) { [weak self] in
            guard let self else { return }
            self.settle(done: true)
            guard hold else { return }
            self.tableView.layoutIfNeeded()
            self.tableView.contentOffset.y = offset + self.tableView.contentSize.height - before
        }
        settle()
    }

    private func settle(done: Bool = false) {
        guard following, view.window != nil else { return }
        if tableView.contentOffset.y > 1 - tableView.contentInset.top { toBottom() } else if done { following = false }
    }

    override func scrollViewWillBeginDragging(_ s: UIScrollView) { following = false }
    override func scrollViewDidEndScrollingAnimation(_ s: UIScrollView) { settle(done: true) }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let id = waiting, tableView.bounds.height > 100, let n = order.firstIndex(of: id), n < tableView.numberOfRows(inSection: 0) else { return }
        waiting = nil
        for _ in 0..<2 { tableView.scrollToRow(at: IndexPath(row: n, section: 0), at: .bottom, animated: false); tableView.layoutIfNeeded() } // the first pass learns the real heights
    }

    func go(_ j: ChatModel.Jump) {
        guard let n = order.firstIndex(of: j.id) else { return }
        lastJump = j
        following = false
        if !j.flash && view.window == nil { waiting = j.id; return } // opening: start there instead of jumping
        DispatchQueue.main.async { [self] in
            guard n < tableView.numberOfRows(inSection: 0) else { return }
            tableView.scrollToRow(at: IndexPath(row: n, section: 0), at: j.flash ? .middle : .bottom, animated: j.flash && n < 200)
            guard j.flash else { return }
            flash = j.id
            refresh(j.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                self?.flash = nil
                self?.refresh(j.id)
            }
        }
    }

    private func refresh(_ id: String) {
        var s = source.snapshot()
        guard s.indexOfItem(id) != nil else { return }
        s.reconfigureItems([id])
        source.apply(s, animatingDifferences: false)
    }

    func toBottom() { tableView.setContentOffset(CGPoint(x: 0, y: -tableView.contentInset.top), animated: true) }

    override func tableView(_ t: UITableView, willDisplay cell: UITableViewCell, forRowAt i: IndexPath) {
        if i.row > order.count - 25 { DispatchQueue.main.async { self.chat.loadOlder() } }
    }

    override func scrollViewDidScroll(_ s: UIScrollView) {
        let now = s.contentOffset.y > 160
        guard now != away else { return }
        away = now
        DispatchQueue.main.async { [self] in
            chat.atBottom = !now
            onAway(now)
        }
    }

    private func message(at p: CGPoint) -> (Message, UITableViewCell)? {
        guard let i = tableView.indexPathForRow(at: p), let id = source.itemIdentifier(for: i), let m = rows[id]?.message, m.kind != "system", let c = tableView.cellForRow(at: i) else { return nil }
        return (m, c)
    }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, !chat.picking, let (m, c) = message(at: g.location(in: tableView)) else { return }
        Haptic.tap(.medium)
        hold(m, c)
    }

    #if PREVIEW
    func previewPick() { for r in chat.rows.prefix(4) { if let m = r.message, m.kind != "system" { chat.pick(m) } } }
    func previewHold(_ c: UITableViewCell) { if let (m, c) = message(at: c.center) { hold(m, c) } }
    #endif

    private func hold(_ m: Message, _ c: UITableViewCell) {
        let v = c.contentView, img = UIGraphicsImageRenderer(bounds: v.bounds).image { _ in v.drawHierarchy(in: v.bounds, afterScreenUpdates: false) }
        onHold(m, img, v.convert(v.bounds, to: nil))
    }

    @objc private func doubled(_ g: UITapGestureRecognizer) {
        guard !chat.picking, let (m, _) = message(at: g.location(in: tableView)), !m.isRevoked, m.seq > 0 else { return }
        let what = Style.shared.prefs.doubleTap
        guard !what.isEmpty else { return }
        Haptic.tap(.light)
        if what == "reply" { chat.answer(m) } else { chat.react(m, what) }
    }

    // MARK: swipe right to reply

    private var swiping: (Message, UITableViewCell)?
    private var armed = false

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let p = g as? UIPanGestureRecognizer, p !== tableView.panGestureRecognizer else { return true }
        guard Style.shared.prefs.swipeReply, !chat.picking else { return false }
        let v = p.velocity(in: tableView)
        // The screen edge belongs to the system's "back" swipe.
        return v.x > 0 && v.x > abs(v.y) * 1.6 && p.location(in: tableView).x > 28
    }

    @objc private func swiped(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            swiping = message(at: g.location(in: tableView))
            armed = false
        case .changed:
            guard let (_, c) = swiping else { return }
            let x = max(0, g.translation(in: tableView).x), d = x < 70 ? x : 70 + (x - 70) * 0.2
            c.contentView.transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: d, ty: 0)
            if (d >= 60) != armed {
                armed.toggle()
                if armed { Haptic.tap(.light) }
            }
        default:
            guard let (m, c) = swiping else { return }
            swiping = nil
            UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0) { c.contentView.transform = CGAffineTransform(scaleX: 1, y: -1) }
            if armed && g.state == .ended && !m.isRevoked { chat.answer(m) }
        }
    }
}

import CryptoKit
import ImageIO
import SwiftUI

/// Attachments and profile photos on disk, with decoded images in memory.
final class Files {
    private let media: URL, avatars: URL, out: URL
    private let images = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var active: [String: Task<URL?, Error>] = [:]

    init(folder: URL) {
        media = folder.appendingPathComponent("media")
        avatars = folder.appendingPathComponent("avatars")
        out = folder.appendingPathComponent("outgoing")
        images.totalCostLimit = 120 << 20
        make()
    }

    private func make() {
        for d in [media, avatars, out] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            var u = d, v = URLResourceValues()
            v.isExcludedFromBackup = true
            try? u.setResourceValues(v)
        }
    }

    func clear() {
        images.removeAllObjects()
        for d in [media, avatars, out] { try? FileManager.default.removeItem(at: d) }
        make()
    }

    func size() -> Int64 {
        [media, avatars].reduce(0) { n, d in
            n + ((try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: [.fileSizeKey])) ?? []).reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
    }

    private func hash(_ s: String) -> String { Self.hash(s) }
    static func hash(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() }

    /// The extension matters: players and previews go by it.
    func path(_ m: Message) -> URL {
        let ext: String
        switch m.kind {
        case "image": ext = "jpg"
        case "video", "ptv": ext = "mp4"
        case "voice": ext = "m4a"
        case "sticker": ext = "webp"
        case "audio": ext = ["audio/mpeg": "mp3", "audio/aac": "aac", "audio/wav": "wav"][m.media?.mime ?? ""] ?? "m4a"
        default: ext = (m.media?.file as NSString?)?.pathExtension.filter { $0.isLetter || $0.isNumber } ?? ""
        }
        return media.appendingPathComponent(hash(m.chat + "\0" + m.id) + (ext.isEmpty ? "" : "." + ext))
    }

    func has(_ m: Message) -> Bool { FileManager.default.fileExists(atPath: path(m).path) }

    /// Runs one download per key, however many views ask for it.
    private func once(_ key: String, _ f: @escaping () async throws -> URL?) async throws -> URL? {
        let t: Task<URL?, Error> = lock.withLock {
            if let t = active[key] { return t }
            let t = Task { [self] in
                defer { lock.withLock { active[key] = nil } }
                return try await f()
            }
            active[key] = t
            return t
        }
        return try await t.value
    }

    func file(_ m: Message, _ api: API?) async throws -> URL {
        let p = path(m)
        if FileManager.default.fileExists(atPath: p.path) { return p }
        guard let api else { throw APIError.unreachable }
        let u = try await once(p.path) {
            var q = ["chat": m.chat, "id": m.id]
            if m.kind == "voice" || m.kind == "audio" { q["m4a"] = "1" }
            return try await api.download("media", q, to: p) ? p : nil
        }
        guard let u else { throw APIError.server("This file is no longer available.") }
        return u
    }

    static let once = FileManager.default.temporaryDirectory.appendingPathComponent("once")

    /// Moves view-once media out of the saved files, to be erased after viewing.
    func takeOnce(_ m: Message, _ api: API?) async throws -> URL {
        let from = try await file(m, api), to = Self.once.appendingPathComponent(from.lastPathComponent)
        try FileManager.default.createDirectory(at: Self.once, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: to)
        try FileManager.default.moveItem(at: from, to: to)
        return to
    }

    // MARK: outgoing

    func outgoing(_ name: String) -> URL { out.appendingPathComponent(name) }

    func newOutgoing(_ ext: String) -> URL { out.appendingPathComponent(UUID().uuidString + "." + ext) }

    /// Makes a file being sent viewable straight away, without a second copy.
    func share(_ file: URL, with m: Message) {
        let p = path(m)
        try? FileManager.default.removeItem(at: p)
        try? FileManager.default.linkItem(at: file, to: p)
    }

    /// Reuses an attachment we already have for a forwarded message.
    func copy(_ from: Message, to chat: String, id: String) {
        var m = from
        m.chat = chat; m.id = id
        if has(from) { try? FileManager.default.linkItem(at: path(from), to: path(m)) }
    }

    func dropOutgoing(_ name: String) { try? FileManager.default.removeItem(at: outgoing(name)) }

    // MARK: images

    static func decode(_ source: URL, side: CGFloat) -> UIImage? {
        guard let s = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side]
        return CGImageSourceCreateThumbnailAtIndex(s, 0, o as CFDictionary).map { UIImage(cgImage: $0) }
    }

    /// Animated stickers, capped so a long one can't eat memory.
    static func animated(_ url: URL, side: CGFloat) -> UIImage? {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let n = min(CGImageSourceGetCount(s), 90)
        guard n > 1 else { return decode(url, side: side) }
        let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side, kCGImageSourceShouldCacheImmediately: true]
        var frames: [UIImage] = [], length = 0.0
        for i in 0..<n {
            guard let f = CGImageSourceCreateThumbnailAtIndex(s, i, o as CFDictionary) else { continue }
            frames.append(UIImage(cgImage: f))
            let p = (CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any])?[kCGImagePropertyWebPDictionary] as? [CFString: Any]
            length += max(p?[kCGImagePropertyWebPUnclampedDelayTime] as? Double ?? 0.08, 0.02)
        }
        return UIImage.animatedImage(with: frames, duration: length)
    }

    private func cost(_ i: UIImage) -> Int { Int(i.size.width * i.size.height * 4) * max(i.images?.count ?? 1, 1) }

    func cached(_ key: String) -> UIImage? { images.object(forKey: key as NSString) }

    func image(_ m: Message, side: CGFloat, _ api: API?) async throws -> UIImage? {
        let key = "\(m.chat)|\(m.id)|\(Int(side))"
        if let i = cached(key) { return i }
        let u = try await file(m, api)
        let sticker = m.kind == "sticker"
        let i = await Task.detached(priority: .userInitiated) { sticker ? Self.animated(u, side: side) : Self.decode(u, side: side) }.value
        if let i { images.setObject(i, forKey: key as NSString, cost: cost(i)) }
        return i
    }

    static func thumbKey(_ id: String) -> String { "thumb|" + id }

    /// The tiny blurred preview that comes with the message itself.
    func thumb(_ id: String, _ d: Data?) -> UIImage? {
        if let i = cached(Self.thumbKey(id)) { return i }
        guard let d, let i = UIImage(data: d) else { return nil }
        images.setObject(i, forKey: Self.thumbKey(id) as NSString, cost: cost(i))
        return i
    }

    func avatar(_ jid: String, version: String?, full: Bool, _ api: API?) async -> UIImage? {
        let name = hash("\(jid)|\(version ?? "")|\(full)"), key = "avatar|" + name, p = avatars.appendingPathComponent(name)
        if let i = cached(key) { return i }
        let age = (try? p.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { -$0.timeIntervalSinceNow }
        if age == nil || age! > 5 * 86400 {
            guard let api else { return nil }
            let got = try? await once(p.path) {
                if try await !api.download("avatar", full ? ["jid": jid, "full": "1"] : ["jid": jid], to: p) { try Data().write(to: p) } // remember "none"
                return p
            }
            if got == nil && age == nil { return nil }
        }
        let i = await Task.detached(priority: .utility) { Self.decode(p, side: full ? 1200 : 180) }.value
        if let i { images.setObject(i, forKey: key as NSString, cost: cost(i)) }
        return i
    }

    func forgetAvatar(_ jid: String, version: String?) {
        for full in [true, false] {
            let n = hash("\(jid)|\(version ?? "")|\(full)")
            images.removeObject(forKey: ("avatar|" + n) as NSString)
            try? FileManager.default.removeItem(at: avatars.appendingPathComponent(n))
        }
    }

    func cachedAvatar(_ jid: String, version: String?) -> UIImage? { cached("avatar|" + hash("\(jid)|\(version ?? "")|false")) }
}

import Foundation

// 离线缓存 danmaku: 「同时下载弹幕」 stores every danmaku of a part in `danmaku.json` next to its video, and the
// offline player shows them from there with the normal danmaku settings — no request is made while playing.

/// `danmaku.json`: every danmaku of one part as it was when cached.
struct OfflineDanmakuFile: Equatable {
    static let currentVersion = 1

    var cid: Int64
    var fetchedAt: Date
    /// The uploader had closed danmaku (nothing to show, and nothing to fetch again).
    var isClosed = false
    /// Sorted by time.
    var items: [DanmakuItem]

    init(cid: Int64, fetchedAt: Date = Date(), isClosed: Bool = false, items: [DanmakuItem]) {
        self.cid = cid
        self.fetchedAt = fetchedAt
        self.isClosed = isClosed
        self.items = items.sorted { $0.time < $1.time }
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(Stored(version: Self.currentVersion, cid: cid, fetchedAt: fetchedAt, closed: isClosed,
                                         items: items.map(Row.init)))
    }

    /// nil for a missing, truncated or foreign file.
    static func decode(_ data: Data) -> OfflineDanmakuFile? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let stored = try? decoder.decode(Stored.self, from: data) else { return nil }
        return OfflineDanmakuFile(cid: stored.cid, fetchedAt: stored.fetchedAt, isClosed: stored.closed ?? false,
                                  items: stored.items.map(\.item))
    }

    static func read(_ url: URL) -> OfflineDanmakuFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded().write(to: url, options: .atomic)
    }

    private struct Stored: Codable {
        var version: Int
        var cid: Int64
        var fetchedAt: Date
        var closed: Bool?
        var items: [Row]
    }

    /// One danmaku with short keys; fields at their default are left out (a part can have ten thousand).
    private struct Row: Codable {
        var i: Int64
        var t: Double
        var c: String
        var m: Int?
        var s: Int?
        var k: UInt32?
        var h: String?
        var d: Int64?
        var w: Int?
        var p: Int?
        var a: Int?
        var f: Int?
        var l: Int64?

        init(_ item: DanmakuItem) {
            i = item.id
            t = item.time
            c = item.content
            m = item.mode == 1 ? nil : item.mode
            s = item.fontSize == 25 ? nil : item.fontSize
            k = item.color == 0xFFFFFF ? nil : item.color
            h = item.midHash.isEmpty ? nil : item.midHash
            d = item.ctime == 0 ? nil : item.ctime
            w = item.weight == 0 ? nil : item.weight
            p = item.pool == 0 ? nil : item.pool
            a = item.attr == 0 ? nil : item.attr
            f = item.colorful == 0 ? nil : item.colorful
            l = item.likeCount == 0 ? nil : item.likeCount
        }

        var item: DanmakuItem {
            DanmakuItem(id: i, time: t, mode: m ?? 1, fontSize: s ?? 25, color: k ?? 0xFFFFFF, midHash: h ?? "",
                        content: c, ctime: d ?? 0, weight: w ?? 0, pool: p ?? 0, attr: a ?? 0, colorful: f ?? 0,
                        likeCount: l ?? 0)
        }
    }
}

/// Downloads every danmaku of a part: its 6-minute segments one after another, or the legacy XML list when a
/// segment cannot be had.
enum OfflineDanmakuFetcher {
    typealias Segment = (_ index: Int) async throws -> DanmakuSegmentReply
    typealias Whole = () async throws -> [DanmakuItem]

    /// nil when the danmaku could not be fetched now (no network): the caller tries again later.
    /// `duration` 0 (unknown) reads segments until one comes back empty.
    static func fetch(cid: Int64, duration: Double, now: Date = Date(), segment: Segment, whole: Whole?) async -> OfflineDanmakuFile? {
        var items: [DanmakuItem] = []
        var closed = false
        let known = duration.isFinite && duration > 0
        let count = known ? DanmakuSegment.count(forDuration: duration) : maxSegmentsWhenUnknown
        for index in 1...count {
            if Task.isCancelled { return nil }
            do {
                let reply = try await segment(index)
                if reply.isClosed {
                    closed = true
                    break
                }
                if !known, reply.items.isEmpty { break }
                items.append(contentsOf: reply.items)
            } catch {
                // One segment missing would leave a silent six minutes: take the whole list the old way, or give up.
                guard let whole, let all = try? await whole() else { return nil }
                return OfflineDanmakuFile(cid: cid, fetchedAt: now, items: all)
            }
        }
        var seen = Set<Int64>()
        let unique = items.filter { $0.id == 0 || seen.insert($0.id).inserted }
        return OfflineDanmakuFile(cid: cid, fetchedAt: now, isClosed: closed, items: unique)
    }

    /// Ten hours of segments: the longest part that is read without knowing its length.
    static let maxSegmentsWhenUnknown = 100

    /// The account's danmaku endpoints.
    static func live(_ task: OfflineTask) async -> OfflineDanmakuFile? {
        let cid = task.cid, aid = task.aid
        return await fetch(cid: cid, duration: task.duration,
                           segment: { try await DanmakuService.fetchSegment(cid: cid, aid: aid, segmentIndex: $0) },
                           whole: { try await DanmakuService.fetchLegacyXML(cid: cid) })
    }
}

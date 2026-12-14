import Foundation

// How fast a cache downloads: the connections ("线程") the download queue may use, how the files downloading at the
// same time share them, and how many byte ranges a file keeps in flight so that those connections stay busy.
//
// Measured from the UK on an 830 Mbit/s line (2026-12-14, 1080P files of 0.4–2.8 GB, 15–20 s runs on fresh parts of
// each file): one connection 1–2 MB/s; 16 threads on 2 ranges 6–9 MB/s; 32 on 4 about 11 MB/s; 64 on 8 14–28 MB/s;
// 128 on 16 14–41 MB/s. The line is not the limit: one connection to a mainland mirror carries 0.4–1.5 MB/s, and
// the mirrors together gave this address about 20 MB/s most of the time, however it was asked.

enum OfflineSpeedPlan {
    /// 「下载线程数」.
    static let threadChoices = [16, 32, 64, 128]
    static let defaultThreads = 64
    static let maximumThreads = 128
    /// 「同时缓存」.
    static let parallelChoices = [1, 2, 3]
    static let defaultParallel = 3
    /// A file downloading next to others never has fewer connections than this (unless the whole budget is smaller).
    static let minimumShare = 8
    /// Threads per range in flight. A range (32 MiB) is 8–32 pieces of 1–4 MiB, all asked for at once and each
    /// written where it belongs, so with one range per 8 threads there are always more pieces waiting than
    /// connections to take them, and a range's slow last piece leaves none of them idle.
    static let threadsPerLane = 8
    static let maximumLanes = 16

    /// A thread count as the downloader takes it.
    static func threads(_ value: Int) -> Int {
        min(maximumThreads, max(1, value))
    }

    /// How many files download at once.
    static func parallel(_ value: Int) -> Int {
        min(parallelChoices[parallelChoices.count - 1], max(1, value))
    }

    /// The connections of one file when `downloading` files share `total`: an even split, never under
    /// `minimumShare` (a few connections more than the budget then, rather than a file that crawls).
    static func share(total: Int, downloading: Int) -> Int {
        let total = threads(total)
        guard downloading > 1 else { return total }
        return min(total, max(minimumShare, total / downloading))
    }

    /// Ranges of one file in flight for a budget of `threads`. Fixed for a run from the whole budget: a file that
    /// starts next to two others is alone a moment later and must be able to use every connection then.
    static func lanes(threads value: Int) -> Int {
        min(maximumLanes, max(2, (threads(value) + threadsPerLane - 1) / threadsPerLane))
    }
}

/// The connections of the whole queue and how many files are using them right now. The manager writes it on the
/// main actor; every downloader reads its share from its own threads when it starts a range, so a file that is left
/// alone gets all of them within one range.
final class OfflineThreadBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int
    private var downloading = 0

    init(total: Int = OfflineSpeedPlan.defaultThreads) {
        self.total = OfflineSpeedPlan.threads(total)
    }

    func set(total: Int, downloading: Int) {
        lock.lock()
        self.total = OfflineSpeedPlan.threads(total)
        self.downloading = max(0, downloading)
        lock.unlock()
    }

    /// Connections of one downloading file.
    var share: Int {
        lock.lock()
        defer { lock.unlock() }
        return OfflineSpeedPlan.share(total: total, downloading: downloading)
    }
}

/// What the files just downloaded learned about the CDN hosts, for the files after them. Every file starts with a
/// downloader that knows nothing and gives its first pieces to the hosts in list order, so a host that sends no data
/// costs each new file a first-byte timeout: with two silent mirrors at the head of the list (measured 2026-12-14)
/// every 12 MB file took about 7 s instead of 2. A host a file gave up on — banned for that file, or blocked when
/// it ended — is left out of the next files for `ttlSeconds`; after that it is tried again.
final class OfflineNodeMemory: @unchecked Sendable {
    static let ttlSeconds: Double = 300
    /// Never fewer hosts than this: when most of them fail, the hosts are not what is wrong.
    static let minimumHosts = 3

    private let lock = NSLock()
    /// When each host was last given up on (wall-clock seconds).
    private var droppedAt: [String: Double] = [:]

    /// The node table of a downloader that has finished a file.
    func record(_ nodes: [CDNNodeStatus], now: Double) {
        lock.lock()
        defer { lock.unlock() }
        for node in nodes {
            switch node.state {
            case .banned, .blocked: droppedAt[node.host] = now
            case .healthy: droppedAt[node.host] = nil
            case .untested: break
            }
        }
    }

    /// `all` in its order without the hosts given up on in the last `ttlSeconds`; nil when there is nothing to
    /// leave out, or when leaving them out would keep fewer than `minimumHosts`.
    func usable(_ all: [String], now: Double) -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        droppedAt = droppedAt.filter { now >= $0.value && now - $0.value < Self.ttlSeconds }
        guard !droppedAt.isEmpty else { return nil }
        let kept = all.filter { droppedAt[$0] == nil }
        guard kept.count < all.count, kept.count >= Self.minimumHosts else { return nil }
        return kept
    }
}

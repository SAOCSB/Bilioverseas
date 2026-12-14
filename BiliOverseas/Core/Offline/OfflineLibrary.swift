import Foundation

// 离线缓存, the pure parts around the queue: what the 缓存 sheet can queue for a video (its parts, the other videos
// of its 合集, the episodes of a 番剧 season), how cached parts are grouped and in which order they play, the
// queue's totals, whether a download may run on the current network, and the record of what was watched offline
// that is handed to the account's history once the network is back.

// MARK: - What can be queued

/// One row of the 缓存 sheet's episode list: a part that can be queued.
struct OfflineCandidate: Identifiable, Hashable {
    /// The task without a quality yet; its id is the row's.
    var task: OfflineTask
    /// "P2" / "3": the number shown in front.
    var index: String
    var label: String
    /// The part on screen when the sheet was opened.
    var isCurrent = false
    /// A 合集 video with more parts than the one listed: they are looked up and queued with it.
    var morePartsOf: UgcEpisode?

    var id: String { task.id }
    var duration: Double { task.duration }
}

/// A titled run of candidates (the video's parts, one section of a 合集, a 番剧 season's 正片).
struct OfflineCandidateSection: Identifiable, Hashable {
    var id: String
    var title: String
    var items: [OfflineCandidate]
}

enum OfflineCandidates {
    static func groupID(ugcSeason id: Int64) -> String { id > 0 ? "s\(id)" : "" }
    static func groupID(pgcSeason id: Int64) -> String { id > 0 ? "pgc\(id)" : "" }

    /// The parts of a video, and after them the other videos of its 合集.
    static func sections(for detail: VideoDetail, currentCid: Int64) -> [OfflineCandidateSection] {
        let season = detail.ugcSeason
        let episodes = season?.allEpisodes ?? []
        let order = episodes.firstIndex { $0.aid == detail.aid } ?? 0
        let parts = detail.pages.isEmpty
            ? [VideoPart(cid: detail.cid, page: 1, part: "", duration: detail.duration)] : detail.pages
        let current = currentCid != 0 ? currentCid : detail.cid
        var own = OfflineCandidateSection(id: "parts", title: parts.count > 1 ? "选择分P" : "当前视频", items: [])
        own.items = parts.map { part in
            var task = OfflineTask(detail: detail, part: part, quality: 0)
            if let season, !episodes.isEmpty {
                task.groupID = groupID(ugcSeason: season.id)
                task.groupTitle = season.title
                task.groupOrder = order
            }
            let label = parts.count > 1 ? (part.part.isEmpty ? "P\(part.page)" : part.part) : detail.title
            return OfflineCandidate(task: task, index: parts.count > 1 ? "P\(part.page)" : "", label: label,
                                    isCurrent: part.cid == current)
        }
        var out = [own]
        guard let season, episodes.count > 1 else { return out }
        var position = 0
        for section in season.sections {
            var items: [OfflineCandidate] = []
            for episode in section.episodes {
                defer { position += 1 }
                // The video on screen is listed above, part by part.
                guard episode.aid != detail.aid, episode.cid != 0 else { continue }
                var task = OfflineTask(aid: episode.aid, bvid: episode.bvid, cid: episode.cid, title: episode.title)
                task.cover = episode.cover
                task.ownerName = episode.ownerName.isEmpty ? detail.owner.name : episode.ownerName
                task.ownerMid = episode.ownerMid != 0 ? episode.ownerMid : detail.owner.mid
                task.duration = Double(episode.duration)
                task.partCount = episode.pageCount
                task.groupID = groupID(ugcSeason: season.id)
                task.groupTitle = season.title
                task.groupOrder = position
                items.append(OfflineCandidate(task: task, index: "\(position + 1)", label: episode.title,
                                              morePartsOf: episode.pageCount > 1 ? episode : nil))
            }
            guard !items.isEmpty else { continue }
            let title = season.sections.count > 1 && !section.title.isEmpty ? "合集 · \(season.title) · \(section.title)"
                : "合集 · \(season.title)"
            out.append(OfflineCandidateSection(id: "season\(section.id)", title: title, items: items))
        }
        return out
    }

    /// Every part of a 合集 video that was listed by its first part only (`morePartsOf`), as tasks of the same group.
    static func parts(of detail: VideoDetail, like listed: OfflineTask) -> [OfflineTask] {
        let parts = detail.pages.isEmpty ? [VideoPart(cid: detail.cid, page: 1, part: "", duration: detail.duration)]
            : detail.pages
        return parts.map { part in
            var task = OfflineTask(detail: detail, part: part, quality: 0)
            task.groupID = listed.groupID
            task.groupTitle = listed.groupTitle
            task.groupOrder = listed.groupOrder
            return task
        }
    }

    /// The episodes of a 番剧 season (正片; trailers and other sections are left out).
    static func sections(for season: PGCSeason, current: PGCEpisode?) -> [OfflineCandidateSection] {
        let episodes = season.episodes.filter { !$0.isPreview && $0.cid != 0 }
        var items: [OfflineCandidate] = []
        for (position, episode) in episodes.enumerated() {
            var task = OfflineTask(aid: episode.aid, bvid: episode.bvid, cid: episode.cid, title: season.title)
            task.epId = episode.epId
            task.seasonId = season.seasonId
            task.cover = episode.cover.isEmpty ? season.cover : episode.cover
            task.ownerName = season.upInfo?.name ?? ""
            task.ownerMid = season.upInfo?.mid ?? 0
            task.duration = Double(episode.duration)
            task.isVertical = false
            task.page = position + 1
            task.partTitle = episode.displayTitle
            task.partCount = episodes.count
            task.groupID = groupID(pgcSeason: season.seasonId)
            task.groupTitle = season.title
            task.groupOrder = position
            items.append(OfflineCandidate(task: task, index: Int(episode.title) != nil ? episode.title : "\(position + 1)",
                                          label: episode.longTitle.isEmpty ? episode.displayTitle : episode.longTitle,
                                          isCurrent: episode.epId == current?.epId))
        }
        guard !items.isEmpty else { return [] }
        return [OfflineCandidateSection(id: "pgc", title: "选集", items: items)]
    }
}

// MARK: - Grouping and play order

/// Cached parts that belong together: the parts of one video, or what was cached of one 合集 / 番剧 season.
struct OfflineGroup: Identifiable, Hashable {
    var id: String
    /// The 合集 / season title, or the video's.
    var title: String
    var isSeries: Bool
    /// In play order.
    var tasks: [OfflineTask]

    var bytes: Int64 { tasks.reduce(0) { $0 + $1.totalBytes } }
    /// When the newest of them was finished.
    var newest: Date { tasks.map { $0.completedAt ?? $0.createdAt }.max() ?? .distantPast }
    var watchedCount: Int { tasks.filter(\.isWatched).count }
}

enum OfflineLibrary {
    /// `groupID`, or the video itself for a part outside any 合集.
    static func groupKey(_ task: OfflineTask) -> String {
        if !task.groupID.isEmpty { return task.groupID }
        return "v:" + (task.bvid.isEmpty ? "av\(task.aid)" : task.bvid)
    }

    /// The order parts of one group play in: by place in the 合集, then by part number.
    static func playOrder(_ tasks: [OfflineTask]) -> [OfflineTask] {
        tasks.sorted { a, b in
            if a.groupOrder != b.groupOrder { return a.groupOrder < b.groupOrder }
            if a.aid != b.aid { return a.aid < b.aid }
            if a.page != b.page { return a.page < b.page }
            return a.createdAt < b.createdAt
        }
    }

    /// Completed tasks by group, the group with the newest download first.
    static func groups(_ completed: [OfflineTask]) -> [OfflineGroup] {
        var order: [String] = []
        var buckets: [String: [OfflineTask]] = [:]
        for task in completed where task.isCompleted {
            let key = groupKey(task)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(task)
        }
        let groups: [OfflineGroup] = order.compactMap { key in
            guard let tasks = buckets[key], let first = tasks.first else { return nil }
            let series = !first.groupID.isEmpty
            return OfflineGroup(id: key, title: series && !first.groupTitle.isEmpty ? first.groupTitle : first.title,
                                isSeries: series, tasks: playOrder(tasks))
        }
        return groups.sorted { $0.newest > $1.newest }
    }

    /// The groups as the 离线缓存 list shows them, each under a header: a 合集 / 番剧 and a video of several parts
    /// as they are, and the videos cached on their own that follow one another put together on one shelf (title
    /// "", id "alone:…", newest first), so that a single video does not stand without a header right under the
    /// section above it.
    static func shelves(_ completed: [OfflineTask]) -> [OfflineGroup] {
        var out: [OfflineGroup] = []
        for group in groups(completed) {
            guard !group.isSeries, group.tasks.count == 1 else {
                out.append(group)
                continue
            }
            if let last = out.last, isAloneShelf(last) {
                out[out.count - 1].tasks.append(contentsOf: group.tasks)
            } else {
                out.append(OfflineGroup(id: "alone:" + group.id, title: "", isSeries: false, tasks: group.tasks))
            }
        }
        return out
    }

    /// A shelf of videos cached on their own (`shelves`), not a 合集 or the parts of one video.
    static func isAloneShelf(_ group: OfflineGroup) -> Bool {
        group.id.hasPrefix("alone:")
    }

    /// The cached parts playback moves through from `task`: its group, in play order.
    static func siblings(of task: OfflineTask, in completed: [OfflineTask]) -> [OfflineTask] {
        let key = groupKey(task)
        return playOrder(completed.filter { $0.isCompleted && groupKey($0) == key })
    }

    /// The part after `id` (nil at the end; `wrapping` goes back to the first when there is another).
    static func next(after id: String, in siblings: [OfflineTask], wrapping: Bool = false) -> OfflineTask? {
        guard let i = siblings.firstIndex(where: { $0.id == id }) else { return nil }
        if i + 1 < siblings.count { return siblings[i + 1] }
        guard wrapping, let first = siblings.first, first.id != id else { return nil }
        return first
    }

    /// The parts played from the cache, most recent first.
    static func recentlyPlayed(_ tasks: [OfflineTask], limit: Int = 3) -> [OfflineTask] {
        let played = tasks.filter { $0.isCompleted && $0.lastPlayedAt != nil }
        return Array(played.sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }.prefix(limit))
    }
}

// MARK: - Queue totals

/// 「3 个视频 · 1.2 GB / 3.4 GB · 4.5 MB/s · 剩余约 8 分钟」 above the queue.
struct OfflineQueueSummary: Equatable {
    var count = 0
    var failedCount = 0
    var receivedBytes: Int64 = 0
    /// 0 while no size is known.
    var expectedBytes: Int64 = 0
    var bytesPerSecond: Double = 0

    init(pending: [OfflineTask], speeds: [String: Double]) {
        for task in pending where !task.isCompleted {
            count += 1
            if task.state == .failed { failedCount += 1 }
            receivedBytes += task.receivedBytes
            expectedBytes += max(task.expectedBytes, task.receivedBytes)
        }
        bytesPerSecond = speeds.values.reduce(0, +)
    }

    var progress: Double {
        expectedBytes > 0 ? min(1, Double(receivedBytes) / Double(expectedBytes)) : 0
    }

    /// Seconds left at the current speed (nil: not downloading, or sizes unknown).
    var secondsLeft: Double? {
        guard bytesPerSecond > 1, expectedBytes > receivedBytes else { return nil }
        return Double(expectedBytes - receivedBytes) / bytesPerSecond
    }
}

// MARK: - Network

/// What the device is connected through.
struct OfflineNetworkState: Equatable {
    var isOnline = true
    /// Mobile data, or a personal hotspot (anything the system calls expensive).
    var isMetered = false
}

enum OfflineHold: Equatable {
    /// No network at all.
    case offline
    /// 「仅在 Wi-Fi 下缓存」 is on and this is mobile data.
    case metered
}

enum OfflineNetworkPolicy {
    /// nil: downloads may run. `allowMeteredOnce`: the user answered 「仍然下载」 for this stretch of mobile data.
    static func hold(_ network: OfflineNetworkState, wifiOnly: Bool, allowMeteredOnce: Bool) -> OfflineHold? {
        if !network.isOnline { return .offline }
        if network.isMetered, wifiOnly, !allowMeteredOnce { return .metered }
        return nil
    }

    /// Starting a cache now would use mobile data the user did not agree to: ask first.
    static func shouldAsk(_ network: OfflineNetworkState, wifiOnly: Bool, allowMeteredOnce: Bool) -> Bool {
        hold(network, wifiOnly: wifiOnly, allowMeteredOnce: allowMeteredOnce) == .metered
    }
}

// MARK: - What was watched offline

/// A part's progress to hand to the account's history (`x/click-interface/web/heartbeat`) when there is a network.
struct OfflineHistoryReport: Codable, Hashable, Identifiable {
    /// The task's id: one report per part, the latest position.
    var id: String
    var aid: Int64
    var bvid: String
    var cid: Int64
    var epId: Int64 = 0
    var seasonId: Int64 = 0
    /// Seconds; -1 = watched to the end.
    var playedTime: Int
    var playedAt: Date
    /// The account that watched; never sent for another one.
    var mid: Int64

    /// nil for a position not worth a history entry (the first seconds).
    init?(task: OfflineTask, position: Double, finished: Bool, mid: Int64, at date: Date) {
        guard mid > 0, position.isFinite else { return nil }
        let seconds = Int(max(0, position))
        guard finished || seconds >= 1 else { return nil }
        id = task.id
        aid = task.aid
        bvid = task.bvid
        cid = task.cid
        epId = task.epId
        seasonId = task.seasonId
        playedTime = finished ? -1 : seconds
        playedAt = date
        self.mid = mid
    }
}

/// The reports still to send, oldest first, kept in `history-outbox.json`.
struct OfflineHistoryOutbox: Equatable {
    private(set) var reports: [OfflineHistoryReport] = []

    init(_ reports: [OfflineHistoryReport] = []) {
        for report in reports { record(report) }
    }

    var isEmpty: Bool { reports.isEmpty }

    /// The latest position of a part replaces an older one and goes to the end of the line.
    mutating func record(_ report: OfflineHistoryReport) {
        reports.removeAll { $0.id == report.id }
        reports.append(report)
    }

    mutating func remove(_ report: OfflineHistoryReport) {
        reports.removeAll { $0 == report }
    }

    /// Reports of another account are dropped (it signed out since).
    mutating func keepOnly(mid: Int64) {
        reports.removeAll { $0.mid != mid }
    }

    mutating func removeAll() {
        reports.removeAll()
    }

    func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(reports)
    }

    static func decode(_ data: Data) -> OfflineHistoryOutbox {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return OfflineHistoryOutbox((try? decoder.decode([OfflineHistoryReport].self, from: data)) ?? [])
    }
}

/// What to do with the outbox right now.
enum OfflineHistoryPolicy {
    enum Decision: Equatable {
        /// 「记录观看历史」 is off: nothing is sent, and nothing is kept to be sent later.
        case discard
        /// Not signed in or no network: keep everything for later.
        case wait
        /// Send these, oldest first.
        case send([OfflineHistoryReport])
    }

    static func decide(_ outbox: OfflineHistoryOutbox, reportingOn: Bool, mid: Int64?, online: Bool) -> Decision {
        guard !outbox.isEmpty else { return .wait }
        guard reportingOn else { return .discard }
        guard let mid, mid > 0, online else { return .wait }
        let own = outbox.reports.filter { $0.mid == mid }
        return own.isEmpty ? .wait : .send(own)
    }
}

import Foundation

// 离线缓存 (offline download) data model: the persisted task list, the byte ranges of each file already on disk and
// the plan of what is still missing. Everything here is pure and Codable, so the manifest round-trips in unit tests.
//
// What is downloaded: up to 1080P the html5 progressive MP4 (`VideoAPI.progressivePlayInfo`, one file); above that,
// and for 番剧, the DASH video and audio files, joined into one MP4 when both are complete. Either way a finished
// task is one `video.mp4`, which AVPlayer plays from the sandbox without the local proxy
// (PlaybackItem.localFileURL), next to its cover and, when asked for, its danmaku.

enum OfflineTaskState: String, Codable, Hashable {
    /// Queued; starts when a download slot is free (also: interrupted by a relaunch or the app going to background).
    case waiting
    case downloading
    /// Paused by the user; stays until 继续.
    case paused
    /// Gave up after its retries; 重试 queues it again.
    case failed
    case completed
}

/// How a task's media arrives.
enum OfflineContainer: String, Codable, Hashable {
    /// One html5 MP4 (≤ 1080P), playable as it is.
    case progressive
    /// DASH: a video file and an audio file, joined into one MP4 when both are complete.
    case dash
}

/// The danmaku stored next to a cached part.
enum OfflineDanmakuState: String, Codable, Hashable {
    /// Not asked for: nothing is fetched.
    case none
    /// Asked for and not fetched yet.
    case pending
    case saved
    /// The last try failed; it is repeated when the network is back, and on 「更新弹幕」.
    case failed
}

/// Closed byte span `[start, end]` as stored in the manifest.
struct OfflineSpan: Codable, Hashable {
    var start: Int64
    var end: Int64
    var length: Int64 { end - start + 1 }
}

/// The bytes of one file already written to disk: sorted, non-overlapping spans, adjacent spans merged. A paused or
/// interrupted download resumes by fetching only `missing(total:)`.
struct OfflineRangeSet: Codable, Hashable {
    private(set) var spans: [OfflineSpan] = []

    init() {}

    init(_ ranges: [ByteRange]) {
        for r in ranges { insert(r) }
    }

    var isEmpty: Bool { spans.isEmpty }

    var byteCount: Int64 { spans.reduce(0) { $0 + $1.length } }

    /// Bytes inside `[0, total)`.
    func byteCount(within total: Int64) -> Int64 {
        guard total > 0 else { return 0 }
        return spans.reduce(0) { sum, s in
            guard s.start < total else { return sum }
            return sum + (min(s.end, total - 1) - s.start + 1)
        }
    }

    mutating func insert(_ range: ByteRange) {
        guard range.start >= 0, range.end >= range.start else { return }
        var start = range.start, end = range.end
        var out: [OfflineSpan] = []
        out.reserveCapacity(spans.count + 1)
        var placed = false
        for s in spans {
            if s.end + 1 < start {
                out.append(s)
            } else if end + 1 < s.start {
                if !placed {
                    out.append(OfflineSpan(start: start, end: end))
                    placed = true
                }
                out.append(s)
            } else {
                // Overlapping or adjacent: merge into the pending span.
                start = min(start, s.start)
                end = max(end, s.end)
            }
        }
        if !placed { out.append(OfflineSpan(start: start, end: end)) }
        spans = out
    }

    /// The parts of `range` not covered yet, in file order.
    func missing(in range: ByteRange) -> [ByteRange] {
        guard range.start >= 0, range.end >= range.start else { return [] }
        var out: [ByteRange] = []
        var cursor = range.start
        for s in spans {
            if s.end < cursor { continue }
            if s.start > range.end { break }
            if s.start > cursor { out.append(ByteRange(start: cursor, end: s.start - 1)) }
            cursor = s.end + 1
            if cursor > range.end { return out }
        }
        if cursor <= range.end { out.append(ByteRange(start: cursor, end: range.end)) }
        return out
    }

    /// The parts of the file `[0, total)` not covered yet.
    func missing(total: Int64) -> [ByteRange] {
        guard total > 0 else { return [] }
        return missing(in: ByteRange(start: 0, end: total - 1))
    }

    func covers(total: Int64) -> Bool { total > 0 && missing(total: total).isEmpty }

    /// Only the bytes inside `[0, size)` (e.g. the length of the file actually found on disk).
    func clipped(to size: Int64) -> OfflineRangeSet {
        var out = OfflineRangeSet()
        guard size > 0 else { return out }
        for s in spans where s.start < size {
            out.insert(ByteRange(start: s.start, end: min(s.end, size - 1)))
        }
        return out
    }
}

/// Splits what is missing into the work units the parallel lanes take one at a time.
enum OfflineRangePlanner {
    /// One unit: a range the downloader cuts into pieces of 1–4 MiB for its connections, so 8–32 pieces each; a
    /// file up to 40 MiB is one unit. Nothing of a unit waits in memory (the pieces write themselves).
    static let defaultChunkBytes: Int64 = 32 * 1024 * 1024
    static let minimumChunkBytes: Int64 = 64 * 1024
    /// First request of every run, always at the head of the file (inside any real file, so a stale size never makes
    /// it ask past the end, which CDNs refuse and the ban list would count): learns / checks the file size and
    /// warms the CDN measurements. Costs at most 64 KiB again per resumed run.
    static let probeRange = ByteRange(start: 0, end: 64 * 1024 - 1)

    /// Each missing range cut into chunks of at most `chunkBytes`, in file order. A tail shorter than a quarter
    /// chunk joins the chunk before it, so no tiny last request is made.
    static func chunks(missing: [ByteRange], chunkBytes: Int64 = defaultChunkBytes) -> [ByteRange] {
        let size = max(minimumChunkBytes, chunkBytes)
        var out: [ByteRange] = []
        for r in missing where r.end >= r.start {
            var start = r.start
            while start <= r.end {
                var end = min(r.end, start + size - 1)
                if r.end - end < size / 4 { end = r.end }
                out.append(ByteRange(start: start, end: end))
                start = end + 1
            }
        }
        return out
    }
}

// MARK: - Task

/// One cached video part. Persisted in the manifest; `written` / `totalBytes` let a download resume where it stopped.
struct OfflineTask: Codable, Hashable, Identifiable {
    var id: String
    var aid: Int64
    var bvid: String
    var cid: Int64
    var title: String
    var cover: String = ""
    var ownerName: String = ""
    var ownerMid: Int64 = 0
    /// Seconds.
    var duration: Double = 0
    var isVertical: Bool = false
    /// 1-based part number and name (`VideoPart.page` / `.part`), and how many parts the archive had.
    var page: Int = 1
    var partTitle: String = ""
    var partCount: Int = 1
    /// The qn the user picked, and the one the server actually returned (≤ 80 on the html5 platform).
    var requestedQuality: Int = 80
    var quality: Int = 0
    var qualityTitle: String = ""
    var state: OfflineTaskState = .waiting
    /// File size in bytes (0 = not known yet).
    var totalBytes: Int64 = 0
    var written = OfflineRangeSet()
    var errorMessage: String?
    var createdAt = Date()
    var completedAt: Date?
    /// Local playback position for 继续播放 (seconds, 0 = from the start).
    var lastPosition: Double = 0
    /// When it was last played from the cache, and whether it was ever played to its end.
    var lastPlayedAt: Date?
    var watched = false
    /// 番剧: the episode and its season (0 for an ordinary video).
    var epId: Int64 = 0
    var seasonId: Int64 = 0
    /// The 合集 (`s<id>`) or 番剧 season (`pgc<id>`) this part was cached from, "" for none: its cached parts are
    /// listed together and played one after another, in `groupOrder` (its place in the 合集, from 0).
    var groupID: String = ""
    var groupTitle: String = ""
    var groupOrder: Int = 0
    /// Which files the bytes on disk belong to (see `OfflineContainer`); for DASH also the representation, so a
    /// download that continues asks for the same files.
    var container: OfflineContainer = .progressive
    var videoCodec: String = ""
    var audioId: Int = 0
    /// DASH: the audio file (`totalBytes` / `written` are the video's until the task is complete, then the MP4's).
    var audioTotalBytes: Int64 = 0
    var audioWritten = OfflineRangeSet()
    /// What the 缓存 sheet expected it to take (0 = unknown): the size shown until the real one is known.
    var estimatedBytes: Int64 = 0
    /// 「同时下载弹幕」 was on, how far that got, and what is stored.
    var wantsDanmaku = false
    var danmakuState: OfflineDanmakuState = .none
    var danmakuCount = 0
    var danmakuSavedAt: Date?

    init(aid: Int64, bvid: String, cid: Int64, title: String) {
        id = OfflineTask.makeID(aid: aid, bvid: bvid, cid: cid)
        self.aid = aid
        self.bvid = bvid
        self.cid = cid
        self.title = title
    }

    /// One part of a video page, to be cached at `quality` (the qn picked in the 缓存 sheet).
    init(detail: VideoDetail, part: VideoPart, quality: Int, qualityTitle: String = "") {
        self.init(aid: detail.aid, bvid: detail.bvid, cid: part.cid != 0 ? part.cid : detail.cid, title: detail.title)
        cover = detail.cover
        ownerName = detail.owner.name
        ownerMid = detail.owner.mid
        duration = Double(part.duration > 0 ? part.duration : detail.duration)
        isVertical = part.width > 0 && part.height > 0 ? part.isVertical : detail.isVertical
        page = part.page
        partTitle = part.part
        partCount = max(1, detail.pages.count)
        requestedQuality = quality
        self.qualityTitle = qualityTitle
    }

    /// `BV1xx411c7mD_123456` (`av170001_123456` without a BV id); safe as a directory name.
    static func makeID(aid: Int64, bvid: String, cid: Int64) -> String {
        let video = bvid.isEmpty ? "av\(aid)" : bvid
        let safe: String.UnicodeScalarView = video.unicodeScalars.filter {
            ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9")
        }
        return "\(String(safe))_\(cid)"
    }

    var isCompleted: Bool { state == .completed }

    /// Bytes on disk.
    var receivedBytes: Int64 {
        if state == .completed { return totalBytes }
        let video = totalBytes > 0 ? written.byteCount(within: totalBytes) : written.byteCount
        let audio = audioTotalBytes > 0 ? audioWritten.byteCount(within: audioTotalBytes) : audioWritten.byteCount
        return video + audio
    }

    /// Bytes the finished task takes: the real size once the server told it, else the sheet's estimate (0 = unknown).
    var expectedBytes: Int64 {
        if state == .completed { return totalBytes }
        guard totalBytes > 0 else { return max(estimatedBytes, receivedBytes) }
        return totalBytes + audioTotalBytes
    }

    /// 0 … 1 (0 while the size is unknown).
    var progress: Double {
        if state == .completed { return 1 }
        guard totalBytes > 0 else { return 0 }
        return min(1, Double(receivedBytes) / Double(totalBytes + audioTotalBytes))
    }

    /// "P2 第二集" for multi-part archives, the episode's own title for 番剧, "" otherwise.
    var displayPart: String {
        if epId > 0 { return partTitle }
        guard partCount > 1 else { return "" }
        return partTitle.isEmpty ? "P\(page)" : "P\(page) \(partTitle)"
    }

    /// The online video page of this part.
    var videoRef: VideoRef {
        var ref = VideoRef(aid: aid, bvid: bvid, cid: cid, title: title, cover: cover)
        ref.epId = epId
        ref.seasonId = seasonId
        return ref
    }

    /// Played to the end at least once and not begun again since.
    var isWatched: Bool { watched && resumePosition <= 0 }

    /// The stored danmaku can be shown.
    var hasDanmaku: Bool { danmakuState == .saved }

    /// Where 继续播放 starts: the saved position unless it is at the very start or end.
    var resumePosition: Double {
        guard lastPosition >= 5 else { return 0 }
        if duration > 0, lastPosition >= duration - 5 { return 0 }
        return lastPosition
    }

    // Lenient decoding: fields added later default instead of failing the whole manifest.
    enum CodingKeys: String, CodingKey {
        case id, aid, bvid, cid, title, cover, ownerName, ownerMid, duration, isVertical, page, partTitle, partCount
        case requestedQuality, quality, qualityTitle, state, totalBytes, written, errorMessage, createdAt, completedAt
        case lastPosition, lastPlayedAt, watched, epId, seasonId, groupID, groupTitle, groupOrder
        case container, videoCodec, audioId, audioTotalBytes, audioWritten, estimatedBytes
        case wantsDanmaku, danmakuState, danmakuCount, danmakuSavedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        aid = try c.decodeIfPresent(Int64.self, forKey: .aid) ?? 0
        bvid = try c.decodeIfPresent(String.self, forKey: .bvid) ?? ""
        cid = try c.decode(Int64.self, forKey: .cid)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? OfflineTask.makeID(aid: aid, bvid: bvid, cid: cid)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        ownerName = try c.decodeIfPresent(String.self, forKey: .ownerName) ?? ""
        ownerMid = try c.decodeIfPresent(Int64.self, forKey: .ownerMid) ?? 0
        duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        isVertical = try c.decodeIfPresent(Bool.self, forKey: .isVertical) ?? false
        page = try c.decodeIfPresent(Int.self, forKey: .page) ?? 1
        partTitle = try c.decodeIfPresent(String.self, forKey: .partTitle) ?? ""
        partCount = try c.decodeIfPresent(Int.self, forKey: .partCount) ?? 1
        requestedQuality = try c.decodeIfPresent(Int.self, forKey: .requestedQuality) ?? 80
        quality = try c.decodeIfPresent(Int.self, forKey: .quality) ?? 0
        qualityTitle = try c.decodeIfPresent(String.self, forKey: .qualityTitle) ?? ""
        // An unknown state (written by a newer build) becomes waiting rather than dropping the task.
        let rawState = try c.decodeIfPresent(String.self, forKey: .state) ?? ""
        state = OfflineTaskState(rawValue: rawState) ?? .waiting
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes) ?? 0
        written = (try? c.decodeIfPresent(OfflineRangeSet.self, forKey: .written)) ?? OfflineRangeSet()
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        lastPosition = try c.decodeIfPresent(Double.self, forKey: .lastPosition) ?? 0
        lastPlayedAt = try c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        watched = try c.decodeIfPresent(Bool.self, forKey: .watched) ?? false
        epId = try c.decodeIfPresent(Int64.self, forKey: .epId) ?? 0
        seasonId = try c.decodeIfPresent(Int64.self, forKey: .seasonId) ?? 0
        groupID = try c.decodeIfPresent(String.self, forKey: .groupID) ?? ""
        groupTitle = try c.decodeIfPresent(String.self, forKey: .groupTitle) ?? ""
        groupOrder = try c.decodeIfPresent(Int.self, forKey: .groupOrder) ?? 0
        let rawContainer = try c.decodeIfPresent(String.self, forKey: .container) ?? ""
        container = OfflineContainer(rawValue: rawContainer) ?? .progressive
        videoCodec = try c.decodeIfPresent(String.self, forKey: .videoCodec) ?? ""
        audioId = try c.decodeIfPresent(Int.self, forKey: .audioId) ?? 0
        audioTotalBytes = try c.decodeIfPresent(Int64.self, forKey: .audioTotalBytes) ?? 0
        audioWritten = (try? c.decodeIfPresent(OfflineRangeSet.self, forKey: .audioWritten)) ?? OfflineRangeSet()
        estimatedBytes = try c.decodeIfPresent(Int64.self, forKey: .estimatedBytes) ?? 0
        wantsDanmaku = try c.decodeIfPresent(Bool.self, forKey: .wantsDanmaku) ?? false
        let rawDanmaku = try c.decodeIfPresent(String.self, forKey: .danmakuState) ?? ""
        danmakuState = OfflineDanmakuState(rawValue: rawDanmaku) ?? (wantsDanmaku ? .pending : .none)
        danmakuCount = try c.decodeIfPresent(Int.self, forKey: .danmakuCount) ?? 0
        danmakuSavedAt = try c.decodeIfPresent(Date.self, forKey: .danmakuSavedAt)
    }
}

// MARK: - Manifest

/// `tasks.json`: the whole task list, rewritten atomically on every change.
struct OfflineManifest: Codable {
    static let currentVersion = 1

    var version: Int = OfflineManifest.currentVersion
    var tasks: [OfflineTask]

    /// One unreadable entry is dropped instead of the whole list.
    private struct LenientTask: Decodable {
        let value: OfflineTask?
        init(from decoder: Decoder) throws {
            value = try? OfflineTask(from: decoder)
        }
    }

    private enum CodingKeys: String, CodingKey { case version, tasks }

    init(tasks: [OfflineTask]) {
        self.tasks = tasks
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? OfflineManifest.currentVersion
        tasks = (try c.decodeIfPresent([LenientTask].self, forKey: .tasks) ?? []).compactMap(\.value)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(tasks, forKey: .tasks)
    }

    static func encode(_ tasks: [OfflineTask]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(OfflineManifest(tasks: tasks))
    }

    /// Tasks of a manifest file; [] for a missing or corrupt file. Duplicate ids keep the first entry.
    static func decode(_ data: Data) -> [OfflineTask] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let manifest = try? decoder.decode(OfflineManifest.self, from: data) else { return [] }
        var seen = Set<String>()
        return manifest.tasks.filter { seen.insert($0.id).inserted }
    }
}

// MARK: - Storage layout

/// `Application Support/Offline/`: `tasks.json`, the reports of what was watched that still have to reach the account
/// (`history-outbox.json`), and one directory per task holding `video.mp4` (while downloading: `video.mp4.part`, or
/// for DASH `dash-video.mp4` + `dash-audio.mp4` and then `merged.mp4`), `cover.jpg` and `danmaku.json`. Excluded
/// from iCloud backup.
struct OfflineStorageLayout {
    let root: URL

    static let manifestName = "tasks.json"
    static let outboxName = "history-outbox.json"
    static let videoName = "video.mp4"
    static let partialSuffix = ".part"
    // `.mp4`: AVFoundation opens a file by its extension, and these two are read to be joined.
    static let dashVideoName = "dash-video.mp4"
    static let dashAudioName = "dash-audio.mp4"
    static let mergedName = "merged.mp4"
    static let danmakuName = "danmaku.json"
    /// Files of the root that are not a task's directory.
    static let rootFiles: Set<String> = [manifestName, outboxName]

    init(root: URL) {
        self.root = root
    }

    static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("Offline", isDirectory: true)
    }

    var manifestURL: URL { root.appendingPathComponent(Self.manifestName) }

    func directory(for id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    func videoURL(for id: String) -> URL { directory(for: id).appendingPathComponent(Self.videoName) }

    func partialURL(for id: String) -> URL {
        directory(for: id).appendingPathComponent(Self.videoName + Self.partialSuffix)
    }

    var outboxURL: URL { root.appendingPathComponent(Self.outboxName) }

    func dashVideoURL(for id: String) -> URL { directory(for: id).appendingPathComponent(Self.dashVideoName) }

    func dashAudioURL(for id: String) -> URL { directory(for: id).appendingPathComponent(Self.dashAudioName) }

    /// What the two DASH files are joined into, before it becomes `video.mp4`.
    func mergedURL(for id: String) -> URL { directory(for: id).appendingPathComponent(Self.mergedName) }

    func danmakuURL(for id: String) -> URL { directory(for: id).appendingPathComponent(Self.danmakuName) }
}

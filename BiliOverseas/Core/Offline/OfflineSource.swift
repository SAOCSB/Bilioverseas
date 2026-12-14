import Foundation

// 离线缓存: which file(s) a task downloads. Up to 1080P an ordinary video comes as the html5 progressive MP4 (one
// file, playable as it is). Above that (1080P+ / 1080P60 / 4K, the 大会员 tiers), for 720P60 and for 番剧 it comes as
// the DASH video and audio representations, which are joined into one MP4 once both are on disk. Everything here is
// pure except `OfflineSourceResolver.live`, which asks playurl.

/// The codecs a cached file may use. Only what AVFoundation reads from a plain MP4 on every device: H.264 video
/// (`hev1` HEVC does not open as a file, and HDR / 杜比视界 / 8K come in HEVC or AV1 only) and AAC audio.
struct OfflineCodecPolicy: Equatable {
    /// `DashStream.codecFamily` values, most wanted first.
    var families: [String] = ["avc"]

    static let standard = OfflineCodecPolicy()

    func allows(_ stream: DashStream) -> Bool {
        families.contains(stream.codecFamily) && !OfflineStreamPicker.hdrQualities.contains(stream.id)
    }
}

enum OfflineStreamPicker {
    /// HDR10, 杜比视界, HDR Vivid: never cached (see `OfflineCodecPolicy`).
    static let hdrQualities: Set<Int> = [125, 126, 129]

    /// The video representation to cache: the tier asked for, else the best one below it, else the lowest there is;
    /// in that tier the codec the task already uses (a download that continues), else the policy's first, then
    /// the highest bit rate.
    static func video(_ info: PlayInfo, requested: Int, policy: OfflineCodecPolicy = .standard,
                      keeping codec: String = "") -> DashStream? {
        let usable = info.videos.filter(policy.allows)
        let tiers = Set(usable.map(\.id))
        guard let tier = tiers.filter({ $0 <= requested }).max() ?? tiers.min() else { return nil }
        let inTier = usable.filter { $0.id == tier }
        func rank(_ s: DashStream) -> Int {
            if !codec.isEmpty, s.codecFamily == codec { return -1 }
            return policy.families.firstIndex(of: s.codecFamily) ?? policy.families.count
        }
        return inTier.min { a, b in
            let ra = rank(a), rb = rank(b)
            return ra != rb ? ra < rb : a.bandwidth > b.bandwidth
        }
    }

    /// The audio representation to cache: the one the task already uses, else the best AAC track (192K > 132K > 64K).
    /// Dolby and Hi-Res tracks are left out: they do not go into a plain MP4.
    static func audio(_ info: PlayInfo, keeping id: Int = 0) -> DashStream? {
        let plain = info.audios.filter { !$0.isDolbyAudio && !$0.isFlacAudio }
        if id != 0, let same = plain.first(where: { $0.id == id }) { return same }
        return plain.max { a, b in a.id != b.id ? a.id < b.id : a.bandwidth < b.bandwidth }
    }

    /// Bytes a representation of `bitrate` bits per second takes over `duration` seconds.
    static func bytes(bitrate: Int, duration: Double) -> Int64 {
        guard bitrate > 0, duration.isFinite, duration > 0 else { return 0 }
        return Int64(Double(bitrate) / 8 * duration)
    }
}

// MARK: - The sheet's quality list

/// One row of 清晰度 in the 缓存 sheet.
struct OfflineQualityOption: Identifiable, Hashable {
    var qn: Int
    var title: String
    var needLogin = false
    var needVip = false
    /// The account gets a file of this tier that can be cached (false: 大会员 / 登录 is missing, or the tier only
    /// comes in a codec that cannot be cached).
    var available = true
    /// How it would be downloaded.
    var container: OfflineContainer = .progressive
    /// Bits per second of video + audio where playurl told them (0 = unknown): the size is this times the length.
    var bitrate = 0
    /// The file size the server gave for the part the sheet was opened on (0 = not asked or not given).
    var exactBytes: Int64 = 0

    var id: Int { qn }

    /// Bytes for a part of `duration` seconds, and whether that is the server's own figure.
    func size(duration: Double) -> (bytes: Int64, exact: Bool) {
        if exactBytes > 0 { return (exactBytes, true) }
        return (OfflineStreamPicker.bytes(bitrate: bitrate, duration: duration), false)
    }
}

enum OfflineQualityPlan {
    /// Tiers the html5 MP4 comes in.
    static let progressiveTiers: Set<Int> = [80, 64, 32, 16]

    /// The progressive MP4 is what a task of this tier asks for first.
    static func prefersProgressive(quality: Int, isPGC: Bool) -> Bool {
        !isPGC && progressiveTiers.contains(quality)
    }

    /// The tiers playurl lists for this part, best first, each with whether this account can cache it and how big
    /// it would be. `info` is the DASH answer (nil when it could not be asked: the MP4 tiers are offered blind).
    static func options(from info: PlayInfo?, isPGC: Bool, policy: OfflineCodecPolicy = .standard) -> [OfflineQualityOption] {
        guard let info, !info.qualities.isEmpty else {
            return isPGC ? [] : OfflineProgressiveSource.fallbackQualities.map {
                OfflineQualityOption(qn: $0.qn, title: $0.title, needLogin: $0.needLogin, needVip: $0.needVip)
            }
        }
        let audio = OfflineStreamPicker.audio(info)?.bandwidth ?? 0
        var seen = Set<Int>()
        let listed = info.qualities.filter { $0.qn > 0 && seen.insert($0.qn).inserted }.sorted { $0.qn > $1.qn }
        return listed.map { quality in
            let stream = info.videos.filter { $0.id == quality.qn && policy.allows($0) }
                .max { $0.bandwidth < $1.bandwidth }
            let progressive = prefersProgressive(quality: quality.qn, isPGC: isPGC)
            // An answer without DASH (old uploads) still has its MP4 tiers.
            let reachable = stream != nil || (progressive && (info.videos.isEmpty || info.videos.contains { $0.id >= quality.qn }))
            return OfflineQualityOption(qn: quality.qn, title: quality.title, needLogin: quality.needLogin,
                                        needVip: quality.needVip, available: reachable,
                                        container: progressive ? .progressive : .dash,
                                        bitrate: stream.map { $0.bandwidth + audio } ?? 0)
        }
    }

    /// The tier to preselect: the highest usable one at or below `preferred`, else the lowest usable one.
    static func defaultQuality(_ options: [OfflineQualityOption], preferred: Int,
                               usable: (OfflineQualityOption) -> Bool) -> Int? {
        let tiers = options.filter(usable).map(\.qn).sorted(by: >)
        return tiers.first { $0 <= preferred } ?? tiers.last
    }

    /// Bytes for parts of these lengths at `option`'s bit rate; where the server gave one part's real size, the
    /// others follow its rate. 0 = unknown.
    static func estimate(_ option: OfflineQualityOption, durations: [Double], sheetDuration: Double) -> Int64 {
        let total = durations.reduce(0) { $0 + max(0, $1) }
        guard total > 0 else { return 0 }
        if option.exactBytes > 0, sheetDuration > 0 {
            return Int64(Double(option.exactBytes) / sheetDuration * total)
        }
        return OfflineStreamPicker.bytes(bitrate: option.bitrate, duration: total)
    }
}

// MARK: - Resolving a task's files

/// Asks playurl what to download for a task. The two requests are injected, so the choice is testable.
struct OfflineSourceResolver {
    /// The html5 MP4 answer for a tier (`durl`), and the DASH answer with every tier of the account.
    var progressive: (_ task: OfflineTask, _ quality: Int) async throws -> PlayInfo
    var dash: (_ task: OfflineTask) async throws -> PlayInfo
    var policy = OfflineCodecPolicy.standard

    /// - A task with bytes on disk goes on with the files they belong to.
    /// - An ordinary video up to 1080P: the MP4, unless it comes in a lower tier than DASH has, or not at all.
    /// - Above 1080P, 720P60 and 番剧: DASH. A video that turns out to have nothing above 1080P takes the MP4.
    func resolve(_ task: OfflineTask) async throws -> OfflineSource {
        let isPGC = task.epId > 0
        let begun = !task.written.isEmpty || !task.audioWritten.isEmpty
        if begun, task.container == .dash { return try await dashSource(task) }
        if begun || OfflineQualityPlan.prefersProgressive(quality: task.requestedQuality, isPGC: isPGC) {
            do {
                let source = try await progressiveSource(task, quality: task.requestedQuality)
                if begun || source.quality >= task.requestedQuality { return source }
                // The MP4 is a lower tier than asked for: DASH may have the real one.
                if let better = try? await dashSource(task), better.quality > source.quality { return better }
                return source
            } catch OfflineDownloadError.noSource {
                return try await dashSource(task)
            }
        }
        let source = try await dashSource(task)
        if !isPGC, OfflineQualityPlan.progressiveTiers.contains(source.quality),
           let plain = try? await progressiveSource(task, quality: source.quality), plain.quality == source.quality {
            return plain
        }
        return source
    }

    private func progressiveSource(_ task: OfflineTask, quality: Int) async throws -> OfflineSource {
        let info = try await progressive(task, min(quality, OfflineProgressiveSource.maxQuality))
        try Self.checkPlayable(info)
        var source = try OfflineProgressiveSource.source(from: info)
        source.estimatedBytes = info.durl.first?.size ?? 0
        source.accountPosition = Self.accountPosition(info, task: task)
        return source
    }

    private func dashSource(_ task: OfflineTask) async throws -> OfflineSource {
        let info = try await dash(task)
        try Self.checkPlayable(info)
        return try Self.dashSource(from: info, task: task, policy: policy)
    }

    static func checkPlayable(_ info: PlayInfo) throws {
        if info.isDRM { throw OfflineDownloadError.noSource }
        if info.isPreview || info.isTrial { throw OfflineDownloadError.previewOnly }
    }

    /// The representations of a DASH answer a task downloads.
    static func dashSource(from info: PlayInfo, task: OfflineTask, policy: OfflineCodecPolicy = .standard) throws -> OfflineSource {
        guard let video = OfflineStreamPicker.video(info, requested: task.requestedQuality, policy: policy,
                                                    keeping: task.container == .dash ? task.videoCodec : "") else {
            throw OfflineDownloadError.noSource
        }
        let audio = OfflineStreamPicker.audio(info, keeping: task.container == .dash ? task.audioId : 0)
        let urls = video.allURLs.map(\.biliHTTPS).filter { !$0.isEmpty }.btrDeduped()
        guard !urls.isEmpty else { throw OfflineDownloadError.noSource }
        let title = info.qualities.first { $0.qn == video.id }?.title ?? VideoQuality.title(for: video.id)
        var source = OfflineSource(urls: urls, quality: video.id, qualityTitle: title, container: .dash)
        source.audioURLs = (audio?.allURLs ?? []).map(\.biliHTTPS).filter { !$0.isEmpty }.btrDeduped()
        source.videoCodec = video.codecFamily
        source.audioId = audio?.id ?? 0
        let duration = info.duration > 0 ? info.duration : task.duration
        source.estimatedBytes = OfflineStreamPicker.bytes(bitrate: video.bandwidth + (audio?.bandwidth ?? 0),
                                                          duration: duration)
        source.accountPosition = accountPosition(info, task: task)
        return source
    }

    /// The account's own progress in this part, unless it is at the very start or end.
    static func accountPosition(_ info: PlayInfo, task: OfflineTask) -> Double {
        guard info.lastPlayCid == task.cid || (info.lastPlayCid == 0 && task.epId > 0) else { return 0 }
        let t = info.lastPlayTime
        let total = info.duration > 0 ? info.duration : task.duration
        guard t.isFinite, t >= 5, total <= 0 || t < total - 5 else { return 0 }
        return t
    }
}

extension OfflineSourceResolver {
    /// playurl of the signed-in account.
    static var live: OfflineSourceResolver {
        OfflineSourceResolver(
            progressive: { task, quality in
                do {
                    return try await VideoAPI.progressivePlayInfo(aid: task.aid, bvid: task.bvid, cid: task.cid, qn: quality)
                } catch let error as BiliError {
                    // "No such file" (an answer without `durl`), unlike a request that failed.
                    if case .other = error { throw OfflineDownloadError.noSource }
                    throw error
                }
            },
            dash: { task in try await dashPlayInfo(for: task) })
    }

    /// The DASH answer with every tier the account may play (the player's own request).
    static func dashPlayInfo(for task: OfflineTask) async throws -> PlayInfo {
        if task.epId > 0 {
            return try await VideoAPI.pgcPlayInfo(epId: task.epId, cid: task.cid, qn: task.requestedQuality,
                                                  aid: task.aid, bvid: task.bvid, seasonId: task.seasonId)
        }
        return try await VideoAPI.playInfo(aid: task.aid, bvid: task.bvid, cid: task.cid, qn: task.requestedQuality)
    }
}

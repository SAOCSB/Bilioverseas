import XCTest
@testable import BiliCore

// 离线缓存 beyond the single-file download: which stream a 清晰度 means, what the cache sheet lists, how cached parts
// are grouped and what plays next, the stored danmaku, the play records and their later report to the account, the
// network hold, a DASH pair going through the manager (FakeMediaClient CDN, a stand-in for the AVFoundation merge),
// and how the download threads are shared by the files downloading at once.

private let libHostA = "upos-sz-mirrorali.bilivideo.com"
private let libHostB = "upos-sz-mirrorhw.bilivideo.com"

private func mediaURL(_ name: String) -> String {
    "https://\(libHostA)/upgcxcode/00/00/1/\(name)?deadline=4000000000&os=x"
}

private func videoStream(_ id: Int, codecs: String = "avc1.640032", bandwidth: Int = 1_000_000) -> DashStream {
    DashStream(kind: .video, id: id, baseURL: mediaURL("v-\(id)-\(codecs.prefix(4)).m4s"), bandwidth: bandwidth,
               codecs: codecs)
}

private func audioStream(_ id: Int, bandwidth: Int = 128_000, codecs: String = "mp4a.40.2") -> DashStream {
    DashStream(kind: .audio, id: id, baseURL: mediaURL("a-\(id).m4s"), bandwidth: bandwidth, codecs: codecs)
}

private func plainInfo(quality: Int, size: Int64 = 5000) -> PlayInfo {
    var info = PlayInfo()
    info.quality = quality
    info.durl = [ProgressiveSegment(order: 1, url: mediaURL("plain-\(quality).mp4"), size: size)]
    return info
}

private func dashInfo(_ videos: [DashStream], audios: [DashStream] = [audioStream(30280)], duration: Double = 100) -> PlayInfo {
    var info = PlayInfo()
    info.videos = videos
    info.audios = audios
    info.duration = duration
    return info
}

private func cacheTask(aid: Int64 = 1, cid: Int64 = 2, quality: Int = 80, duration: Double = 100) -> OfflineTask {
    var task = OfflineTask(aid: aid, bvid: "BV\(aid)", cid: cid, title: "视频\(aid)")
    task.requestedQuality = quality
    task.duration = duration
    return task
}

/// A part already in the cache.
private func cached(_ id: String, aid: Int64, page: Int = 1, group: String = "", groupTitle: String = "",
                    order: Int = 0, title: String = "标题", bytes: Int64 = 100) -> OfflineTask {
    var task = OfflineTask(aid: aid, bvid: "BV\(aid)", cid: aid * 10 + Int64(page), title: title)
    task.id = id
    task.page = page
    task.state = .completed
    task.totalBytes = bytes
    task.duration = 100
    task.groupID = group
    task.groupTitle = groupTitle
    task.groupOrder = order
    task.completedAt = Date(timeIntervalSince1970: 1_800_000_000)
    return task
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Int] = [:]

    func hit(_ key: String) {
        lock.lock()
        values[key, default: 0] += 1
        lock.unlock()
    }

    subscript(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return values[key] ?? 0
    }
}

private func eventually(_ timeout: Double = 5, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while !condition() && Date() < end { try? await Task.sleep(nanoseconds: 5_000_000) }
}

// MARK: - Streams

final class OfflineStreamPickerTests: XCTestCase {
    func testTakesTheRequestedTierInAVC() {
        let info = dashInfo([videoStream(80, bandwidth: 2_000_000), videoStream(80, codecs: "hev1.1.6.L120.90"),
                             videoStream(64)])
        let picked = OfflineStreamPicker.video(info, requested: 80)
        XCTAssertEqual(picked?.id, 80)
        XCTAssertEqual(picked?.codecFamily, "avc")
    }

    func testGoesDownToTheNextTierAndUpOnlyWhenNothingIsLower() {
        let info = dashInfo([videoStream(64), videoStream(32)])
        XCTAssertEqual(OfflineStreamPicker.video(info, requested: 80)?.id, 64)
        XCTAssertEqual(OfflineStreamPicker.video(info, requested: 16)?.id, 32)
    }

    func testLeavesOutHDRTiersAndCodecsTheFileCannotHold() {
        // 4K only in HEVC, HDR also in AVC: neither can be cached, 1080P is what is left.
        let info = dashInfo([videoStream(125), videoStream(120, codecs: "hev1.1.6.L153.90"), videoStream(80)])
        XCTAssertEqual(OfflineStreamPicker.video(info, requested: 127)?.id, 80)
        XCTAssertNil(OfflineStreamPicker.video(dashInfo([videoStream(120, codecs: "av01.0.12M.08")]), requested: 120))
    }

    func testAResumedTaskKeepsItsCodec() {
        let policy = OfflineCodecPolicy(families: ["avc", "hevc"])
        let info = dashInfo([videoStream(80), videoStream(80, codecs: "hev1.1.6.L120.90")])
        XCTAssertEqual(OfflineStreamPicker.video(info, requested: 80, policy: policy)?.codecFamily, "avc")
        XCTAssertEqual(OfflineStreamPicker.video(info, requested: 80, policy: policy, keeping: "hevc")?.codecFamily, "hevc")
    }

    func testTheHigherBitrateWinsWithinACodec() {
        let info = dashInfo([videoStream(80, bandwidth: 1_000_000), videoStream(80, bandwidth: 2_500_000)])
        XCTAssertEqual(OfflineStreamPicker.video(info, requested: 80)?.bandwidth, 2_500_000)
    }

    func testAudioIsTheBestPlainTrackOrTheOneBegun() {
        let info = dashInfo([videoStream(80)], audios: [audioStream(30216, bandwidth: 64_000), audioStream(30280, bandwidth: 192_000),
                                                         audioStream(30232), audioStream(30250, codecs: "ec-3"),
                                                         audioStream(30251, codecs: "fLaC")])
        XCTAssertEqual(OfflineStreamPicker.audio(info)?.id, 30280)
        XCTAssertEqual(OfflineStreamPicker.audio(info, keeping: 30232)?.id, 30232)
        XCTAssertEqual(OfflineStreamPicker.audio(info, keeping: 30250)?.id, 30280, "Dolby is never kept")
        XCTAssertNil(OfflineStreamPicker.audio(dashInfo([videoStream(80)], audios: [])))
    }

    func testBytesFromBitrate() {
        XCTAssertEqual(OfflineStreamPicker.bytes(bitrate: 8_000_000, duration: 10), 10_000_000)
        XCTAssertEqual(OfflineStreamPicker.bytes(bitrate: 0, duration: 10), 0)
        XCTAssertEqual(OfflineStreamPicker.bytes(bitrate: 8_000_000, duration: .nan), 0)
        XCTAssertEqual(OfflineStreamPicker.bytes(bitrate: 8_000_000, duration: -1), 0)
    }
}

// MARK: - 清晰度

final class OfflineQualityPlanTests: XCTestCase {
    private func accountAnswer() -> PlayInfo {
        var info = dashInfo([videoStream(120, bandwidth: 8_000_000), videoStream(116, bandwidth: 4_000_000),
                             videoStream(80, bandwidth: 2_000_000), videoStream(80, codecs: "hev1.1.6.L120.90", bandwidth: 900_000),
                             videoStream(64, bandwidth: 1_000_000)])
        var vip = QualityOption(qn: 120, title: "4K 超清")
        vip.needVip = true
        info.qualities = [vip, QualityOption(qn: 116, title: "1080P 60帧"), QualityOption(qn: 80, title: "1080P 高清"),
                          QualityOption(qn: 64, title: "720P 准高清"), QualityOption(qn: 32, title: "480P 标清"),
                          QualityOption(qn: 16, title: "360P 流畅")]
        return info
    }

    func testOptionsFollowWhatTheAccountIsOffered() {
        let options = OfflineQualityPlan.options(from: accountAnswer(), isPGC: false)
        XCTAssertEqual(options.map(\.qn), [120, 116, 80, 64, 32, 16])
        XCTAssertEqual(options.map(\.container), [.dash, .dash, .progressive, .progressive, .progressive, .progressive])
        XCTAssertTrue(options.allSatisfy(\.available))
        XCTAssertTrue(options[0].needVip)
        // Video (the AVC one: that is what would be stored) plus audio.
        XCTAssertEqual(options[2].bitrate, 2_000_000 + 128_000)
        XCTAssertEqual(options[4].bitrate, 0, "no stream listed for 480P: size unknown until it is asked for")
    }

    func testATierOnlyInHDROrHEVCCannotBeCached() {
        var info = dashInfo([videoStream(126, codecs: "dvh1.08.06"), videoStream(125, codecs: "hev1.2.4.L153.90"),
                             videoStream(120, codecs: "hev1.1.6.L153.90"), videoStream(80)])
        info.qualities = [QualityOption(qn: 126, title: "杜比视界"), QualityOption(qn: 125, title: "HDR 真彩"),
                          QualityOption(qn: 120, title: "4K 超清"), QualityOption(qn: 80, title: "1080P 高清")]
        let options = OfflineQualityPlan.options(from: info, isPGC: false)
        XCTAssertEqual(options.map(\.available), [false, false, false, true])
    }

    func testBangumiIsAlwaysDash() {
        let options = OfflineQualityPlan.options(from: accountAnswer(), isPGC: true)
        XCTAssertTrue(options.allSatisfy { $0.container == .dash })
        // 480P / 360P have no stream in this answer and no single-file fallback for a bangumi.
        XCTAssertEqual(options.filter(\.available).map(\.qn), [120, 116, 80, 64])
    }

    func testWithoutAnAnswerTheSingleFileTiersAreOffered() {
        XCTAssertEqual(OfflineQualityPlan.options(from: nil, isPGC: false).map(\.qn), [80, 64, 32, 16])
        XCTAssertTrue(OfflineQualityPlan.options(from: nil, isPGC: true).isEmpty)
        XCTAssertEqual(OfflineQualityPlan.options(from: PlayInfo(), isPGC: false).map(\.qn), [80, 64, 32, 16])
    }

    func testRepeatedAndEmptyTiersAreDropped() {
        var info = dashInfo([videoStream(80)])
        info.qualities = [QualityOption(qn: 80, title: "1080P 高清"), QualityOption(qn: 0, title: "自动"),
                          QualityOption(qn: 80, title: "1080P 高清")]
        XCTAssertEqual(OfflineQualityPlan.options(from: info, isPGC: false).map(\.qn), [80])
    }

    func testDefaultIsTheRememberedTierOrTheNextUsableBelow() {
        let options = OfflineQualityPlan.options(from: accountAnswer(), isPGC: false)
        XCTAssertEqual(OfflineQualityPlan.defaultQuality(options, preferred: 116) { _ in true }, 116)
        XCTAssertEqual(OfflineQualityPlan.defaultQuality(options, preferred: 112) { _ in true }, 80)
        XCTAssertEqual(OfflineQualityPlan.defaultQuality(options, preferred: 120) { !$0.needVip }, 116)
        XCTAssertEqual(OfflineQualityPlan.defaultQuality(options, preferred: 6) { _ in true }, 16)
        XCTAssertNil(OfflineQualityPlan.defaultQuality(options, preferred: 80) { _ in false })
    }

    func testSizeIsExactWhenKnownAndABitrateEstimateOtherwise() {
        var option = OfflineQualityOption(qn: 80, title: "1080P 高清", bitrate: 8_000_000)
        XCTAssertEqual(option.size(duration: 10).bytes, 10_000_000)
        XCTAssertFalse(option.size(duration: 10).exact)
        option.exactBytes = 1234
        XCTAssertEqual(option.size(duration: 10).bytes, 1234)
        XCTAssertTrue(option.size(duration: 10).exact)
    }

    func testEstimateForASelection() {
        var option = OfflineQualityOption(qn: 80, title: "1080P 高清", bitrate: 8_000_000)
        XCTAssertEqual(OfflineQualityPlan.estimate(option, durations: [10, -5, 20], sheetDuration: 10), 30_000_000)
        XCTAssertEqual(OfflineQualityPlan.estimate(option, durations: [], sheetDuration: 10), 0)
        // The open video's exact size, scaled by length for the others.
        option.exactBytes = 1000
        XCTAssertEqual(OfflineQualityPlan.estimate(option, durations: [100, 200], sheetDuration: 100), 3000)
    }
}

// MARK: - Which file a task gets

final class OfflineSourceResolverTests: XCTestCase {
    private func resolver(plain: @escaping (Int) throws -> PlayInfo, dash: @escaping () throws -> PlayInfo,
                          calls: CallCounter) -> OfflineSourceResolver {
        OfflineSourceResolver(
            progressive: { _, quality in
                calls.hit("plain")
                calls.hit("plain\(quality)")
                return try plain(quality)
            },
            dash: { _ in
                calls.hit("dash")
                return try dash()
            })
    }

    func testTheSingleFileIsUsedWhenItComesInTheRequestedTier() async throws {
        let calls = CallCounter()
        let source = try await resolver(plain: { plainInfo(quality: $0) }, dash: { dashInfo([videoStream(80)]) }, calls: calls)
            .resolve(cacheTask(quality: 80))
        XCTAssertEqual(source.container, .progressive)
        XCTAssertEqual(source.quality, 80)
        XCTAssertEqual(source.estimatedBytes, 5000)
        XCTAssertTrue(source.audioURLs.isEmpty)
        XCTAssertEqual(calls["dash"], 0)
    }

    func testDashTakesOverWhenTheSingleFileComesLower() async throws {
        let calls = CallCounter()
        let source = try await resolver(plain: { _ in plainInfo(quality: 32) },
                                        dash: { dashInfo([videoStream(80, bandwidth: 2_000_000), videoStream(32)]) }, calls: calls)
            .resolve(cacheTask(quality: 80))
        XCTAssertEqual(source.container, .dash)
        XCTAssertEqual(source.quality, 80)
        XCTAssertEqual(source.videoCodec, "avc")
        XCTAssertEqual(source.audioId, 30280)
        XCTAssertFalse(source.audioURLs.isEmpty)
        XCTAssertEqual(source.estimatedBytes, OfflineStreamPicker.bytes(bitrate: 2_128_000, duration: 100))
    }

    func testTheLowerSingleFileStaysWhenDashIsNoBetter() async throws {
        let calls = CallCounter()
        let source = try await resolver(plain: { _ in plainInfo(quality: 32) }, dash: { dashInfo([videoStream(32)]) }, calls: calls)
            .resolve(cacheTask(quality: 80))
        XCTAssertEqual(source.container, .progressive)
        XCTAssertEqual(source.quality, 32)
    }

    func testDashWhenThereIsNoSingleFile() async throws {
        let calls = CallCounter()
        let source = try await resolver(plain: { _ in throw OfflineDownloadError.noSource },
                                        dash: { dashInfo([videoStream(64)]) }, calls: calls)
            .resolve(cacheTask(quality: 64))
        XCTAssertEqual(source.container, .dash)
        XCTAssertEqual(source.quality, 64)
    }

    func testAbove1080PGoesStraightToDash() async throws {
        let calls = CallCounter()
        let source = try await resolver(plain: { plainInfo(quality: $0) },
                                        dash: { dashInfo([videoStream(120), videoStream(80)]) }, calls: calls)
            .resolve(cacheTask(quality: 120))
        XCTAssertEqual(source.container, .dash)
        XCTAssertEqual(source.quality, 120)
        XCTAssertEqual(calls["plain"], 0)
    }

    func testATierTheAccountDoesNotGetFallsBackToTheSingleFileOfWhatItDoes() async throws {
        // 4K asked without 大会员: the answer stops at 1080P, which the one-file MP4 serves as well.
        let calls = CallCounter()
        let source = try await resolver(plain: { plainInfo(quality: $0) }, dash: { dashInfo([videoStream(80)]) }, calls: calls)
            .resolve(cacheTask(quality: 120))
        XCTAssertEqual(source.container, .progressive)
        XCTAssertEqual(source.quality, 80)
        XCTAssertEqual(calls["plain80"], 1)
    }

    func testBangumiNeverAsksForTheSingleFile() async throws {
        let calls = CallCounter()
        var task = cacheTask(quality: 80)
        task.epId = 77
        let source = try await resolver(plain: { plainInfo(quality: $0) }, dash: { dashInfo([videoStream(80)]) }, calls: calls)
            .resolve(task)
        XCTAssertEqual(source.container, .dash)
        XCTAssertEqual(calls["plain"], 0)
    }

    func testABegunTaskKeepsItsKindOfFile() async throws {
        let calls = CallCounter()
        var begunDash = cacheTask(quality: 80)
        begunDash.container = .dash
        begunDash.videoCodec = "avc"
        begunDash.audioId = 30232
        begunDash.written.insert(ByteRange(start: 0, end: 9))
        let again = try await resolver(plain: { plainInfo(quality: $0) },
                                       dash: { dashInfo([videoStream(80)], audios: [audioStream(30280), audioStream(30232)]) },
                                       calls: calls).resolve(begunDash)
        XCTAssertEqual(again.container, .dash)
        XCTAssertEqual(again.audioId, 30232, "the audio already on disk")
        XCTAssertEqual(calls["plain"], 0)

        var begunPlain = cacheTask(quality: 80)
        begunPlain.written.insert(ByteRange(start: 0, end: 9))
        let plain = try await resolver(plain: { _ in plainInfo(quality: 64) }, dash: { dashInfo([videoStream(80)]) },
                                       calls: calls).resolve(begunPlain)
        XCTAssertEqual(plain.container, .progressive, "its bytes are those of the single file")
        XCTAssertEqual(plain.quality, 64)
    }

    func testPreviewsAndProtectedVideosAreRefused() async {
        let calls = CallCounter()
        var preview = dashInfo([videoStream(120)])
        preview.isPreview = true
        do {
            _ = try await resolver(plain: { plainInfo(quality: $0) }, dash: { preview }, calls: calls).resolve(cacheTask(quality: 120))
            XCTFail("a preview must not be cached")
        } catch OfflineDownloadError.previewOnly {
        } catch {
            XCTFail("unexpected \(error)")
        }
        var drm = dashInfo([videoStream(120)])
        drm.isDRM = true
        do {
            _ = try await resolver(plain: { plainInfo(quality: $0) }, dash: { drm }, calls: calls).resolve(cacheTask(quality: 120))
            XCTFail("a protected video must not be cached")
        } catch OfflineDownloadError.noSource {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testNothingUsableIsNoSource() {
        XCTAssertThrowsError(try OfflineSourceResolver.dashSource(from: dashInfo([videoStream(120, codecs: "hev1.1.6.L153.90")]),
                                                                  task: cacheTask(quality: 120)))
    }

    func testAccountPositionIsTakenOnlyForThisPartAndAwayFromTheEnds() {
        let task = cacheTask(cid: 2, duration: 100)
        var info = PlayInfo()
        info.duration = 100
        info.lastPlayCid = 2
        info.lastPlayTime = 42
        XCTAssertEqual(OfflineSourceResolver.accountPosition(info, task: task), 42)
        info.lastPlayTime = 3
        XCTAssertEqual(OfflineSourceResolver.accountPosition(info, task: task), 0)
        info.lastPlayTime = 97
        XCTAssertEqual(OfflineSourceResolver.accountPosition(info, task: task), 0)
        info.lastPlayTime = 42
        info.lastPlayCid = 3
        XCTAssertEqual(OfflineSourceResolver.accountPosition(info, task: task), 0, "another part's position")
        info.lastPlayCid = 0
        XCTAssertEqual(OfflineSourceResolver.accountPosition(info, task: task), 0)
        var episode = task
        episode.epId = 9
        XCTAssertEqual(OfflineSourceResolver.accountPosition(info, task: episode), 42, "a bangumi answer names no cid")
    }
}

// MARK: - Stored danmaku

final class OfflineDanmakuStoreTests: XCTestCase {
    private func item(_ id: Int64, _ time: Double, _ text: String) -> DanmakuItem {
        DanmakuItem(id: id, time: time, content: text)
    }

    func testFileRoundTrip() throws {
        var fancy = DanmakuItem(id: 7, time: 12.5, mode: 5, fontSize: 18, color: 0xFF0000, midHash: "abc", content: "顶部弹幕")
        fancy.ctime = 1_700_000_000
        fancy.weight = 9
        fancy.pool = 1
        fancy.attr = 4
        fancy.colorful = 60001
        fancy.likeCount = 12
        let file = OfflineDanmakuFile(cid: 44, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), isClosed: false,
                                      items: [item(1, 0.5, "第一条"), fancy])
        let decoded = try XCTUnwrap(OfflineDanmakuFile.decode(try file.encoded()))
        XCTAssertEqual(decoded, file)
        XCTAssertNil(OfflineDanmakuFile.decode(Data("not json".utf8)))
    }

    func testWriteAndRead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("task").appendingPathComponent(OfflineStorageLayout.danmakuName)
        let file = OfflineDanmakuFile(cid: 44, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), items: [item(1, 1, "a")])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try file.write(to: url)
        XCTAssertEqual(OfflineDanmakuFile.read(url), file)
        XCTAssertNil(OfflineDanmakuFile.read(dir.appendingPathComponent("missing.json")))
    }

    func testFetchWalksEverySegmentOfTheLength() async {
        let calls = CallCounter()
        let expected = DanmakuSegment.count(forDuration: 800)
        XCTAssertGreaterThan(expected, 1)
        let file = await OfflineDanmakuFetcher.fetch(cid: 9, duration: 800, segment: { index in
            calls.hit("segment")
            // The same danmaku at a segment's edge comes twice; id 0 (no id) is never taken for a repeat.
            return DanmakuSegmentReply(items: [DanmakuItem(id: Int64(index), time: Double(index), content: "s\(index)"),
                                               DanmakuItem(id: 1, time: 1, content: "s1"),
                                               DanmakuItem(id: 0, time: 2, content: "anonymous")])
        }, whole: nil)
        XCTAssertEqual(calls["segment"], expected)
        XCTAssertEqual(file?.cid, 9)
        XCTAssertEqual(file?.items.filter { $0.id == 1 }.count, 1)
        XCTAssertEqual(file?.items.filter { $0.id == 0 }.count, expected)
        XCTAssertEqual(Set(file?.items.map(\.id) ?? []), Set([0] + (1...expected).map(Int64.init)))
    }

    func testClosedDanmakuIsStoredAsClosedAndEmpty() async {
        let file = await OfflineDanmakuFetcher.fetch(cid: 9, duration: 800, segment: { _ in
            DanmakuSegmentReply(items: [], state: 1)
        }, whole: nil)
        XCTAssertEqual(file?.isClosed, true)
        XCTAssertEqual(file?.items.count, 0)
    }

    func testAFailingSegmentFallsBackToTheWholeListOrFails() async {
        let whole = await OfflineDanmakuFetcher.fetch(cid: 9, duration: 800, segment: { index in
            if index == 2 { throw OfflineDownloadError.noSource }
            return DanmakuSegmentReply(items: [DanmakuItem(id: 5, time: 1, content: "seg")])
        }, whole: { [DanmakuItem(id: 8, time: 3, content: "xml"), DanmakuItem(id: 9, time: 4, content: "xml2")] })
        XCTAssertEqual(whole?.items.map(\.id), [8, 9])
        let none = await OfflineDanmakuFetcher.fetch(cid: 9, duration: 800, segment: { _ in throw OfflineDownloadError.noSource },
                                                     whole: nil)
        XCTAssertNil(none)
    }

    func testUnknownLengthStopsAtTheFirstEmptySegment() async {
        let calls = CallCounter()
        let file = await OfflineDanmakuFetcher.fetch(cid: 9, duration: 0, segment: { index in
            calls.hit("segment")
            return DanmakuSegmentReply(items: index <= 2 ? [DanmakuItem(id: Int64(index), time: 1, content: "x")] : [])
        }, whole: nil)
        XCTAssertEqual(calls["segment"], 3)
        XCTAssertEqual(file?.items.count, 2)
    }
}

// MARK: - What the cache sheet lists

final class OfflineCandidatesTests: XCTestCase {
    private func detail(pages: [VideoPart] = []) -> VideoDetail {
        var detail = VideoDetail()
        detail.aid = 100
        detail.bvid = "BV100"
        detail.cid = 1000
        detail.title = "正片"
        detail.duration = 300
        detail.owner = UserBrief(mid: 7, name: "UP主")
        detail.pages = pages
        return detail
    }

    private func episode(_ aid: Int64, cid: Int64? = nil, pages: Int = 1, owner: String = "") -> UgcEpisode {
        var episode = UgcEpisode()
        episode.aid = aid
        episode.bvid = "BV\(aid)"
        episode.cid = cid ?? aid * 10
        episode.title = "第\(aid)个"
        episode.duration = 60
        episode.pageCount = pages
        episode.ownerName = owner
        return episode
    }

    func testASingleVideoIsOneCandidate() {
        let sections = OfflineCandidates.sections(for: detail(), currentCid: 0)
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections[0].title, "当前视频")
        XCTAssertEqual(sections[0].items.count, 1)
        let only = sections[0].items[0]
        XCTAssertTrue(only.isCurrent)
        XCTAssertEqual(only.label, "正片")
        XCTAssertEqual(only.index, "")
        XCTAssertEqual(only.task.cid, 1000)
        XCTAssertEqual(only.task.groupID, "")
        XCTAssertEqual(only.duration, 300)
    }

    func testEveryPartOfAMultiPartVideo() {
        let pages = [VideoPart(cid: 1000, page: 1, part: "开场", duration: 100), VideoPart(cid: 1001, page: 2, part: "", duration: 120),
                     VideoPart(cid: 1002, page: 3, part: "结尾", duration: 80)]
        let sections = OfflineCandidates.sections(for: detail(pages: pages), currentCid: 1001)
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections[0].title, "选择分P")
        XCTAssertEqual(sections[0].items.map(\.index), ["P1", "P2", "P3"])
        XCTAssertEqual(sections[0].items.map(\.label), ["开场", "P2", "结尾"])
        XCTAssertEqual(sections[0].items.map(\.isCurrent), [false, true, false])
        XCTAssertEqual(Set(sections[0].items.map(\.id)).count, 3)
        XCTAssertEqual(sections[0].items.map(\.duration), [100, 120, 80])
    }

    func testACollectionListsItsOtherVideosInOrder() {
        var first = UgcSeasonSection()
        first.id = 1
        first.title = "正片"
        first.episodes = [episode(90), episode(100, cid: 1000), episode(110, pages: 3)]
        var second = UgcSeasonSection()
        second.id = 2
        second.title = "花絮"
        second.episodes = [episode(120, owner: "别人"), episode(130, cid: 0)]
        var season = UgcSeason()
        season.id = 555
        season.title = "合集名"
        season.sections = [first, second]
        var detail = detail()
        detail.ugcSeason = season

        let sections = OfflineCandidates.sections(for: detail, currentCid: 0)
        XCTAssertEqual(sections.map(\.title), ["当前视频", "合集 · 合集名 · 正片", "合集 · 合集名 · 花絮"])
        // The open video belongs to the collection too, at its own place.
        XCTAssertEqual(sections[0].items[0].task.groupID, "s555")
        XCTAssertEqual(sections[0].items[0].task.groupTitle, "合集名")
        XCTAssertEqual(sections[0].items[0].task.groupOrder, 1)
        // The others keep their number in the whole collection; the open one and one without a cid are left out.
        XCTAssertEqual(sections[1].items.map(\.index), ["1", "3"])
        XCTAssertEqual(sections[1].items.map(\.task.groupOrder), [0, 2])
        XCTAssertEqual(sections[2].items.map(\.index), ["4"])
        XCTAssertEqual(sections[2].items.map(\.task.groupOrder), [3])
        XCTAssertTrue(sections.dropFirst().flatMap(\.items).allSatisfy { $0.task.groupID == "s555" && !$0.isCurrent })
        XCTAssertNil(sections[1].items[0].morePartsOf)
        XCTAssertEqual(sections[1].items[1].morePartsOf?.aid, 110, "its parts are looked up when it is queued")
        XCTAssertEqual(sections[1].items[0].task.ownerName, "UP主")
        XCTAssertEqual(sections[2].items[0].task.ownerName, "别人")
        XCTAssertEqual(sections[1].items[0].duration, 60)
    }

    func testACollectionOfOneVideoIsJustThatVideo() {
        var only = UgcSeasonSection()
        only.id = 1
        only.episodes = [episode(100, cid: 1000)]
        var season = UgcSeason()
        season.id = 555
        season.title = "合集名"
        season.sections = [only]
        var detail = detail()
        detail.ugcSeason = season
        XCTAssertEqual(OfflineCandidates.sections(for: detail, currentCid: 0).count, 1)
    }

    func testPartsOfACollectionVideoStayInTheCollection() {
        var listed = cacheTask(aid: 110, cid: 1100)
        listed.groupID = "s555"
        listed.groupTitle = "合集名"
        listed.groupOrder = 2
        var other = VideoDetail()
        other.aid = 110
        other.bvid = "BV110"
        other.cid = 1100
        other.title = "多P视频"
        other.pages = [VideoPart(cid: 1100, page: 1, part: "上", duration: 10), VideoPart(cid: 1101, page: 2, part: "下", duration: 20)]
        let parts = OfflineCandidates.parts(of: other, like: listed)
        XCTAssertEqual(parts.map(\.cid), [1100, 1101])
        XCTAssertTrue(parts.allSatisfy { $0.groupID == "s555" && $0.groupTitle == "合集名" && $0.groupOrder == 2 })
        XCTAssertEqual(OfflineLibrary.playOrder(parts.reversed()).map(\.page), [1, 2])
    }

    func testABangumiSeasonListsItsFullEpisodes() {
        func ep(_ id: Int64, title: String, long: String = "", preview: Bool = false, cid: Int64? = nil) -> PGCEpisode {
            var episode = PGCEpisode()
            episode.epId = id
            episode.aid = id + 1000
            episode.bvid = "BVep\(id)"
            episode.cid = cid ?? id + 2000
            episode.title = title
            episode.longTitle = long
            episode.duration = 1440
            episode.isPreview = preview
            return episode
        }
        var season = PGCSeason()
        season.seasonId = 88
        season.title = "某番剧"
        season.cover = "season-cover"
        season.upInfo = UserBrief(mid: 3, name: "出品方")
        season.episodes = [ep(1, title: "1", long: "开始"), ep(2, title: "预告", preview: true), ep(3, title: "2", long: "继续"),
                           ep(4, title: "SP", long: "特别篇"), ep(5, title: "3", cid: 0)]
        let current = season.episodes[2]
        let sections = OfflineCandidates.sections(for: season, current: current)
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections[0].title, "选集")
        let items = sections[0].items
        XCTAssertEqual(items.map(\.task.epId), [1, 3, 4])
        XCTAssertEqual(items.map(\.index), ["1", "2", "3"], "a title that is no number gets its place in the list")
        XCTAssertEqual(items.map(\.label), ["开始", "继续", "特别篇"])
        XCTAssertEqual(items.map(\.isCurrent), [false, true, false])
        XCTAssertTrue(items.allSatisfy { $0.task.groupID == "pgc88" && $0.task.seasonId == 88 && $0.task.title == "某番剧" })
        XCTAssertEqual(items.map(\.task.groupOrder), [0, 1, 2])
        XCTAssertEqual(items.map(\.task.page), [1, 2, 3])
        XCTAssertEqual(items[0].task.cover, "season-cover")
        XCTAssertEqual(items[0].task.ownerName, "出品方")
        XCTAssertEqual(items[0].duration, 1440)
        XCTAssertTrue(OfflineCandidates.sections(for: PGCSeason(), current: nil).isEmpty)
    }
}

// MARK: - The cache as a library

final class OfflineLibraryTests: XCTestCase {
    func testGroupKey() {
        XCTAssertEqual(OfflineLibrary.groupKey(cached("a", aid: 1, group: "s9")), "s9")
        XCTAssertEqual(OfflineLibrary.groupKey(cached("a", aid: 1)), "v:BV1")
        var bare = cached("a", aid: 1)
        bare.bvid = ""
        XCTAssertEqual(OfflineLibrary.groupKey(bare), "v:av1")
        XCTAssertEqual(OfflineCandidates.groupID(ugcSeason: 0), "")
        XCTAssertEqual(OfflineCandidates.groupID(pgcSeason: 12), "pgc12")
    }

    func testPlayOrderIsTheCollectionsThenTheParts() {
        let tasks = [cached("c2", aid: 30, page: 2, group: "s9", order: 2), cached("a", aid: 50, group: "s9", order: 0),
                     cached("c1", aid: 30, page: 1, group: "s9", order: 2), cached("b", aid: 10, group: "s9", order: 1)]
        XCTAssertEqual(OfflineLibrary.playOrder(tasks).map(\.id), ["a", "b", "c1", "c2"])
    }

    func testGroupsKeepACollectionAndAVideosPartsTogether() {
        var newest = cached("solo2", aid: 7, page: 2, title: "多P")
        newest.completedAt = Date(timeIntervalSince1970: 1_900_000_000)
        var waiting = cached("pending", aid: 8)
        waiting.state = .waiting
        let tasks = [cached("s-b", aid: 2, group: "s9", groupTitle: "合集名", order: 1, bytes: 30),
                     cached("solo1", aid: 7, page: 1, title: "多P"), waiting,
                     cached("s-a", aid: 1, group: "s9", groupTitle: "合集名", order: 0, bytes: 20), newest]
        let groups = OfflineLibrary.groups(tasks)
        XCTAssertEqual(groups.map(\.id), ["v:BV7", "s9"], "the group cached last comes first")
        XCTAssertEqual(groups[0].tasks.map(\.id), ["solo1", "solo2"])
        XCTAssertFalse(groups[0].isSeries)
        XCTAssertEqual(groups[0].title, "多P")
        XCTAssertEqual(groups[1].tasks.map(\.id), ["s-a", "s-b"])
        XCTAssertTrue(groups[1].isSeries)
        XCTAssertEqual(groups[1].title, "合集名")
        XCTAssertEqual(groups[1].bytes, 50)
        XCTAssertEqual(groups[1].watchedCount, 0)
    }

    func testVideosCachedAloneShareAShelfInTheList() {
        func at(_ task: OfflineTask, _ stamp: Double) -> OfflineTask {
            var t = task
            t.completedAt = Date(timeIntervalSince1970: stamp)
            return t
        }
        // Newest first: single A, single B, a 合集, a two-part video, single C.
        let tasks = [at(cached("a", aid: 1, title: "A"), 900), at(cached("b", aid: 2, title: "B"), 800),
                     at(cached("s1", aid: 3, group: "s9", groupTitle: "合集名", order: 0), 700),
                     at(cached("s2", aid: 4, group: "s9", groupTitle: "合集名", order: 1), 650),
                     at(cached("p1", aid: 5, page: 1, title: "多P"), 600), at(cached("p2", aid: 5, page: 2, title: "多P"), 590),
                     at(cached("c", aid: 6, title: "C"), 500)]
        let shelves = OfflineLibrary.shelves(tasks.shuffled())
        XCTAssertEqual(shelves.map { $0.tasks.map(\.id) }, [["a", "b"], ["s1", "s2"], ["p1", "p2"], ["c"]])
        XCTAssertEqual(shelves.map(OfflineLibrary.isAloneShelf), [true, false, false, true])
        XCTAssertEqual(shelves.map(\.title), ["", "合集名", "多P", ""])
        XCTAssertEqual(Set(shelves.map(\.id)).count, 4, "each its own section")
        XCTAssertEqual(shelves[0].bytes, 200)
        // Nothing is lost or shown twice.
        XCTAssertEqual(shelves.flatMap(\.tasks).map(\.id).sorted(), tasks.map(\.id).sorted())
        XCTAssertTrue(OfflineLibrary.shelves([]).isEmpty)
        // A 合集 of which one episode is cached keeps its own header.
        let one = OfflineLibrary.shelves([cached("s1", aid: 3, group: "s9", groupTitle: "合集名")])
        XCTAssertEqual(one.map(\.title), ["合集名"])
        XCTAssertFalse(OfflineLibrary.isAloneShelf(one[0]))
    }

    func testSiblingsAreTheCachedPartsOfTheSameGroup() {
        var waiting = cached("s-c", aid: 3, group: "s9", order: 2)
        waiting.state = .downloading
        let tasks = [cached("s-b", aid: 2, group: "s9", order: 1), cached("other", aid: 7), waiting,
                     cached("s-a", aid: 1, group: "s9", order: 0)]
        XCTAssertEqual(OfflineLibrary.siblings(of: tasks[0], in: tasks).map(\.id), ["s-a", "s-b"])
        XCTAssertEqual(OfflineLibrary.siblings(of: tasks[1], in: tasks).map(\.id), ["other"])
    }

    func testNextStopsAtTheEndUnlessTheListLoops() {
        let list = [cached("a", aid: 1), cached("b", aid: 2), cached("c", aid: 3)]
        XCTAssertEqual(OfflineLibrary.next(after: "a", in: list)?.id, "b")
        XCTAssertNil(OfflineLibrary.next(after: "c", in: list))
        XCTAssertEqual(OfflineLibrary.next(after: "c", in: list, wrapping: true)?.id, "a")
        XCTAssertNil(OfflineLibrary.next(after: "a", in: [list[0]], wrapping: true), "one part alone is replayed by the player")
        XCTAssertNil(OfflineLibrary.next(after: "gone", in: list, wrapping: true))
    }

    func testRecentlyPlayedIsNewestFirstAndShort() {
        var tasks = (1...5).map { cached("t\($0)", aid: Int64($0)) }
        for (i, stamp) in [300.0, 100, 500, 200].enumerated() { tasks[i].lastPlayedAt = Date(timeIntervalSince1970: stamp) }
        var unfinished = cached("dl", aid: 9)
        unfinished.state = .paused
        unfinished.lastPlayedAt = Date(timeIntervalSince1970: 900)
        XCTAssertEqual(OfflineLibrary.recentlyPlayed(tasks + [unfinished]).map(\.id), ["t3", "t1", "t4"])
        XCTAssertEqual(OfflineLibrary.recentlyPlayed(tasks, limit: 1).map(\.id), ["t3"])
    }

    func testResumeAndWatched() {
        var task = cached("a", aid: 1)
        task.lastPosition = 3
        XCTAssertEqual(task.resumePosition, 0, "a few seconds in is the beginning")
        task.lastPosition = 50
        XCTAssertEqual(task.resumePosition, 50)
        task.lastPosition = 97
        XCTAssertEqual(task.resumePosition, 0, "the last seconds are the end")
        task.watched = true
        task.lastPosition = 0
        XCTAssertTrue(task.isWatched)
        task.lastPosition = 50
        XCTAssertFalse(task.isWatched, "begun again")
        XCTAssertEqual(OfflineGroup(id: "g", title: "t", isSeries: false, tasks: [task]).watchedCount, 0)
    }

    func testQueueSummaryAddsUpWhatIsNotDone() {
        var running = cacheTask(aid: 1)
        running.state = .downloading
        running.totalBytes = 1000
        running.written.insert(ByteRange(start: 0, end: 499))
        var failed = cacheTask(aid: 2)
        failed.state = .failed
        failed.estimatedBytes = 3000
        let alone = OfflineQueueSummary(pending: [running], speeds: ["x": 100])
        XCTAssertEqual(alone.count, 1)
        XCTAssertEqual(alone.receivedBytes, 500)
        XCTAssertEqual(alone.expectedBytes, 1000)
        XCTAssertEqual(alone.progress, 0.5)
        XCTAssertEqual(alone.secondsLeft, 5)
        let both = OfflineQueueSummary(pending: [running, failed, cached("done", aid: 3)], speeds: [:])
        XCTAssertEqual(both.count, 2)
        XCTAssertEqual(both.failedCount, 1)
        XCTAssertEqual(both.expectedBytes, 4000)
        XCTAssertNil(both.secondsLeft)
        XCTAssertEqual(OfflineQueueSummary(pending: [], speeds: [:]).progress, 0)
    }
}

// MARK: - Network and history rules

final class OfflinePolicyTests: XCTestCase {
    private let wifi = OfflineNetworkState(isOnline: true, isMetered: false)
    private let cellular = OfflineNetworkState(isOnline: true, isMetered: true)
    private let none = OfflineNetworkState(isOnline: false, isMetered: false)

    func testDownloadsHoldWithoutNetworkAndOnMobileData() {
        XCTAssertNil(OfflineNetworkPolicy.hold(wifi, wifiOnly: true, allowMeteredOnce: false))
        XCTAssertEqual(OfflineNetworkPolicy.hold(none, wifiOnly: false, allowMeteredOnce: true), .offline)
        XCTAssertEqual(OfflineNetworkPolicy.hold(cellular, wifiOnly: true, allowMeteredOnce: false), .metered)
        XCTAssertNil(OfflineNetworkPolicy.hold(cellular, wifiOnly: true, allowMeteredOnce: true), "「仍然下载」")
        XCTAssertNil(OfflineNetworkPolicy.hold(cellular, wifiOnly: false, allowMeteredOnce: false), "the setting is off")
    }

    func testOnlyMobileDataAsks() {
        XCTAssertTrue(OfflineNetworkPolicy.shouldAsk(cellular, wifiOnly: true, allowMeteredOnce: false))
        XCTAssertFalse(OfflineNetworkPolicy.shouldAsk(cellular, wifiOnly: true, allowMeteredOnce: true))
        XCTAssertFalse(OfflineNetworkPolicy.shouldAsk(none, wifiOnly: true, allowMeteredOnce: false))
        XCTAssertFalse(OfflineNetworkPolicy.shouldAsk(wifi, wifiOnly: true, allowMeteredOnce: false))
    }

    private func report(_ id: String, mid: Int64 = 9, position: Double = 42, finished: Bool = false) -> OfflineHistoryReport {
        var task = cacheTask(aid: 1)
        task.id = id
        return OfflineHistoryReport(task: task, position: position, finished: finished, mid: mid,
                                    at: Date(timeIntervalSince1970: 1_800_000_000))!
    }

    func testAReportNeedsAnAccountAndSomethingWatched() {
        let task = cacheTask(aid: 1)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(OfflineHistoryReport(task: task, position: 42, finished: false, mid: 0, at: now))
        XCTAssertNil(OfflineHistoryReport(task: task, position: 0.4, finished: false, mid: 9, at: now))
        XCTAssertNil(OfflineHistoryReport(task: task, position: .nan, finished: false, mid: 9, at: now))
        XCTAssertEqual(OfflineHistoryReport(task: task, position: 42.9, finished: false, mid: 9, at: now)?.playedTime, 42)
        XCTAssertEqual(OfflineHistoryReport(task: task, position: 0, finished: true, mid: 9, at: now)?.playedTime, -1)
        var episode = task
        episode.epId = 5
        episode.seasonId = 6
        let sent = OfflineHistoryReport(task: episode, position: 10, finished: false, mid: 9, at: now)
        XCTAssertEqual(sent?.epId, 5)
        XCTAssertEqual(sent?.seasonId, 6)
        XCTAssertEqual(sent?.cid, task.cid)
    }

    func testTheOutboxKeepsTheLatestPerPart() {
        var outbox = OfflineHistoryOutbox()
        outbox.record(report("a", position: 10))
        outbox.record(report("b", position: 20))
        outbox.record(report("a", position: 30))
        XCTAssertEqual(outbox.reports.map(\.id), ["b", "a"])
        XCTAssertEqual(outbox.reports.map(\.playedTime), [20, 30])
        // A report that was replaced while it was being sent is not the one to remove.
        outbox.remove(report("a", position: 10))
        XCTAssertEqual(outbox.reports.count, 2)
        outbox.remove(report("a", position: 30))
        XCTAssertEqual(outbox.reports.map(\.id), ["b"])
        outbox.record(report("c", mid: 4))
        outbox.keepOnly(mid: 4)
        XCTAssertEqual(outbox.reports.map(\.id), ["c"])
        outbox.removeAll()
        XCTAssertTrue(outbox.isEmpty)
    }

    func testTheOutboxSurvivesAsAFile() throws {
        let outbox = OfflineHistoryOutbox([report("a"), report("b", finished: true)])
        let decoded = OfflineHistoryOutbox.decode(try XCTUnwrap(outbox.encoded()))
        XCTAssertEqual(decoded, outbox)
        XCTAssertTrue(OfflineHistoryOutbox.decode(Data("junk".utf8)).isEmpty)
    }

    func testWhatHappensToWaitingReports() {
        let outbox = OfflineHistoryOutbox([report("a", mid: 9), report("b", mid: 4)])
        XCTAssertEqual(OfflineHistoryPolicy.decide(OfflineHistoryOutbox(), reportingOn: true, mid: 9, online: true), .wait)
        XCTAssertEqual(OfflineHistoryPolicy.decide(outbox, reportingOn: false, mid: 9, online: true), .discard,
                       "「记录观看历史」 off: nothing is sent, also not later")
        XCTAssertEqual(OfflineHistoryPolicy.decide(outbox, reportingOn: true, mid: 9, online: false), .wait)
        XCTAssertEqual(OfflineHistoryPolicy.decide(outbox, reportingOn: true, mid: nil, online: true), .wait)
        XCTAssertEqual(OfflineHistoryPolicy.decide(outbox, reportingOn: true, mid: 9, online: true), .send([report("a", mid: 9)]))
        XCTAssertEqual(OfflineHistoryPolicy.decide(outbox, reportingOn: true, mid: 5, online: true), .wait,
                       "another account's records are not this one's history")
    }
}

// MARK: - Threads

final class OfflineSpeedPlanTests: XCTestCase {
    func testDefaultsAreAmongTheChoices() {
        XCTAssertTrue(OfflineSpeedPlan.threadChoices.contains(OfflineSpeedPlan.defaultThreads))
        XCTAssertTrue(OfflineSpeedPlan.parallelChoices.contains(OfflineSpeedPlan.defaultParallel))
        XCTAssertEqual(OfflineSpeedPlan.threadChoices, OfflineSpeedPlan.threadChoices.sorted())
        XCTAssertEqual(GeneralSettings().offlineThreads, OfflineSpeedPlan.defaultThreads)
        XCTAssertEqual(GeneralSettings().offlineParallel, OfflineSpeedPlan.defaultParallel)
    }

    func testThreadsAndParallelAreKeptInRange() {
        XCTAssertEqual(OfflineSpeedPlan.threads(64), 64)
        XCTAssertEqual(OfflineSpeedPlan.threads(0), 1)
        XCTAssertEqual(OfflineSpeedPlan.threads(-5), 1)
        XCTAssertEqual(OfflineSpeedPlan.threads(5000), 128)
        XCTAssertEqual(OfflineSpeedPlan.parallel(0), 1)
        XCTAssertEqual(OfflineSpeedPlan.parallel(2), 2)
        XCTAssertEqual(OfflineSpeedPlan.parallel(99), 3)
    }

    func testFilesShareTheThreadsEvenly() {
        XCTAssertEqual(OfflineSpeedPlan.share(total: 64, downloading: 0), 64, "about to start: all of them")
        XCTAssertEqual(OfflineSpeedPlan.share(total: 64, downloading: 1), 64)
        XCTAssertEqual(OfflineSpeedPlan.share(total: 64, downloading: 2), 32)
        XCTAssertEqual(OfflineSpeedPlan.share(total: 64, downloading: 3), 21)
        XCTAssertEqual(OfflineSpeedPlan.share(total: 128, downloading: 3), 42)
        // A file is never left to crawl: a few connections over the budget instead.
        XCTAssertEqual(OfflineSpeedPlan.share(total: 16, downloading: 3), 8)
        // But a budget smaller than that is all a file can have.
        XCTAssertEqual(OfflineSpeedPlan.share(total: 4, downloading: 3), 4)
        XCTAssertEqual(OfflineSpeedPlan.share(total: 0, downloading: 2), 1)
    }

    func testRangesInFlightFollowTheThreads() {
        XCTAssertEqual(OfflineSpeedPlan.lanes(threads: 1), 2)
        XCTAssertEqual(OfflineSpeedPlan.lanes(threads: 16), 2)
        XCTAssertEqual(OfflineSpeedPlan.lanes(threads: 32), 4)
        XCTAssertEqual(OfflineSpeedPlan.lanes(threads: 64), 8)
        XCTAssertEqual(OfflineSpeedPlan.lanes(threads: 128), 16)
        XCTAssertEqual(OfflineSpeedPlan.lanes(threads: 9999), 16)
        // Never fewer ranges for more threads.
        let lanes = (1...128).map { OfflineSpeedPlan.lanes(threads: $0) }
        XCTAssertEqual(lanes, lanes.sorted())
    }

    func testTheBudgetIsReadAsItStands() {
        let budget = OfflineThreadBudget(total: 64)
        XCTAssertEqual(budget.share, 64)
        budget.set(total: 64, downloading: 3)
        XCTAssertEqual(budget.share, 21)
        budget.set(total: 128, downloading: 2)
        XCTAssertEqual(budget.share, 64)
        budget.set(total: 128, downloading: -1)
        XCTAssertEqual(budget.share, 128)
    }

    func testTheDownloaderTakesTheThreadSetting() {
        var settings = AccelerationSettings()
        settings.autoConcurrency = true
        var config = OfflineDownloadManager.btrConfig(settings, threads: 64)
        XCTAssertEqual(config.concurrency, 64)
        XCTAssertFalse(config.autoConcurrency, "the player's ladder follows a buffer a download does not have")
        XCTAssertEqual(config.mode, .mainland, "自动 means the mainland mirrors for a whole file")
        settings.autoConcurrency = false
        settings.manualConcurrency = 8
        XCTAssertEqual(OfflineDownloadManager.btrConfig(settings, threads: 128).concurrency, 128,
                       "the player's own thread count is not the download's")
        XCTAssertEqual(OfflineDownloadManager.btrConfig(settings, threads: 100_000).concurrency, 128)
        settings.cdnMode = .custom
        settings.customHosts = ["upos-sz-mirrorali.bilivideo.com"]
        config = OfflineDownloadManager.btrConfig(settings, threads: 32)
        XCTAssertEqual(config.mode, .custom)
        XCTAssertEqual(config.customHosts, ["upos-sz-mirrorali.bilivideo.com"])
        // 加速 off: still many connections, but only to the hosts Bilibili named.
        settings.enabled = false
        config = OfflineDownloadManager.btrConfig(settings, threads: 32)
        XCTAssertEqual(config.mode, .original)
        XCTAssertEqual(config.concurrency, 32)
        // Without the setting nothing changes for the 加速 switch's own count.
        XCTAssertEqual(OfflineDownloadManager.btrConfig(settings).concurrency, 8)
    }

    func testARunUsesManyConnectionsWhateverTheAccelerationSwitchSays() {
        var settings = AccelerationSettings()
        settings.enabled = false
        var base = OfflineJobConfig()
        base.lanes = 2
        var config = OfflineDownloadManager.jobConfig(base, settings: settings, threads: 64)
        XCTAssertTrue(config.accelerated)
        XCTAssertEqual(config.lanes, 8)
        config = OfflineDownloadManager.jobConfig(base, settings: settings, threads: 1)
        XCTAssertFalse(config.accelerated, "one thread is the plain single connection")
        // No thread setting: as before it existed.
        config = OfflineDownloadManager.jobConfig(base, settings: settings, threads: nil)
        XCTAssertFalse(config.accelerated)
        XCTAssertEqual(config.lanes, 2)
        settings.enabled = true
        XCTAssertTrue(OfflineDownloadManager.jobConfig(base, settings: settings, threads: nil).accelerated)
    }
}

final class OfflineNodeMemoryTests: XCTestCase {
    private let all = ["a.bilivideo.com", "b.bilivideo.com", "c.bilivideo.com", "d.bilivideo.com", "e.bilivideo.com"]

    private func node(_ host: String, _ state: CDNNodeStatus.State, _ bps: Double = 0) -> CDNNodeStatus {
        CDNNodeStatus(host: host, state: state, bytesPerSecond: bps)
    }

    func testNothingKnownLeavesTheListAlone() {
        let memory = OfflineNodeMemory()
        XCTAssertNil(memory.usable(all, now: 1000))
        memory.record([node(all[0], .healthy, 1000), node(all[1], .untested)], now: 1000)
        XCTAssertNil(memory.usable(all, now: 1001))
    }

    func testAHostAFileGaveUpOnIsLeftOutForAWhile() {
        let memory = OfflineNodeMemory()
        memory.record([node(all[0], .banned), node(all[1], .blocked), node(all[2], .healthy, 5000), node(all[3], .untested)],
                      now: 1000)
        XCTAssertEqual(memory.usable(all, now: 1001), [all[2], all[3], all[4]], "in the list's own order")
        XCTAssertEqual(memory.usable(all, now: 1000 + OfflineNodeMemory.ttlSeconds - 1), [all[2], all[3], all[4]])
        XCTAssertNil(memory.usable(all, now: 1000 + OfflineNodeMemory.ttlSeconds), "tried again after that")
    }

    func testAHostThatWorksAgainComesBack() {
        let memory = OfflineNodeMemory()
        memory.record([node(all[0], .banned)], now: 1000)
        XCTAssertEqual(memory.usable(all, now: 1001)?.count, 4)
        memory.record([node(all[0], .healthy, 800)], now: 1010)
        XCTAssertNil(memory.usable(all, now: 1011))
        // Not asked this time says nothing about it.
        memory.record([node(all[1], .banned)], now: 1020)
        memory.record([node(all[1], .untested)], now: 1030)
        XCTAssertEqual(memory.usable(all, now: 1031), [all[0], all[2], all[3], all[4]])
    }

    func testTooFewHostsLeftMeansTheHostsAreNotTheTrouble() {
        let memory = OfflineNodeMemory()
        memory.record([node(all[0], .banned), node(all[1], .banned), node(all[2], .banned)], now: 1000)
        XCTAssertNil(memory.usable(all, now: 1001), "two of five left: rather all of them than those two alone")
        XCTAssertEqual(memory.usable(all + ["f.bilivideo.com"], now: 1001)?.count, 3)
        // A clock set back does not keep a host out for ever.
        XCTAssertNil(memory.usable(all + ["f.bilivideo.com"], now: 500))
    }

    func testOnlyTheMainlandListIsTrimmed() {
        let memory = OfflineNodeMemory()
        memory.record([node(BTRCDN.mainlandHosts[0], .banned), node(BTRCDN.mainlandHosts[1], .banned)], now: 1000)
        var config = BTRConfig()
        config.mode = .mainland
        config.concurrency = 64
        let trimmed = OfflineDownloadManager.withoutDroppedHosts(config, memory: memory, now: 1001)
        XCTAssertEqual(trimmed.mode, .custom)
        XCTAssertEqual(trimmed.customHosts, Array(BTRCDN.mainlandHosts.dropFirst(2)))
        XCTAssertEqual(trimmed.concurrency, 64)
        XCTAssertEqual(OfflineDownloadManager.withoutDroppedHosts(config, memory: memory, now: 5000), config, "forgotten by then")
        // The user's own hosts are theirs.
        for mode in [CDNMode.overseas, .original, .custom] {
            config.mode = mode
            config.customHosts = mode == .custom ? ["upos-sz-mirrorali.bilivideo.com"] : []
            XCTAssertEqual(OfflineDownloadManager.withoutDroppedHosts(config, memory: memory, now: 1001), config)
        }
    }
}

private final class ConfigLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [() -> BTRConfig] = []

    func add(_ config: @escaping () -> BTRConfig) {
        lock.lock()
        list.append(config)
        lock.unlock()
    }

    var last: (() -> BTRConfig)? {
        lock.lock()
        defer { lock.unlock() }
        return list.last
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return list.count
    }
}

// MARK: - The manager: play records, danmaku, network hold, a DASH pair

private final class NetworkBox: @unchecked Sendable {
    var state = OfflineNetworkState()
}

/// The manager's fake CDN, for a test that wants to set how its hosts behave.
private final class ClientBox {
    var client: FakeMediaClient?
}

private final class HistoryCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [OfflineHistoryReport] = []
    private var accepting = true

    var accepts: Bool {
        get { lock.lock(); defer { lock.unlock() }; return accepting }
        set { lock.lock(); accepting = newValue; lock.unlock() }
    }

    var reports: [OfflineHistoryReport] {
        lock.lock()
        defer { lock.unlock() }
        return list
    }

    func take(_ report: OfflineHistoryReport) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return false }
        list.append(report)
        return true
    }
}

@MainActor
final class OfflineManagerLibraryTests: XCTestCase {
    private var root: URL!
    private let fileBytes: Int64 = 300 * 1024

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("offline-lib-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var layout: OfflineStorageLayout { OfflineStorageLayout(root: root) }

    /// `stored`: what an earlier run left (with a file each); nil keeps what is on disk (a relaunch).
    private func makeManager(stored: [OfflineTask]? = [], headDelayMs: Double = 0, clientBox: ClientBox? = nil,
                             configure: (inout OfflineDownloadManager.Dependencies) -> Void = { _ in }) -> OfflineDownloadManager {
        if let stored {
            OfflineStorageIO.prepareRoot(root)
            for task in stored {
                try? FileManager.default.createDirectory(at: layout.directory(for: task.id), withIntermediateDirectories: true)
                if task.isCompleted { try? Data(count: Int(task.totalBytes)).write(to: layout.videoURL(for: task.id)) }
            }
            OfflineStorageIO.writeTasks(stored, layout: layout)
        }
        var settings = AccelerationSettings()
        settings.cdnMode = .custom
        settings.customHosts = [libHostA, libHostB]
        settings.autoConcurrency = false
        settings.manualConcurrency = 6
        var tuning = BTRTuning()
        tuning.firstByteTimeoutMs = 1500
        tuning.stallTimeoutMs = 1000
        tuning.attemptTimeoutMs = 5000
        tuning.hedgeDelayMs = 300
        tuning.roundPauseBaseMs = 20
        tuning.hedgePollMs = 10
        // Like the chunks below: a download's pieces in small, so a chunk is still several of them.
        tuning.bulkMinPieceBytes = 32 * 1024
        tuning.bulkMaxPieceBytes = 32 * 1024
        var job = OfflineJobConfig()
        job.chunkBytes = 128 * 1024
        job.lanes = 2
        job.retryPauseMs = 10
        job.progressIntervalMs = 20
        let client = FakeMediaClient(total: fileBytes)
        client.headDelayMs = headDelayMs
        clientBox?.client = client
        var deps = OfflineDownloadManager.Dependencies(
            layout: layout,
            resolveSource: { _ in throw OfflineDownloadError.noSource },
            makeDownloader: { config in
                BTRDownloader(config: config, client: client, auto: nil, tuning: tuning, bans: BTRBanRegistry())
            },
            settings: { settings },
            job: job,
            maxActiveTasks: 1,
            persistIntervalMs: 0)
        configure(&deps)
        return OfflineDownloadManager(dependencies: deps)
    }

    // MARK: Play records

    func testThePositionIsKeptAcrossARelaunch() async {
        let manager = makeManager(stored: [cached("a", aid: 1), cached("b", aid: 2)])
        XCTAssertEqual(manager.completedTasks.count, 2)
        manager.recordPlayback("a", position: 42)
        XCTAssertEqual(manager.task(id: "a")?.lastPosition, 42)
        XCTAssertEqual(manager.task(id: "a")?.resumePosition, 42)
        XCTAssertNotNil(manager.task(id: "a")?.lastPlayedAt)
        XCTAssertNil(manager.task(id: "b")?.lastPlayedAt)
        manager.recordPlayback("b", position: 100, finished: true)
        XCTAssertEqual(manager.task(id: "b")?.isWatched, true)
        XCTAssertEqual(manager.task(id: "b")?.lastPosition, 0, "a finished part starts over")
        manager.flush()

        let relaunched = makeManager(stored: nil)
        XCTAssertEqual(relaunched.task(id: "a")?.resumePosition, 42)
        XCTAssertEqual(relaunched.task(id: "a")?.isWatched, false)
        XCTAssertEqual(relaunched.task(id: "b")?.isWatched, true)
        XCTAssertEqual(OfflineLibrary.recentlyPlayed(relaunched.tasks).count, 2)
        // Watching it again takes 已看完 away until it ends once more; the mark of having finished it stays.
        relaunched.recordPlayback("b", position: 30)
        XCTAssertEqual(relaunched.task(id: "b")?.isWatched, false)
        XCTAssertEqual(relaunched.task(id: "b")?.watched, true)
        relaunched.savePosition("b", seconds: 31)
        XCTAssertEqual(relaunched.task(id: "b")?.lastPosition, 31)
    }

    func testProgressIsReportedWhenOnlineAndTheSettingIsOn() async {
        let sent = HistoryCollector()
        let manager = makeManager(stored: [cached("a", aid: 1), cached("b", aid: 2)]) { deps in
            deps.reportsHistory = { true }
            deps.accountMid = { 9 }
            deps.sendHistory = { sent.take($0) }
        }
        manager.recordPlayback("a", position: 42)
        manager.recordPlayback("b", position: 100, finished: true)
        await eventually { sent.reports.count == 2 }
        XCTAssertEqual(sent.reports.first { $0.id == "a" }?.playedTime, 42)
        XCTAssertEqual(sent.reports.first { $0.id == "b" }?.playedTime, -1, "watched to the end")
        XCTAssertTrue(sent.reports.allSatisfy { $0.mid == 9 })
        let layout = self.layout
        await eventually { OfflineStorageIO.readOutbox(layout).isEmpty }
        XCTAssertTrue(OfflineStorageIO.readOutbox(layout).isEmpty)
    }

    func testOnAPlaneTheRecordWaitsAndGoesOutWhenTheNetworkIsBack() async {
        let sent = HistoryCollector()
        let network = NetworkBox()
        network.state.isOnline = false
        let configure: (inout OfflineDownloadManager.Dependencies) -> Void = { deps in
            deps.reportsHistory = { true }
            deps.accountMid = { 9 }
            deps.network = { network.state }
            deps.sendHistory = { sent.take($0) }
        }
        let manager = makeManager(stored: [cached("a", aid: 1)], configure: configure)
        manager.recordPlayback("a", position: 42)
        manager.recordPlayback("a", position: 66)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(sent.reports.isEmpty)
        let layout = self.layout
        await eventually { OfflineStorageIO.readOutbox(layout).reports.map(\.playedTime) == [66] }
        XCTAssertEqual(OfflineStorageIO.readOutbox(layout).reports.map(\.playedTime), [66], "only where it stopped")
        manager.flush()

        // The app was closed in the air and opened again after landing.
        let landed = makeManager(stored: nil, configure: configure)
        landed.flushHistory()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(sent.reports.isEmpty, "still no network")
        network.state.isOnline = true
        landed.networkChanged()
        await eventually { sent.reports.count == 1 }
        XCTAssertEqual(sent.reports.map(\.playedTime), [66])
        await eventually { OfflineStorageIO.readOutbox(layout).isEmpty }
        XCTAssertTrue(OfflineStorageIO.readOutbox(layout).isEmpty)
    }

    func testNothingIsReportedWithTheSettingOff() async {
        let sent = HistoryCollector()
        let layout = self.layout
        OfflineStorageIO.prepareRoot(root)
        var task = cacheTask(aid: 5)
        task.id = "old"
        let old = OfflineHistoryReport(task: task, position: 20, finished: false, mid: 9, at: Date(timeIntervalSince1970: 1_800_000_000))!
        OfflineStorageIO.writeOutbox(OfflineHistoryOutbox([old]), layout: layout)
        let manager = makeManager(stored: [cached("a", aid: 1)]) { deps in
            deps.reportsHistory = { false }
            deps.accountMid = { 9 }
            deps.sendHistory = { sent.take($0) }
        }
        manager.recordPlayback("a", position: 42)
        XCTAssertEqual(manager.task(id: "a")?.lastPosition, 42, "the local record is kept all the same")
        manager.flushHistory()
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(sent.reports.isEmpty)
        await eventually { OfflineStorageIO.readOutbox(layout).isEmpty }
        XCTAssertTrue(OfflineStorageIO.readOutbox(layout).isEmpty, "what waited from before is dropped, not sent later")
    }

    func testAReportThatDoesNotGetThroughStaysForTheNextTry() async {
        let sent = HistoryCollector()
        sent.accepts = false
        let manager = makeManager(stored: [cached("a", aid: 1)]) { deps in
            deps.reportsHistory = { true }
            deps.accountMid = { 9 }
            deps.sendHistory = { sent.take($0) }
        }
        manager.recordPlayback("a", position: 42)
        try? await Task.sleep(nanoseconds: 80_000_000)
        let layout = self.layout
        XCTAssertEqual(OfflineStorageIO.readOutbox(layout).reports.count, 1)
        sent.accepts = true
        manager.flushHistory()
        await eventually { sent.reports.count == 1 }
        await eventually { OfflineStorageIO.readOutbox(layout).isEmpty }
        XCTAssertTrue(OfflineStorageIO.readOutbox(layout).isEmpty)
    }

    func testWithoutAnAccountNothingIsQueued() async {
        let sent = HistoryCollector()
        let manager = makeManager(stored: [cached("a", aid: 1)]) { deps in
            deps.reportsHistory = { true }
            deps.accountMid = { nil }
            deps.sendHistory = { sent.take($0) }
        }
        manager.recordPlayback("a", position: 42)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(sent.reports.isEmpty)
        XCTAssertTrue(OfflineStorageIO.readOutbox(layout).isEmpty)
    }

    // MARK: Danmaku

    func testDanmakuCanBeFetchedLaterAndRetried() async {
        let calls = CallCounter()
        let working = NetworkBox()
        working.state.isOnline = false // stands for "the fetch fails" here
        let manager = makeManager(stored: [cached("a", aid: 1)]) { deps in
            deps.fetchDanmaku = { task in
                calls.hit("fetch")
                guard working.state.isOnline else { return nil }
                return OfflineDanmakuFile(cid: task.cid, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                          items: [DanmakuItem(id: 1, time: 1, content: "a"), DanmakuItem(id: 2, time: 2, content: "b")])
            }
        }
        XCTAssertEqual(manager.task(id: "a")?.danmakuState, OfflineDanmakuState.none)
        XCTAssertNil(manager.task(id: "a").flatMap(manager.danmakuFileURL(for:)))
        manager.refreshDanmaku(["a"])
        await eventually { manager.task(id: "a")?.danmakuState == .failed }
        XCTAssertEqual(manager.task(id: "a")?.danmakuState, .failed)
        XCTAssertEqual(manager.task(id: "a")?.wantsDanmaku, true)

        working.state.isOnline = true
        manager.retryDanmaku()
        await eventually { manager.task(id: "a")?.hasDanmaku == true }
        let saved = manager.task(id: "a")
        XCTAssertEqual(saved?.danmakuState, .saved)
        XCTAssertEqual(saved?.danmakuCount, 2)
        XCTAssertEqual(saved?.danmakuSavedAt, Date(timeIntervalSince1970: 1_800_000_000))
        let url = saved.flatMap(manager.danmakuFileURL(for:))
        XCTAssertEqual(url.flatMap(OfflineDanmakuFile.read)?.items.map(\.content), ["a", "b"])

        // 「更新弹幕」 fetches again although there is a file, and keeps the old one when that fails.
        let before = calls["fetch"]
        working.state.isOnline = false
        manager.refreshDanmaku(["a"])
        await eventually { calls["fetch"] == before + 1 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(manager.task(id: "a")?.danmakuState, .saved)
        XCTAssertEqual(manager.task(id: "a")?.danmakuCount, 2)
    }

    func testDanmakuWaitsForTheNetwork() async {
        let calls = CallCounter()
        let network = NetworkBox()
        network.state.isOnline = false
        let manager = makeManager(stored: [cached("a", aid: 1)]) { deps in
            deps.network = { network.state }
            deps.fetchDanmaku = { task in
                calls.hit("fetch")
                return OfflineDanmakuFile(cid: task.cid, items: [DanmakuItem(id: 1, time: 1, content: "a")])
            }
        }
        manager.refreshDanmaku(["a"])
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(calls["fetch"], 0)
        XCTAssertEqual(manager.task(id: "a")?.danmakuState, .pending)
        network.state.isOnline = true
        manager.networkChanged()
        await eventually { manager.task(id: "a")?.hasDanmaku == true }
        XCTAssertEqual(manager.task(id: "a")?.danmakuCount, 1)
    }

    // MARK: Downloading

    private func plainSource() -> OfflineSource {
        OfflineSource(urls: [mediaURL("plain.mp4")], quality: 80, qualityTitle: "1080P 高清")
    }

    func testMobileDataHoldsTheQueueUntilAllowed() async {
        let calls = CallCounter()
        let network = NetworkBox()
        network.state = OfflineNetworkState(isOnline: true, isMetered: true)
        let source = plainSource()
        let manager = makeManager { deps in
            deps.network = { network.state }
            deps.wifiOnly = { true }
            deps.resolveSource = { _ in
                calls.hit("resolve")
                return source
            }
        }
        XCTAssertTrue(manager.wouldUseMeteredNetwork)
        let task = cacheTask(aid: 1)
        XCTAssertEqual(manager.enqueue([task]), 1)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(calls["resolve"], 0, "nothing is asked for or downloaded on mobile data")
        XCTAssertEqual(manager.task(id: task.id)?.state, .waiting)
        XCTAssertEqual(manager.hold, .metered)

        manager.allowMeteredNetwork()
        XCTAssertFalse(manager.wouldUseMeteredNetwork)
        await eventually(10) { manager.task(id: task.id)?.isCompleted == true }
        XCTAssertEqual(manager.task(id: task.id)?.state, .completed)
        XCTAssertNil(manager.hold)
        XCTAssertEqual(OfflineStorageIO.fileSize(layout.videoURL(for: task.id)), fileBytes)

        // Back on Wi-Fi and then on mobile data again: the one-time permission is over.
        network.state.isMetered = false
        manager.networkChanged()
        network.state.isMetered = true
        manager.networkChanged()
        XCTAssertTrue(manager.wouldUseMeteredNetwork)
    }

    func testNoNetworkHoldsTheQueueAndItGoesOnByItself() async {
        let calls = CallCounter()
        let network = NetworkBox()
        network.state.isOnline = false
        let source = plainSource()
        let manager = makeManager { deps in
            deps.network = { network.state }
            deps.resolveSource = { _ in
                calls.hit("resolve")
                return source
            }
        }
        let task = cacheTask(aid: 1)
        _ = manager.enqueue([task])
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(calls["resolve"], 0)
        XCTAssertEqual(manager.hold, .offline)
        XCTAssertFalse(manager.wouldUseMeteredNetwork, "no network is not a question to ask")
        network.state.isOnline = true
        manager.networkChanged()
        await eventually(10) { manager.task(id: task.id)?.isCompleted == true }
        XCTAssertEqual(manager.task(id: task.id)?.state, .completed)
    }

    func testADashPairIsDownloadedMergedAndStoredAsOneFile() async throws {
        let merges = CallCounter()
        var source = OfflineSource(urls: [mediaURL("video-116.m4s")], quality: 116, qualityTitle: "1080P 60帧", container: .dash)
        source.audioURLs = [mediaURL("audio-30280.m4s")]
        source.videoCodec = "avc"
        source.audioId = 30280
        source.estimatedBytes = 2 * fileBytes
        let resolved = source
        let manager = makeManager { deps in
            deps.resolveSource = { _ in resolved }
            deps.mux = { video, audio, output in
                merges.hit("mux")
                var data = try Data(contentsOf: video)
                if let audio { data.append(try Data(contentsOf: audio)) }
                try data.write(to: output)
            }
            deps.inspect = { _ in OfflineMediaFacts(duration: 77, width: 1080, height: 1920) }
            deps.fetchDanmaku = { task in
                OfflineDanmakuFile(cid: task.cid, items: [DanmakuItem(id: 1, time: 1, content: "a")])
            }
        }
        var task = cacheTask(aid: 1, quality: 116)
        task.wantsDanmaku = true
        _ = manager.enqueue([task])
        await eventually(15) { manager.task(id: task.id)?.isCompleted == true }
        let done = try XCTUnwrap(manager.task(id: task.id))
        XCTAssertEqual(done.state, .completed)
        XCTAssertEqual(done.container, .dash)
        XCTAssertEqual(done.quality, 116)
        XCTAssertEqual(done.qualityTitle, "1080P 60帧")
        XCTAssertEqual(merges["mux"], 1)
        XCTAssertEqual(OfflineStorageIO.fileSize(layout.videoURL(for: task.id)), 2 * fileBytes, "picture and sound in one file")
        XCTAssertEqual(done.totalBytes, 2 * fileBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.dashVideoURL(for: task.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.dashAudioURL(for: task.id).path))
        XCTAssertNotNil(manager.localFileURL(for: done))
        await eventually { manager.task(id: task.id)?.hasDanmaku == true }
        XCTAssertEqual(manager.task(id: task.id)?.danmakuCount, 1)
        await eventually { manager.task(id: task.id)?.isVertical == true }
        XCTAssertEqual(manager.task(id: task.id)?.isVertical, true, "the shape is read from the finished file")

        manager.flush()
        let relaunched = makeManager(stored: nil)
        XCTAssertEqual(relaunched.task(id: task.id)?.container, .dash)
        XCTAssertNotNil(relaunched.task(id: task.id).flatMap(relaunched.localFileURL(for:)))
    }

    func testAFailedMergeIsShownAsAFailureWithAReason() async {
        var source = OfflineSource(urls: [mediaURL("video-116.m4s")], quality: 116, qualityTitle: "1080P 60帧", container: .dash)
        source.audioURLs = [mediaURL("audio-30280.m4s")]
        let resolved = source
        let manager = makeManager { deps in
            deps.resolveSource = { _ in resolved }
            deps.mux = { _, _, _ in throw OfflineDownloadError.mergeFailed("坏文件") }
        }
        let task = cacheTask(aid: 1, quality: 116)
        _ = manager.enqueue([task])
        await eventually(15) { manager.task(id: task.id)?.state == .failed }
        let failed = manager.task(id: task.id)
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertFalse((failed?.errorMessage ?? "").isEmpty)
        XCTAssertNil(failed.flatMap(manager.localFileURL(for:)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.videoURL(for: task.id).path))
    }

    func testAskingAgainWithDanmakuAddsThemToWhatIsCached() async {
        let manager = makeManager(stored: [cached("BV1_2", aid: 1)]) { deps in
            deps.fetchDanmaku = { task in
                OfflineDanmakuFile(cid: task.cid, items: [DanmakuItem(id: 1, time: 1, content: "a")])
            }
        }
        var again = cacheTask(aid: 1, cid: 2)
        again.id = "BV1_2"
        again.wantsDanmaku = true
        XCTAssertEqual(manager.enqueue([again]), 0, "already cached: nothing is downloaded twice")
        await eventually { manager.task(id: "BV1_2")?.hasDanmaku == true }
        XCTAssertEqual(manager.task(id: "BV1_2")?.state, .completed)
        XCTAssertEqual(manager.task(id: "BV1_2")?.danmakuCount, 1)
    }

    // MARK: Threads

    /// Files that take a moment each (every request waits), so several are under way together.
    private func slowManager(threads: @escaping () -> Int, parallel: @escaping () -> Int,
                             configs: ConfigLog) -> OfflineDownloadManager {
        let source = plainSource()
        return makeManager(headDelayMs: 60) { deps in
            deps.threads = threads
            deps.parallel = parallel
            deps.resolveSource = { _ in source }
            let make = deps.makeDownloader
            deps.makeDownloader = { config in
                configs.add(config)
                return make(config)
            }
        }
    }

    func testSeveralFilesDownloadAtOnceAndShareTheThreads() async {
        let configs = ConfigLog()
        let manager = slowManager(threads: { 64 }, parallel: { 3 }, configs: configs)
        XCTAssertEqual(manager.threadLimit, 64)
        let tasks = (1...5).map { cacheTask(aid: Int64($0), cid: Int64($0 + 100)) }
        XCTAssertEqual(manager.enqueue(tasks), 5)
        var most = 0
        var sharesOfThree = Set<Int>()
        let end = Date().addingTimeInterval(20)
        while manager.completedTasks.count < 5 && Date() < end {
            let running = manager.tasks.filter { $0.state == .downloading }.count
            most = max(most, running)
            if running == 3, let config = configs.last { sharesOfThree.insert(config().concurrency) }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(manager.completedTasks.count, 5)
        XCTAssertEqual(most, 3, "three at once, never more")
        XCTAssertEqual(sharesOfThree, [21], "64 threads between three files")
        XCTAssertEqual(configs.count, 5, "one downloader per file")
        XCTAssertEqual(configs.last?().concurrency, 64, "nothing else downloads any more: the whole budget")
        for task in tasks {
            XCTAssertEqual(OfflineStorageIO.fileSize(layout.videoURL(for: task.id)), fileBytes)
        }
    }

    func testTheNextFileSkipsHostsTheLastOneGaveUpOn() async {
        let silentA = BTRCDN.mainlandHosts[0], silentB = BTRCDN.mainlandHosts[1]
        let configs = ConfigLog()
        // As playurl answers abroad: the file is named on an overseas host, which also answers the first question
        // about its size, so no mainland mirror is known when the first pieces go out.
        let source = OfflineSource(urls: ["https://upos-sz-mirrorcosov.bilivideo.com/upgcxcode/00/00/1/plain.mp4?deadline=4000000000&os=x"],
                                   quality: 80, qualityTitle: "1080P 高清")
        var mainland = AccelerationSettings()
        mainland.cdnMode = .mainland
        let settings = mainland
        let clientBox = ClientBox()
        let manager = makeManager(clientBox: clientBox) { deps in
            deps.threads = { 16 }
            deps.parallel = { 1 }
            deps.settings = { settings }
            deps.resolveSource = { _ in source }
            let make = deps.makeDownloader
            deps.makeDownloader = { config in
                configs.add(config)
                return make(config)
            }
        }
        let client = clientBox.client!
        // Two mirrors at the head of the list answer nothing at all.
        client.set(silentA, .hang)
        client.set(silentB, .hang)
        let first = cacheTask(aid: 1, cid: 101)
        _ = manager.enqueue([first])
        await eventually(30) { manager.task(id: first.id)?.isCompleted == true }
        XCTAssertEqual(manager.task(id: first.id)?.state, .completed)
        // Each was asked for a piece, and as the other's second copy: twice nothing, and the file drops them.
        XCTAssertGreaterThanOrEqual(client.count(silentA), 2, "the first file had to find out")
        XCTAssertGreaterThanOrEqual(client.count(silentB), 2)
        let askedA = client.count(silentA), askedB = client.count(silentB)

        let second = cacheTask(aid: 2, cid: 102)
        _ = manager.enqueue([second])
        await eventually(30) { manager.task(id: second.id)?.isCompleted == true }
        XCTAssertEqual(manager.task(id: second.id)?.state, .completed)
        XCTAssertEqual(client.count(silentA), askedA, "not asked again")
        XCTAssertEqual(client.count(silentB), askedB)
        let config = configs.last?()
        XCTAssertEqual(config?.mode, .custom)
        XCTAssertEqual(config?.customHosts, Array(BTRCDN.mainlandHosts.dropFirst(2)))
        XCTAssertEqual(OfflineStorageIO.fileSize(layout.videoURL(for: second.id)), fileBytes)
    }

    func testOneFileAtATimeWhenAskedTo() async {
        let configs = ConfigLog()
        let manager = slowManager(threads: { 32 }, parallel: { 1 }, configs: configs)
        let tasks = (1...3).map { cacheTask(aid: Int64($0), cid: Int64($0 + 100)) }
        _ = manager.enqueue(tasks)
        var most = 0
        var shares = Set<Int>()
        let end = Date().addingTimeInterval(20)
        while manager.completedTasks.count < 3 && Date() < end {
            let running = manager.tasks.filter { $0.state == .downloading }.count
            most = max(most, running)
            if running == 1, let config = configs.last { shares.insert(config().concurrency) }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(manager.completedTasks.count, 3)
        XCTAssertEqual(most, 1)
        XCTAssertEqual(shares, [32])
    }

    func testChangingTheSettingsAppliesToWhatIsRunning() async {
        let configs = ConfigLog()
        let limits = CallCounter()
        limits.hit("parallel")
        (0..<16).forEach { _ in limits.hit("threads") }
        let manager = slowManager(threads: { limits["threads"] }, parallel: { limits["parallel"] }, configs: configs)
        let tasks = (1...3).map { cacheTask(aid: Int64($0), cid: Int64($0 + 100)) }
        _ = manager.enqueue(tasks)
        XCTAssertEqual(manager.tasks.filter { $0.state == .downloading }.count, 1)
        // The run makes its downloader once it knows what to download.
        await eventually { configs.count == 1 }
        XCTAssertEqual(configs.last?().concurrency, 16)
        // 「同时缓存」 1 → 3 and 「下载线程数」 16 → 48 while the first file is under way.
        limits.hit("parallel")
        limits.hit("parallel")
        (0..<32).forEach { _ in limits.hit("threads") }
        manager.speedSettingsChanged()
        XCTAssertEqual(manager.tasks.filter { $0.state == .downloading }.count, 3, "the others start at once")
        XCTAssertEqual(configs.last?().concurrency, 16, "the running file: 48 threads between three now")
        XCTAssertEqual(manager.threadLimit, 48)
        var sharesOfThree = Set<Int>()
        let end = Date().addingTimeInterval(20)
        while manager.completedTasks.count < 3 && Date() < end {
            if manager.tasks.filter({ $0.state == .downloading }).count == 3, configs.count == 3, let config = configs.last {
                sharesOfThree.insert(config().concurrency)
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(sharesOfThree, [16])
        XCTAssertEqual(manager.completedTasks.count, 3)
        XCTAssertEqual(configs.last?().concurrency, 48)
    }
}

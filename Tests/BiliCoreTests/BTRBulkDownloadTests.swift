import XCTest
@testable import BiliCore

// The downloader's bulk path (`downloadScattered`, used by the offline cache): pieces of 1–4 MiB that hand their
// bytes over with a file offset as they arrive, and the offline job writing them where they belong.

private let bulkHostA = "upos-sz-mirrorali.bilivideo.com"
private let bulkHostB = "upos-sz-mirrorhw.bilivideo.com"
private let KiB = 1024
private let MiB = 1024 * 1024

private func bulkConfig(_ hosts: [String] = [bulkHostA, bulkHostB], concurrency: Int = 8) -> BTRConfig {
    var c = BTRConfig()
    c.mode = .custom
    c.customHosts = hosts
    c.autoConcurrency = false
    c.concurrency = concurrency
    return c
}

private func bulkTuning(minPiece: Int = 256 * KiB, maxPiece: Int = 4 * MiB) -> BTRTuning {
    var t = BTRTuning()
    t.firstByteTimeoutMs = 1500
    t.stallTimeoutMs = 600
    t.attemptTimeoutMs = 5000
    t.hedgeDelayMs = 300
    t.roundPauseBaseMs = 20
    t.hedgePollMs = 10
    t.bulkMinPieceBytes = minPiece
    t.bulkMaxPieceBytes = maxPiece
    return t
}

private func bulkDownloader(_ client: FakeMediaClient, config: BTRConfig = bulkConfig(),
                            tuning: BTRTuning = bulkTuning()) -> BTRDownloader {
    BTRDownloader(config: { config }, client: client, auto: nil, tuning: tuning, bans: BTRBanRegistry())
}

private func bulkTrack(_ d: BTRDownloader) -> BTRTrackHandle {
    d.makeTrack(kind: .video, urls: [btrMediaURL(bulkHostA)], routeKey: "bulk-\(UUID().uuidString)")
}

private func span(_ start: Int, _ length: Int) -> ByteRange {
    ByteRange(start: Int64(start), end: Int64(start + length - 1))
}

/// What a scattered download handed over: put together by offset, with how often each byte came.
private final class ScatterSink: @unchecked Sendable {
    private let lock = NSLock()
    private let base: Int64
    private var data: Data
    private var covered = OfflineRangeSet()
    private var delivered: Int64 = 0
    private var list: [(offset: Int64, count: Int)] = []

    init(_ range: ByteRange) {
        base = range.start
        data = Data(count: Int(range.length))
    }

    func add(_ chunk: Data, at offset: Int64) {
        lock.lock()
        defer { lock.unlock() }
        let at = Int(offset - base)
        guard at >= 0, at + chunk.count <= data.count else {
            delivered += Int64(chunk.count) + 1_000_000_000 // outside the range: shows up as a wrong count
            return
        }
        data.replaceSubrange(at..<(at + chunk.count), with: chunk)
        covered.insert(ByteRange(start: offset, end: offset + Int64(chunk.count) - 1))
        delivered += Int64(chunk.count)
        list.append((offset, chunk.count))
    }

    var bytes: Data { lock.lock(); defer { lock.unlock() }; return data }
    var deliveredBytes: Int64 { lock.lock(); defer { lock.unlock() }; return delivered }
    var coveredBytes: Int64 { lock.lock(); defer { lock.unlock() }; return covered.byteCount }
    var calls: [(offset: Int64, count: Int)] { lock.lock(); defer { lock.unlock() }; return list }
}

private struct DiskError: Error, Equatable {}

final class BTRBulkDownloadTests: XCTestCase {
    func testEveryByteComesOnceWithItsPlaceInTheFile() async throws {
        let client = FakeMediaClient(total: 6 * Int64(MiB))
        let d = bulkDownloader(client)
        let range = span(100_000, 3 * MiB + 4321)
        let sink = ScatterSink(range)
        let total = try await d.downloadScattered(range, track: bulkTrack(d), priority: 100) { data, offset in
            sink.add(data, at: offset)
        }
        XCTAssertEqual(total, client.total)
        XCTAssertEqual(sink.bytes, btrPattern(range.start, Int(range.length)))
        XCTAssertEqual(sink.coveredBytes, range.length)
        XCTAssertEqual(sink.deliveredBytes, range.length, "no byte twice")
        XCTAssertEqual(Set(client.requests.map(\.host)), [bulkHostA, bulkHostB], "spread over the nodes")
        XCTAssertGreaterThan(client.peakInFlight, 1, "the pieces run side by side")
        // 13 pieces of at most 256 KiB, each asked for once.
        XCTAssertEqual(client.requests.count, 13)
        XCTAssertTrue(client.requests.allSatisfy { $0.range.length <= Int64(256 * KiB) })
        XCTAssertEqual(client.requests.map(\.range.length).reduce(0, +), range.length)
    }

    func testPiecesGrowFromTheLowerBoundToSecondsOfAConnection() async throws {
        let client = FakeMediaClient(total: 64 * Int64(MiB))
        let d = bulkDownloader(client, tuning: bulkTuning(minPiece: MiB, maxPiece: 4 * MiB))
        let track = bulkTrack(d)
        // Nothing measured yet: the lower bound, so a short file still uses many connections.
        _ = try await d.downloadScattered(span(0, 4 * MiB), track: track, priority: 100) { _, _ in }
        XCTAssertEqual(client.requests.map(\.range.length), Array(repeating: Int64(MiB), count: 4))
        // The fake answers at once, so a connection is "fast": the upper bound from now on.
        let before = client.requests.count
        _ = try await d.downloadScattered(span(8 * MiB, 16 * MiB), track: track, priority: 100) { _, _ in }
        // (A piece may be asked for twice: the fake needs a moment to make 4 MiB, and a second copy starts.)
        let later = Set(client.requests.dropFirst(before).map(\.range))
        XCTAssertEqual(later, Set((0..<4).map { span(8 * MiB + $0 * 4 * MiB, 4 * MiB) }))
    }

    func testThePieceSizeFollowsTheMeasuredConnection() {
        let meter = BTRMeter()
        XCTAssertEqual(meter.bulkPieceBytes(seconds: 3, minimum: MiB, maximum: 4 * MiB), MiB, "unmeasured")
        meter.record(bytes: 512 * KiB, elapsedMs: 1000) // 512 KiB/s
        XCTAssertEqual(meter.bulkPieceBytes(seconds: 3, minimum: MiB, maximum: 4 * MiB), 1536 * KiB)
        XCTAssertEqual(meter.bulkPieceBytes(seconds: 1, minimum: MiB, maximum: 4 * MiB), MiB, "never under the lower bound")
        XCTAssertEqual(meter.bulkPieceBytes(seconds: 60, minimum: MiB, maximum: 4 * MiB), 4 * MiB)
        XCTAssertEqual(meter.bulkPieceBytes(seconds: 3, minimum: 8 * MiB, maximum: 4 * MiB), 8 * MiB, "bounds the wrong way round")
        XCTAssertEqual(meter.bulkPieceBytes(seconds: 3, minimum: 0, maximum: 0), 64 * KiB)
    }

    func testAPieceThatStopsIsFinishedByAnotherNodeFromWhereItGot() async throws {
        let client = FakeMediaClient(total: 4 * Int64(MiB))
        // A sends the first 200 KiB of whatever it is asked and then nothing more.
        client.set(bulkHostA, .steps([(bytes: 200 * KiB, afterMs: 0)]))
        let d = bulkDownloader(client, tuning: bulkTuning(minPiece: 512 * KiB))
        let range = span(0, MiB)
        let sink = ScatterSink(range)
        _ = try await d.downloadScattered(range, track: bulkTrack(d), priority: 100) { data, offset in
            sink.add(data, at: offset)
        }
        XCTAssertEqual(sink.bytes, btrPattern(0, MiB))
        XCTAssertEqual(sink.deliveredBytes, range.length, "what A delivered is not asked for or delivered again")
        // Two pieces of 512 KiB, one tried first on each node: B has its own whole, and A's from 200 KiB on.
        let fromB = client.requests.filter { $0.host == bulkHostB }.map(\.range.length).sorted()
        XCTAssertEqual(fromB, [Int64(312 * KiB), Int64(512 * KiB)])
    }

    func testAConsumerThatCannotTakeTheBytesEndsTheRangeWithItsOwnError() async {
        let client = FakeMediaClient(total: 8 * Int64(MiB))
        let d = bulkDownloader(client)
        let range = span(0, 2 * MiB)
        do {
            _ = try await d.downloadScattered(range, track: bulkTrack(d), priority: 100) { _, _ in throw DiskError() }
            XCTFail("the range cannot succeed")
        } catch {
            XCTAssertTrue(error is DiskError, "\(error)")
        }
        // No tour of every node for an error that is not theirs, and no node blamed for it.
        XCTAssertLessThanOrEqual(client.requests.count, 8, "8 pieces, each asked for once at most")
        XCTAssertTrue(d.stats.nodes.allSatisfy { $0.state == .healthy || $0.state == .untested }, "\(d.stats.nodes)")
    }

    func testCancellingStopsIt() async {
        let client = FakeMediaClient(total: 8 * Int64(MiB))
        client.defaultBehavior = .hang
        let d = bulkDownloader(client)
        let track = bulkTrack(d)
        let task = Task {
            try await d.downloadScattered(span(0, 2 * MiB), track: track, priority: 100) { _, _ in }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let started = Date()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testEveryNodeFailingIsAFailureAndWhatCameStaysGood() async {
        let client = FakeMediaClient(total: 8 * Int64(MiB))
        client.set(bulkHostA, .status(403))
        client.set(bulkHostB, .truncated(bytes: 100 * KiB))
        let d = bulkDownloader(client, tuning: bulkTuning(minPiece: 512 * KiB))
        let range = span(0, MiB)
        let sink = ScatterSink(range)
        do {
            _ = try await d.downloadScattered(range, track: bulkTrack(d), priority: 100) { data, offset in
                sink.add(data, at: offset)
            }
            XCTFail("no node can finish a piece")
        } catch {
            XCTAssertFalse(error is CancellationError, "\(error)")
        }
        // Whatever was handed over is the file's bytes at the offsets given.
        let whole = btrPattern(0, MiB)
        for call in sink.calls {
            let at = Int(call.offset)
            XCTAssertEqual(sink.bytes.subdata(in: at..<(at + call.count)), whole.subdata(in: at..<(at + call.count)))
        }
        XCTAssertGreaterThan(sink.deliveredBytes, 0)
        XCTAssertLessThan(sink.coveredBytes, range.length)
    }

    func testADownloaderWithoutABulkPathDeliversInOrderWithOffsets() async throws {
        let file = btrPattern(0, 300 * KiB)
        let fake = EngineFakeDownloader(files: [.video: file])
        fake.chunkSize = 64 * KiB
        let track = fake.makeTrack(kind: .video, urls: [btrMediaURL(bulkHostA)], routeKey: "r")
        let range = span(10_000, 200 * KiB)
        let sink = ScatterSink(range)
        _ = try await fake.downloadScattered(range, track: track, priority: 100) { data, offset in
            sink.add(data, at: offset)
        }
        XCTAssertEqual(sink.bytes, file.subdata(in: 10_000..<(10_000 + 200 * KiB)))
        XCTAssertEqual(sink.deliveredBytes, range.length)
        XCTAssertEqual(sink.calls.map(\.offset), sink.calls.map(\.offset).sorted(), "in file order")
        XCTAssertEqual(sink.calls.first?.offset, 10_000)
        XCTAssertGreaterThan(sink.calls.count, 1)
        XCTAssertEqual(fake.calls.map(\.rangeKind), [.ordinary])
    }

    func testTheOrderedCursorCountsAlong() {
        let cursor = BTROrderedCursor(1000)
        XCTAssertEqual(cursor.advance(by: 10), 1000)
        XCTAssertEqual(cursor.advance(by: 0), 1010)
        XCTAssertEqual(cursor.advance(by: 5), 1010)
        XCTAssertEqual(cursor.advance(by: 1), 1015)
    }
}

// MARK: - The offline job on the bulk path

final class OfflineScatteredJobTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("offline-bulk-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private var file: URL { root.appendingPathComponent("video.mp4.part") }

    private func job(_ client: FakeMediaClient, written: OfflineRangeSet = OfflineRangeSet(), total: Int64 = 0,
                     scattered: Bool = true, lanes: Int = 3, chunk: Int = 2 * MiB, minPiece: Int = 256 * KiB,
                     concurrency: Int = 8) -> OfflineDownloadJob {
        var config = OfflineJobConfig()
        config.chunkBytes = Int64(chunk)
        config.lanes = lanes
        config.retryPauseMs = 10
        config.progressIntervalMs = 20
        config.scattered = scattered
        // Pieces of one size: the fake answers at once, which would make every piece as large as allowed.
        let downloader = bulkDownloader(client, config: bulkConfig(concurrency: concurrency),
                                        tuning: bulkTuning(minPiece: minPiece, maxPiece: minPiece))
        let source = OfflineSource(urls: [btrMediaURL(bulkHostA)], quality: 80, qualityTitle: "1080P 高清")
        return OfflineDownloadJob(taskID: "bulk-\(UUID().uuidString)", fileURL: file, written: written, total: total,
                                  config: config, downloader: downloader, resolve: { source })
    }

    func testAFileOfManyPiecesIsWrittenWhereEachBelongs() async throws {
        let client = FakeMediaClient(total: 7 * Int64(MiB) + 54321)
        let outcome = await job(client).run()
        guard case .completed(let p) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(p.written.covers(total: client.total))
        XCTAssertEqual(try Data(contentsOf: file), btrPattern(0, Int(client.total)))
        XCTAssertEqual(p.written.spans.count, 1, "one whole file in the end")
        XCTAssertGreaterThan(client.peakInFlight, 3, "more than one piece per range in flight")
    }

    func testTheSameFileEitherWay() async throws {
        let client = FakeMediaClient(total: 5 * Int64(MiB) + 7)
        guard case .completed = await job(client, scattered: true).run() else { return XCTFail("bulk") }
        let bulk = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        guard case .completed = await job(FakeMediaClient(total: client.total), scattered: false).run() else {
            return XCTFail("in order")
        }
        XCTAssertEqual(try Data(contentsOf: file), bulk)
        XCTAssertEqual(bulk, btrPattern(0, Int(client.total)))
    }

    func testOnlyTheHolesOfAnInterruptedRunAreFetched() async throws {
        let total = 6 * MiB
        let client = FakeMediaClient(total: Int64(total))
        // What a run that was stopped left behind: pieces from all over the file, and gaps between them.
        let kept = [span(0, 300 * KiB), span(MiB, 700 * KiB), span(3 * MiB + 5, MiB), span(5 * MiB, MiB)]
        var onDisk = Data(count: total)
        for r in kept {
            onDisk.replaceSubrange(Int(r.start)..<Int(r.end + 1), with: btrPattern(r.start, Int(r.length)))
        }
        try onDisk.write(to: file)
        let outcome = await job(client, written: OfflineRangeSet(kept), total: Int64(total)).run()
        guard case .completed(let p) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(p.written.covers(total: Int64(total)))
        XCTAssertEqual(try Data(contentsOf: file), btrPattern(0, total))
        // Apart from the probe at the head of the file, nothing that was already there is asked for again.
        let have = OfflineRangeSet(kept)
        for request in client.requests where request.range != OfflineRangePlanner.probeRange {
            XCTAssertEqual(have.missing(in: request.range), [request.range], "\(request.range) overlaps what was kept")
        }
        let missing = Int64(total) - kept.reduce(0) { $0 + $1.length }
        let asked = client.requests.filter { $0.range != OfflineRangePlanner.probeRange }.map(\.range.length).reduce(0, +)
        XCTAssertEqual(asked, missing)
    }

    func testStoppingKeepsWhatCameAndTheNextRunFinishes() async throws {
        let total = 4 * MiB
        let slow = FakeMediaClient(total: Int64(total))
        slow.defaultBehavior = .trickle(chunk: 32 * KiB, intervalMs: 20)
        let first = job(slow, lanes: 2, chunk: 2 * MiB, minPiece: 512 * KiB)
        let running = Task { await first.run() }
        try? await Task.sleep(nanoseconds: 250_000_000)
        running.cancel()
        guard case .cancelled(let stopped) = await running.value else { return XCTFail("not cancelled") }
        let got = stopped.written.byteCount
        XCTAssertGreaterThan(got, 0)
        XCTAssertLessThan(got, Int64(total))
        XCTAssertGreaterThan(stopped.written.spans.count, 1, "pieces from several places, not one prefix")
        // What the manifest says is on disk is on disk.
        let disk = try Data(contentsOf: file)
        for s in stopped.written.spans {
            let r = Int(s.start)..<Int(s.end + 1)
            XCTAssertEqual(disk.subdata(in: r), btrPattern(s.start, r.count))
        }

        let fast = FakeMediaClient(total: Int64(total))
        let outcome = await job(fast, written: stopped.written, total: stopped.total, lanes: 2, chunk: 2 * MiB,
                                minPiece: 512 * KiB).run()
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(try Data(contentsOf: file), btrPattern(0, total))
        let again = fast.requests.filter { $0.range != OfflineRangePlanner.probeRange }.map(\.range.length).reduce(0, +)
        XCTAssertEqual(again, Int64(total) - got, "only what was missing")
    }

    func testAFullDiskFailsTheRunAtOnce() async throws {
        let client = FakeMediaClient(total: 4 * Int64(MiB))
        // The partial file's place is taken by a directory: nothing can be written there.
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let outcome = await job(client).run()
        guard case .failed(let error, _) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(error is OfflineDownloadError, "\(error)")
        XCTAssertEqual(client.requests.count, 0, "nothing is fetched for a file that cannot be written")
    }
}

import Foundation
import Combine

// 离线缓存 manager: the persisted task queue (FIFO; 「同时缓存」 files download at once and share the 「下载线程数」
// connections, see `OfflineSpeedPlan`), pause / resume / retry /
// delete, storage usage, the danmaku stored with each part, the record of what was watched from the cache (and its
// way to the account's history), the network the downloads may use, and the app lifecycle (downloads stop while the
// app is in the background and continue when it returns, from the bytes already on disk). The UI binds to it as an
// ObservableObject; the app-wide instance (`OfflineDownloadManager.shared`, live wiring) is defined in UI/Offline.

/// What the finished file turned out to be (read from it by the app, which has AVFoundation).
struct OfflineMediaFacts: Equatable {
    var duration: Double = 0
    /// As displayed (rotation applied).
    var width = 0
    var height = 0
}

@MainActor
final class OfflineDownloadManager: ObservableObject {
    struct Dependencies {
        var layout: OfflineStorageLayout
        /// playurl → the file's URLs (and the quality the server returned).
        var resolveSource: (OfflineTask) async throws -> OfflineSource
        /// A fresh BTR downloader for every file of every run.
        var makeDownloader: (_ config: @escaping () -> BTRConfig) -> BTRDownloading
        /// Live acceleration settings: CDN mode, custom hosts, threads, 加速 on / off.
        var settings: () -> AccelerationSettings
        var job = OfflineJobConfig()
        var maxActiveTasks = 1
        /// 「下载线程数」: connections the whole queue may use, shared by the files downloading at once
        /// (`OfflineSpeedPlan`). nil: every file gets the 加速 settings' own thread count and `job.lanes`.
        var threads: (() -> Int)? = nil
        /// 「同时缓存」: files downloading at once (nil: `maxActiveTasks`).
        var parallel: (() -> Int)? = nil
        /// Progress is written to the manifest at most this often (state changes immediately).
        var persistIntervalMs: Double = 3000
        var clock: MonotonicClock = SystemClock.shared
        var now: () -> Date = { Date() }
        /// Joins a DASH pair into one MP4.
        var mux: OfflineMux = { _, _, _ in throw OfflineDownloadError.mergeFailed("") }
        /// Looks into a finished file (its real length and shape); nil when it cannot.
        var inspect: (URL) async -> OfflineMediaFacts? = { _ in nil }
        /// Every danmaku of a part; nil when they cannot be fetched now.
        var fetchDanmaku: (OfflineTask) async -> OfflineDanmakuFile? = { _ in nil }
        var network: () -> OfflineNetworkState = { OfflineNetworkState() }
        /// 「仅在 Wi-Fi 下缓存」.
        var wifiOnly: () -> Bool = { false }
        /// 「记录观看历史」, the signed-in account, and one report on its way to that account's history (false:
        /// not delivered, try again later).
        var reportsHistory: () -> Bool = { false }
        var accountMid: () -> Int64? = { nil }
        var sendHistory: (OfflineHistoryReport) async -> Bool = { _ in false }
    }

    /// Every task, in queue order (oldest first).
    @Published private(set) var tasks: [OfflineTask] = []
    /// Bytes per second of the running downloads, by task id.
    @Published private(set) var speeds: [String: Double] = [:]
    /// Free space on the device (nil when unknown), refreshed by `refreshStorage()`.
    @Published private(set) var freeDiskBytes: Int64?
    /// Tasks whose video and audio are being joined right now.
    @Published private(set) var merging: Set<String> = [] {
        didSet { syncBudget() }
    }
    /// Why nothing downloads although tasks wait (nil: nothing holds them back).
    @Published private(set) var hold: OfflineHold?

    let dependencies: Dependencies
    private var active: [String: OfflineActiveRun] = [:] {
        didSet { syncBudget() }
    }
    /// The connections of the queue, split between the files that are downloading (not the ones being joined).
    private let budget = OfflineThreadBudget()
    /// CDN hosts the last files gave up on: the next ones do not start with them.
    private let nodeMemory = OfflineNodeMemory()
    /// Runs of deleted tasks that are still winding down: a task queued again under the same id waits for them (one
    /// writer per file).
    private var draining: [String: OfflineActiveRun] = [:]
    /// The app is in the background: nothing starts until `resumeAfterSuspend()`.
    private var suspended = false
    private var lastPersistMs = -Double.infinity
    /// Restarts from zero after the file changed on the server, per task (at most one per app run).
    private var restarts: [String: Int] = [:]
    /// 「仍然下载」 was answered for the mobile data in use; ends when the device leaves it.
    private var allowMeteredOnce = false
    /// Parts whose danmaku are still to fetch, one at a time (`forcedDanmaku`: again although stored).
    private var danmakuQueue: [String] = []
    private var forcedDanmaku: Set<String> = []
    private var danmakuWorker: Task<Void, Never>?
    private(set) var outbox = OfflineHistoryOutbox()
    private var sendingHistory = false
    private let io = DispatchQueue(label: "bili.offline.io", qos: .utility)

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
        let layout = dependencies.layout
        OfflineStorageIO.prepareRoot(layout.root)
        var loaded = OfflineStorageIO.readTasks(layout)
        for i in loaded.indices {
            switch loaded[i].state {
            case .downloading:
                // Interrupted by the app being killed: continue where the file stopped.
                loaded[i].state = .waiting
            case .completed where !FileManager.default.fileExists(atPath: layout.videoURL(for: loaded[i].id).path):
                loaded[i].state = .failed
                loaded[i].errorMessage = OfflineDownloadError.fileMissing.errorDescription
                loaded[i].written = OfflineRangeSet()
                loaded[i].totalBytes = 0
                loaded[i].audioWritten = OfflineRangeSet()
                loaded[i].audioTotalBytes = 0
                loaded[i].completedAt = nil
            default:
                break
            }
        }
        tasks = loaded
        // Synchronously, before anything is queued: a new task may reuse the directory name of an orphan.
        OfflineStorageIO.removeOrphans(layout, keeping: Set(loaded.map(\.id)))
        outbox = OfflineStorageIO.readOutbox(layout)
        refreshStorage()
        schedule()
        retryDanmaku()
        flushHistory()
    }

    // MARK: Queries

    /// 正在缓存: everything not completed, queue order.
    var pendingTasks: [OfflineTask] { tasks.filter { !$0.isCompleted } }

    /// 已缓存: newest first.
    var completedTasks: [OfflineTask] {
        tasks.filter(\.isCompleted).sorted { ($0.completedAt ?? $0.createdAt) > ($1.completedAt ?? $1.createdAt) }
    }

    func task(id: String) -> OfflineTask? { tasks.first { $0.id == id } }

    func task(aid: Int64, bvid: String, cid: Int64) -> OfflineTask? {
        task(id: OfflineTask.makeID(aid: aid, bvid: bvid, cid: cid))
    }

    /// The finished file of a completed task (nil while downloading or when the file is gone).
    func localFileURL(for task: OfflineTask) -> URL? {
        guard task.isCompleted else { return nil }
        let url = dependencies.layout.videoURL(for: task.id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The danmaku stored with a part (nil: none were asked for, or they are not there yet).
    func danmakuFileURL(for task: OfflineTask) -> URL? {
        guard task.hasDanmaku else { return nil }
        let url = dependencies.layout.danmakuURL(for: task.id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// A run of this task is still going (it may be winding down after 暂停).
    func isActive(_ id: String) -> Bool { active[id] != nil || draining[id] != nil }

    /// Bytes the cache takes on disk.
    var usedBytes: Int64 { tasks.reduce(0) { $0 + $1.receivedBytes } }

    /// The queue as a whole: how many, how much of how much, how fast.
    var summary: OfflineQueueSummary { OfflineQueueSummary(pending: pendingTasks, speeds: speeds) }

    /// No pending task is downloading or waiting (全部开始 instead of 全部暂停).
    var isAllPaused: Bool {
        pendingTasks.allSatisfy { $0.state == .paused || $0.state == .failed }
    }

    func refreshStorage() {
        freeDiskBytes = OfflineStorageIO.availableCapacity(at: dependencies.layout.root)
    }

    // MARK: Commands

    /// Queues new tasks. A task already in the list is not added again (a paused / failed one is resumed, and one
    /// that had no danmaku gets them when the new request asks for them). Returns how many were added.
    @discardableResult
    func enqueue(_ new: [OfflineTask]) -> Int {
        var added = 0
        var wantDanmaku: [String] = []
        for var task in new {
            if let i = index(of: task.id) {
                if tasks[i].state == .paused || tasks[i].state == .failed {
                    tasks[i].state = .waiting
                    tasks[i].errorMessage = nil
                }
                if task.wantsDanmaku, !tasks[i].wantsDanmaku {
                    tasks[i].wantsDanmaku = true
                    tasks[i].danmakuState = .pending
                    if tasks[i].isCompleted { wantDanmaku.append(task.id) }
                }
                continue
            }
            task.state = .waiting
            task.written = OfflineRangeSet()
            task.totalBytes = 0
            task.audioWritten = OfflineRangeSet()
            task.audioTotalBytes = 0
            task.container = .progressive
            task.videoCodec = ""
            task.audioId = 0
            task.quality = 0
            task.errorMessage = nil
            task.completedAt = nil
            task.lastPosition = 0
            task.lastPlayedAt = nil
            task.watched = false
            task.danmakuState = task.wantsDanmaku ? .pending : .none
            task.danmakuCount = 0
            task.danmakuSavedAt = nil
            task.createdAt = dependencies.now()
            tasks.append(task)
            added += 1
        }
        persist(force: true)
        schedule()
        queueDanmaku(wantDanmaku)
        return added
    }

    func pause(_ id: String) {
        guard let i = index(of: id), tasks[i].state == .waiting || tasks[i].state == .downloading else { return }
        tasks[i].state = .paused
        speeds[id] = nil
        active[id]?.cancel()
        persist(force: true)
        schedule()
    }

    /// 继续 / 重试.
    func resume(_ id: String) {
        guard let i = index(of: id), tasks[i].state == .paused || tasks[i].state == .failed else { return }
        tasks[i].state = .waiting
        tasks[i].errorMessage = nil
        persist(force: true)
        schedule()
    }

    /// Tap on a pending row: pause what runs or waits, resume what is paused or failed.
    func toggle(_ id: String) {
        guard let task = task(id: id) else { return }
        switch task.state {
        case .waiting, .downloading: pause(id)
        case .paused, .failed: resume(id)
        case .completed: break
        }
    }

    func pauseAll() {
        for task in pendingTasks where task.state == .waiting || task.state == .downloading {
            if let i = index(of: task.id) { tasks[i].state = .paused }
            speeds[task.id] = nil
            active[task.id]?.cancel()
        }
        persist(force: true)
    }

    func resumeAll() {
        for task in pendingTasks where task.state == .paused || task.state == .failed {
            if let i = index(of: task.id) {
                tasks[i].state = .waiting
                tasks[i].errorMessage = nil
            }
        }
        persist(force: true)
        schedule()
    }

    /// Removes the tasks and their files (a running download is stopped first).
    func delete(_ ids: [String]) {
        let doomed = Set(ids)
        guard !doomed.isEmpty else { return }
        tasks.removeAll { doomed.contains($0.id) }
        danmakuQueue.removeAll { doomed.contains($0) }
        for id in doomed {
            if let run = active.removeValue(forKey: id) {
                run.cancel()
                draining[id] = run
            }
            speeds[id] = nil
            merging.remove(id)
            forcedDanmaku.remove(id)
            removeFiles(id)
        }
        persist(force: true)
        schedule()
        refreshStorage()
    }

    // MARK: Play records

    /// Where 继续播放 starts next time.
    func savePosition(_ id: String, seconds: Double) {
        recordPlayback(id, position: seconds)
    }

    /// The offline player says where a part is (leaving it, switching part, the app going away) or that it played
    /// to its end. Kept with the task, and queued for the account's history when 「记录观看历史」 is on.
    func recordPlayback(_ id: String, position: Double, finished: Bool = false) {
        guard let i = index(of: id), position.isFinite else { return }
        // A part that ended starts from the beginning next time.
        let value = finished ? 0 : max(0, position)
        let moved = abs(tasks[i].lastPosition - value) >= 1 || (finished && tasks[i].lastPosition != 0)
        guard moved || (finished && !tasks[i].watched) || tasks[i].lastPlayedAt == nil else { return }
        let now = dependencies.now()
        tasks[i].lastPosition = value
        tasks[i].lastPlayedAt = now
        if finished { tasks[i].watched = true }
        persist(force: true)
        guard dependencies.reportsHistory(), let mid = dependencies.accountMid(),
              let report = OfflineHistoryReport(task: tasks[i], position: position, finished: finished, mid: mid, at: now)
        else { return }
        outbox.record(report)
        persistOutbox()
        flushHistory()
    }

    /// Hands what was watched offline to the account's history, when 「记录观看历史」 is on and there is a network;
    /// with the setting off the reports are dropped unsent.
    func flushHistory() {
        guard !sendingHistory else { return }
        let decision = OfflineHistoryPolicy.decide(outbox, reportingOn: dependencies.reportsHistory(),
                                                   mid: dependencies.accountMid(),
                                                   online: dependencies.network().isOnline)
        switch decision {
        case .wait:
            return
        case .discard:
            outbox.removeAll()
            persistOutbox()
        case .send(let reports):
            sendingHistory = true
            let send = dependencies.sendHistory
            Task { [weak self] in
                var delivered = 0
                for report in reports {
                    guard await send(report) else { break }
                    delivered += 1
                    self?.historySent(report)
                }
                self?.historyRoundEnded(allDelivered: delivered == reports.count)
            }
        }
    }

    private func historySent(_ report: OfflineHistoryReport) {
        // A newer position recorded meanwhile stays for the next round.
        outbox.remove(report)
        persistOutbox()
    }

    private func historyRoundEnded(allDelivered: Bool) {
        sendingHistory = false
        // Only after a round that got through: a failed one waits for the next occasion.
        if allDelivered, !outbox.isEmpty { flushHistory() }
    }

    // MARK: Danmaku

    /// 「更新弹幕」 / 「下载弹幕」 for parts in the list: fetched again and stored, whatever was there.
    func refreshDanmaku(_ ids: [String]) {
        var queued: [String] = []
        for id in ids {
            guard let i = index(of: id) else { continue }
            tasks[i].wantsDanmaku = true
            if tasks[i].danmakuState != .saved { tasks[i].danmakuState = .pending }
            forcedDanmaku.insert(id)
            queued.append(id)
        }
        guard !queued.isEmpty else { return }
        persist(force: true)
        queueDanmaku(queued)
    }

    /// Danmaku that were asked for and are not stored yet (a fetch that failed, an app closed too early).
    func retryDanmaku() {
        queueDanmaku(tasks.filter { $0.wantsDanmaku && $0.isCompleted && $0.danmakuState != .saved }.map(\.id))
    }

    private func queueDanmaku(_ ids: [String]) {
        for id in ids where !danmakuQueue.contains(id) { danmakuQueue.append(id) }
        guard danmakuWorker == nil, !danmakuQueue.isEmpty, dependencies.network().isOnline else { return }
        danmakuWorker = Task { [weak self] in
            while let self, let id = self.nextDanmaku() {
                await self.fetchDanmaku(id)
            }
            self?.danmakuWorker = nil
        }
    }

    private func nextDanmaku() -> String? {
        while !danmakuQueue.isEmpty {
            let id = danmakuQueue.removeFirst()
            guard let task = task(id: id), task.wantsDanmaku else { continue }
            if task.danmakuState != .saved || forcedDanmaku.contains(id) { return id }
        }
        return nil
    }

    private func fetchDanmaku(_ id: String) async {
        guard let snapshot = task(id: id) else { return }
        let file = await dependencies.fetchDanmaku(snapshot)
        forcedDanmaku.remove(id)
        // Deleted while it was fetched: nothing to store it with.
        guard index(of: id) != nil else { return }
        var stored = false
        if let file { stored = await Self.store(file, at: dependencies.layout.danmakuURL(for: id)) }
        guard let i = index(of: id) else {
            // Deleted while it was written: the write may have brought its directory back.
            if !isActive(id) { removeFiles(id) }
            return
        }
        if stored, let file {
            tasks[i].danmakuState = .saved
            tasks[i].danmakuCount = file.items.count
            tasks[i].danmakuSavedAt = file.fetchedAt
        } else if tasks[i].danmakuState != .saved {
            // What was stored before stays usable when a refresh fails.
            tasks[i].danmakuState = .failed
        }
        persist(force: true)
    }

    private nonisolated static func store(_ file: OfflineDanmakuFile, at url: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: (try? file.write(to: url)) != nil)
            }
        }
    }

    // MARK: Network

    /// The connection or 「仅在 Wi-Fi 下缓存」 changed: downloads stop where they may not run (their bytes stay) and
    /// go on where they may; with a network back, danmaku and history reports that were owed are sent for.
    func networkChanged() {
        let network = dependencies.network()
        if !network.isMetered { allowMeteredOnce = false }
        if currentHold() != nil {
            for (id, run) in active {
                if let i = index(of: id), tasks[i].state == .downloading { tasks[i].state = .waiting }
                speeds[id] = nil
                run.cancel()
            }
            persist(force: true)
        }
        schedule()
        guard network.isOnline else { return }
        retryDanmaku()
        flushHistory()
    }

    /// 「仍然下载」: this stretch of mobile data may be used.
    func allowMeteredNetwork() {
        allowMeteredOnce = true
        schedule()
    }

    /// Starting a cache now would use mobile data although 「仅在 Wi-Fi 下缓存」 is on.
    var wouldUseMeteredNetwork: Bool {
        OfflineNetworkPolicy.shouldAsk(dependencies.network(), wifiOnly: dependencies.wifiOnly(),
                                       allowMeteredOnce: allowMeteredOnce)
    }

    private func currentHold() -> OfflineHold? {
        OfflineNetworkPolicy.hold(dependencies.network(), wifiOnly: dependencies.wifiOnly(),
                                  allowMeteredOnce: allowMeteredOnce)
    }

    // MARK: App lifecycle

    /// The app went to the background: running downloads stop (their bytes stay) and wait for the foreground.
    func suspend() {
        guard !suspended else { return }
        suspended = true
        for (id, run) in active {
            if let i = index(of: id), tasks[i].state == .downloading { tasks[i].state = .waiting }
            speeds[id] = nil
            run.cancel()
        }
        persist(force: true)
    }

    /// The app is in the foreground again.
    func resumeAfterSuspend() {
        guard suspended else { return }
        suspended = false
        refreshStorage()
        networkChanged()
    }

    /// Blocks until queued manifest writes are done (tests, app termination).
    func flush() {
        io.sync {}
    }

    // MARK: Queue

    private func index(of id: String) -> Int? { tasks.firstIndex { $0.id == id } }

    private func schedule() {
        guard !suspended else { return }
        let now = currentHold()
        if hold != now { hold = now }
        guard now == nil else { return }
        let limit = dependencies.parallel.map { OfflineSpeedPlan.parallel($0()) } ?? max(1, dependencies.maxActiveTasks)
        for task in tasks where task.state == .waiting && active[task.id] == nil && draining[task.id] == nil {
            guard active.count < limit else { return }
            start(task.id)
        }
    }

    /// 「下载线程数」 or 「同时缓存」 changed: the running downloads take their new share with their next range, and
    /// more files start if more may run.
    func speedSettingsChanged() {
        syncBudget()
        schedule()
    }

    /// Connections the queue is using at most right now (0: no 「下载线程数」 is set up).
    var threadLimit: Int { dependencies.threads.map { OfflineSpeedPlan.threads($0()) } ?? 0 }

    private func syncBudget() {
        guard let threads = dependencies.threads else { return }
        budget.set(total: threads(), downloading: active.keys.filter { !merging.contains($0) }.count)
    }

    private func start(_ id: String) {
        guard let i = index(of: id) else { return }
        tasks[i].state = .downloading
        tasks[i].errorMessage = nil
        let snapshot = tasks[i]
        let settings = dependencies.settings()
        let threads = dependencies.threads.map { OfflineSpeedPlan.threads($0()) }
        var config = Self.jobConfig(dependencies.job, settings: settings, threads: threads)
        config.onNodes = Self.nodeRecorder(nodeMemory, now: dependencies.now)
        let run = OfflineTaskRun(task: snapshot, layout: dependencies.layout, config: config,
                                 makeDownloader: Self.downloaderFactory(dependencies.makeDownloader,
                                                                        config: Self.btrConfig(settings, threads: threads),
                                                                        budget: threads == nil ? nil : budget,
                                                                        memory: nodeMemory, now: dependencies.now),
                                 clock: dependencies.clock,
                                 resolve: Self.boundResolver(dependencies.resolveSource, task: snapshot),
                                 mux: dependencies.mux)
        let handle = OfflineActiveRun(job: run)
        active[id] = handle
        // Detached: the run and its callbacks work off the main actor; results hop back to it.
        handle.task = Task.detached(priority: .utility) { [weak self] in
            let outcome = await run.run(
                onSource: { source in
                    Task { @MainActor [weak self] in self?.runReported(id, run, source: source) }
                },
                onProgress: { progress in
                    Task { @MainActor [weak self] in self?.runReported(id, run, progress: progress) }
                })
            await self?.runFinished(id, job: run, outcome: outcome)
        }
        persist(force: true)
        // The danmaku come with the part that is being cached, not all at once for a long queue.
        if snapshot.wantsDanmaku, snapshot.danmakuState != .saved { queueDanmaku([id]) }
    }

    private func runReported(_ id: String, _ job: OfflineTaskRun, source: OfflineSource) {
        guard active[id]?.job === job, let i = index(of: id) else { return }
        if source.quality > 0 {
            tasks[i].quality = source.quality
            tasks[i].qualityTitle = source.qualityTitle
        }
        if tasks[i].container != source.container {
            // What was on disk belonged to the other kind of file (the run dropped it too).
            tasks[i].written = OfflineRangeSet()
            tasks[i].totalBytes = 0
            tasks[i].audioWritten = OfflineRangeSet()
            tasks[i].audioTotalBytes = 0
        }
        tasks[i].container = source.container
        tasks[i].videoCodec = source.videoCodec
        tasks[i].audioId = source.audioId
        if source.estimatedBytes > 0 { tasks[i].estimatedBytes = source.estimatedBytes }
        // A part never played from the cache starts where the account had got to online.
        if source.accountPosition > 0, tasks[i].lastPlayedAt == nil, tasks[i].lastPosition == 0 {
            tasks[i].lastPosition = source.accountPosition
        }
    }

    private func runReported(_ id: String, _ job: OfflineTaskRun, progress: OfflineRunProgress) {
        guard active[id]?.job === job, let i = index(of: id), tasks[i].state == .downloading else { return }
        apply(progress, at: i)
        speeds[id] = progress.isMerging ? nil : progress.bytesPerSecond
        if progress.isMerging != merging.contains(id) {
            if progress.isMerging { merging.insert(id) } else { merging.remove(id) }
        }
        persist(force: false)
    }

    private func runFinished(_ id: String, job: OfflineTaskRun, outcome: OfflineRunOutcome) {
        if draining[id]?.job === job {
            // Deleted while it ran: it may have recreated the directory (unless the task was queued again).
            draining[id] = nil
            if index(of: id) == nil { removeFiles(id) }
            schedule()
            return
        }
        guard active[id]?.job === job else { return }
        active[id] = nil
        speeds[id] = nil
        merging.remove(id)
        guard let i = index(of: id) else {
            removeFiles(id)
            schedule()
            return
        }
        switch outcome {
        case .completed(let p):
            do {
                try OfflineStorageIO.finalize(dependencies.layout, id: id, container: p.container)
                let size = OfflineStorageIO.fileSize(dependencies.layout.videoURL(for: id))
                tasks[i].state = .completed
                tasks[i].container = p.container
                tasks[i].totalBytes = size > 0 ? size : p.total
                tasks[i].written = OfflineRangeSet([ByteRange(start: 0, end: max(0, tasks[i].totalBytes - 1))])
                tasks[i].audioWritten = OfflineRangeSet()
                tasks[i].audioTotalBytes = 0
                tasks[i].completedAt = dependencies.now()
                tasks[i].errorMessage = nil
                inspectFinishedFile(id)
                // Asked for and not there yet (the fetch failed while the video came down): once more.
                if tasks[i].wantsDanmaku, tasks[i].danmakuState != .saved { queueDanmaku([id]) }
            } catch {
                apply(p, at: i)
                tasks[i].state = .failed
                tasks[i].errorMessage = Self.message(for: OfflineFileWriter.mapped(error))
            }
            refreshStorage()
        case .cancelled(let p):
            apply(p, at: i)
            if tasks[i].state == .downloading { tasks[i].state = suspended ? .waiting : .paused }
        case .failed(let error, let p):
            apply(p, at: i)
            if (error as? OfflineDownloadError) == .sourceChanged, restarts[id, default: 0] < 1 {
                // A new file on the server: start it over once.
                restarts[id, default: 0] += 1
                tasks[i].written = OfflineRangeSet()
                tasks[i].totalBytes = 0
                tasks[i].audioWritten = OfflineRangeSet()
                tasks[i].audioTotalBytes = 0
                if tasks[i].state == .downloading { tasks[i].state = .waiting }
            } else if tasks[i].state == .downloading {
                tasks[i].state = .failed
                tasks[i].errorMessage = Self.message(for: error)
            }
        }
        persist(force: true)
        schedule()
    }

    private func apply(_ progress: OfflineRunProgress, at i: Int) {
        tasks[i].container = progress.container
        tasks[i].written = progress.written
        tasks[i].totalBytes = progress.total
        tasks[i].audioWritten = progress.audioWritten
        tasks[i].audioTotalBytes = progress.audioTotal
    }

    /// The length and shape a list entry could not know (a 合集 video queued from the list) come from the file.
    private func inspectFinishedFile(_ id: String) {
        let url = dependencies.layout.videoURL(for: id)
        let inspect = dependencies.inspect
        Task { [weak self] in
            guard let facts = await inspect(url), let self, let i = self.index(of: id) else { return }
            if facts.duration > 0, abs(self.tasks[i].duration - facts.duration) > 1 { self.tasks[i].duration = facts.duration }
            if facts.width > 0, facts.height > 0 { self.tasks[i].isVertical = facts.height > facts.width }
            self.persist(force: true)
        }
    }

    // MARK: Persistence

    private func persist(force: Bool) {
        let nowMs = dependencies.clock.nowMs()
        guard force || nowMs - lastPersistMs >= dependencies.persistIntervalMs else { return }
        lastPersistMs = nowMs
        let snapshot = tasks
        let layout = dependencies.layout
        io.async { OfflineStorageIO.writeTasks(snapshot, layout: layout) }
    }

    private func persistOutbox() {
        let snapshot = outbox
        let layout = dependencies.layout
        io.async { OfflineStorageIO.writeOutbox(snapshot, layout: layout) }
    }

    /// Synchronous (an unlink, even for a large file), so a task queued again right away never loses its new file.
    private func removeFiles(_ id: String) {
        try? FileManager.default.removeItem(at: dependencies.layout.directory(for: id))
    }

    // MARK: Helpers

    /// The user's CDN mode and custom hosts with a fixed thread count (the auto ladder follows the player's buffer,
    /// which a download does not have). With 「下载线程数」 (`threads`) that count, and a download is always spread
    /// over many connections: with 加速 off they go to the hosts Bilibili itself named, none is swapped in. Without
    /// it, `OfflineJobConfig.defaultThreads` for 自动 and else the manual count of the 加速 settings.
    nonisolated static func btrConfig(_ settings: AccelerationSettings, threads: Int? = nil) -> BTRConfig {
        var config = BTRConfig(settings: settings, maxAutoThreads: 32)
        config.autoConcurrency = false
        if let threads {
            config.concurrency = OfflineSpeedPlan.threads(threads)
            if !settings.enabled { config.mode = .original }
        } else {
            config.concurrency = settings.autoConcurrency
                ? OfflineJobConfig.defaultThreads : min(64, max(4, settings.manualConcurrency))
        }
        return config
    }

    /// One run's knobs: with 「下载线程数」 the ranges in flight follow it and the many connections are used whatever
    /// the 加速 switch says (one thread means the plain single connection); without it the 加速 switch decides.
    nonisolated static func jobConfig(_ base: OfflineJobConfig, settings: AccelerationSettings,
                                      threads: Int?) -> OfflineJobConfig {
        var config = base
        if let threads {
            config.lanes = OfflineSpeedPlan.lanes(threads: threads)
            config.accelerated = threads > 1
        } else {
            config.accelerated = settings.enabled
        }
        return config
    }

    // Built outside the main actor so the closures are not main-actor isolated (the run calls them off it). With a
    // budget the downloader reads, whenever it starts a range, its share of the threads and which mainland mirrors
    // the files before it gave up on.
    private nonisolated static func downloaderFactory(_ make: @escaping (@escaping () -> BTRConfig) -> BTRDownloading,
                                                      config: BTRConfig, budget: OfflineThreadBudget?,
                                                      memory: OfflineNodeMemory,
                                                      now: @escaping () -> Date) -> () -> BTRDownloading {
        guard let budget else { return { make({ config }) } }
        return {
            make({
                var shared = config
                shared.concurrency = budget.share
                return withoutDroppedHosts(shared, memory: memory, now: now().timeIntervalSince1970)
            })
        }
    }

    /// The mainland mirror list without the hosts the last files gave up on (as a custom host list: the downloader
    /// then asks nobody else). Other modes are the user's own choice of hosts and stay as they are.
    nonisolated static func withoutDroppedHosts(_ config: BTRConfig, memory: OfflineNodeMemory, now: Double) -> BTRConfig {
        guard config.mode == .mainland, let hosts = memory.usable(BTRCDN.mainlandHosts, now: now) else { return config }
        var trimmed = config
        trimmed.mode = .custom
        trimmed.customHosts = hosts
        return trimmed
    }

    private nonisolated static func nodeRecorder(_ memory: OfflineNodeMemory,
                                                 now: @escaping () -> Date) -> ([CDNNodeStatus]) -> Void {
        { nodes in memory.record(nodes, now: now().timeIntervalSince1970) }
    }

    private nonisolated static func boundResolver(_ resolve: @escaping (OfflineTask) async throws -> OfflineSource,
                                                  task: OfflineTask) -> () async throws -> OfflineSource {
        { try await resolve(task) }
    }

    /// The text of a failed task's 「缓存失败：…」 line.
    nonisolated static func message(for error: Error) -> String {
        if let e = error as? OfflineDownloadError { return e.errorDescription ?? "缓存失败" }
        if let e = error as? BTRError { return e.description }
        if error is MediaFetchError { return "网络连接失败" }
        if let e = error as? LocalizedError, let text = e.errorDescription, !text.isEmpty { return text }
        return error.localizedDescription
    }
}

/// One running download (main actor bookkeeping).
@MainActor
final class OfflineActiveRun {
    let job: OfflineTaskRun
    var task: Task<Void, Never>?

    init(job: OfflineTaskRun) {
        self.job = job
    }

    func cancel() { task?.cancel() }
}

// MARK: - Files

/// File system side of the cache (called on the manager's IO queue or at launch).
enum OfflineStorageIO {
    static func prepareRoot(_ root: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: root.path) else { return }
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        #if canImport(Darwin)
        // Videos can be downloaded again: keep them out of iCloud / computer backups.
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        #endif
    }

    static func readTasks(_ layout: OfflineStorageLayout) -> [OfflineTask] {
        guard let data = try? Data(contentsOf: layout.manifestURL) else { return [] }
        return OfflineManifest.decode(data)
    }

    static func writeTasks(_ tasks: [OfflineTask], layout: OfflineStorageLayout) {
        guard let data = try? OfflineManifest.encode(tasks) else { return }
        prepareRoot(layout.root)
        try? data.write(to: layout.manifestURL, options: .atomic)
    }

    /// What the run left becomes `video.mp4`: the progressive `video.mp4.part`, or the MP4 the DASH pair was joined
    /// into (the pair itself is then removed).
    static func finalize(_ layout: OfflineStorageLayout, id: String, container: OfflineContainer = .progressive) throws {
        let fm = FileManager.default
        let finished = container == .dash ? layout.mergedURL(for: id) : layout.partialURL(for: id)
        let final = layout.videoURL(for: id)
        if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
        try fm.moveItem(at: finished, to: final)
        if container == .dash {
            try? fm.removeItem(at: layout.dashVideoURL(for: id))
            try? fm.removeItem(at: layout.dashAudioURL(for: id))
        }
    }

    static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func readOutbox(_ layout: OfflineStorageLayout) -> OfflineHistoryOutbox {
        guard let data = try? Data(contentsOf: layout.outboxURL) else { return OfflineHistoryOutbox() }
        return OfflineHistoryOutbox.decode(data)
    }

    static func writeOutbox(_ outbox: OfflineHistoryOutbox, layout: OfflineStorageLayout) {
        if outbox.isEmpty {
            try? FileManager.default.removeItem(at: layout.outboxURL)
            return
        }
        guard let data = outbox.encoded() else { return }
        prepareRoot(layout.root)
        try? data.write(to: layout.outboxURL, options: .atomic)
    }

    /// Task directories no task refers to (a crash during a delete).
    static func removeOrphans(_ layout: OfflineStorageLayout, keeping ids: Set<String>) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: layout.root, includingPropertiesForKeys: nil) else { return }
        for entry in entries where !OfflineStorageLayout.rootFiles.contains(entry.lastPathComponent) {
            let name = entry.lastPathComponent
            if !ids.contains(name), !name.hasPrefix(".") { try? fm.removeItem(at: entry) }
        }
    }

    /// Free space for user-initiated data ("important usage"), nil when unknown.
    static func availableCapacity(at url: URL) -> Int64? {
        #if canImport(Darwin)
        let target = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
        guard let values = try? target.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]) else {
            return nil
        }
        return values.volumeAvailableCapacityForImportantUsage
        #else
        return nil
        #endif
    }
}

// MARK: - Source

/// The html5 progressive MP4 (one file, ≤ 1080P) — what AVPlayer can play straight from the sandbox.
enum OfflineProgressiveSource {
    static func resolve(_ task: OfflineTask) async throws -> OfflineSource {
        let info = try await VideoAPI.progressivePlayInfo(aid: task.aid, bvid: task.bvid, cid: task.cid,
                                                          qn: task.requestedQuality)
        return try source(from: info)
    }

    /// Only a single-segment response is a playable file (segments of an old split upload cannot be joined).
    static func source(from info: PlayInfo) throws -> OfflineSource {
        guard info.durl.count == 1, let segment = info.durl.first else { throw OfflineDownloadError.noSource }
        let urls = ([segment.url] + segment.backupURLs).map(\.biliHTTPS).filter { !$0.isEmpty }.btrDeduped()
        guard !urls.isEmpty else { throw OfflineDownloadError.noSource }
        let quality = info.quality
        let title = info.qualities.first { $0.qn == quality }?.title ?? VideoQuality.title(for: quality)
        return OfflineSource(urls: urls, quality: quality, qualityTitle: quality > 0 ? title : "")
    }

    /// The qualities offered in the 缓存 sheet: what playurl lists, at most 1080P (the html5 file's ceiling).
    static func cacheQualities(from info: PlayInfo) -> [QualityOption] {
        let limited = info.qualities.filter { $0.qn <= maxQuality && $0.qn > 0 }
        return limited.isEmpty ? fallbackQualities : limited
    }

    static let maxQuality = VideoQuality.q1080.rawValue

    /// When playurl cannot be asked: 1080P / 720P / 480P / 360P.
    static var fallbackQualities: [QualityOption] {
        [VideoQuality.q1080, .q720, .q480, .q360].map { QualityOption(qn: $0.rawValue, title: $0.title) }
    }

    /// The tier to preselect: the highest offered at or below `preferred`, else the lowest offered.
    static func defaultQuality(_ options: [QualityOption], preferred: Int) -> Int {
        let sorted = options.map(\.qn).sorted(by: >)
        return sorted.first { $0 <= preferred } ?? sorted.last ?? maxQuality
    }
}

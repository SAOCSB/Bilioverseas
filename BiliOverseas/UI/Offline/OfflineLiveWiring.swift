import Combine
import Foundation
import UIKit

// The app-wide 离线缓存 manager: Application Support/Offline, playurl of the signed-in account (the html5 MP4 up to
// 1080P, DASH above it and for 番剧, joined by `OfflineMuxer`), BTR downloaders (multi-CDN host swap per the 加速
// settings, 「下载线程数」 connections shared by the 「同时缓存」 files that download at once) on the HTTP/1.1 client
// with the URLSession fallback, the danmaku and history endpoints, the network the
// device is on, and the UIKit lifecycle — downloads go on for the background time iOS grants, stop (bytes kept) when
// it runs out, and continue when the app returns to the foreground.

extension OfflineDownloadManager {
    static let shared: OfflineDownloadManager = {
        OfflineOpenFileLimit.raise()
        let manager = OfflineDownloadManager(dependencies: .live)
        OfflineAppEventRelay.shared.attach(manager)
        return manager
    }()
}

extension OfflineDownloadManager.Dependencies {
    static var live: OfflineDownloadManager.Dependencies {
        let client = OfflineMediaClient.shared
        var tuning = BTRTuning.standard
        // No playback deadline: lemon's pace-aware hedging saves duplicate traffic on slow overseas links.
        tuning.pacedHedgeWithoutDeadline = true
        // A download's pieces are 1–4 MiB: a slow connection may take longer over one than a playback piece's 15 s
        // (a stalled or silent one is still dropped after 4 s / 5.5 s, and a slow one gets a second copy).
        tuning.attemptTimeoutMs = 45_000
        tuning.pieceRetryWindowMs = 90_000
        let resolver = OfflineSourceResolver.live
        let network = OfflineNetworkMonitor.shared
        var live = OfflineDownloadManager.Dependencies(
            layout: OfflineStorageLayout(root: OfflineStorageLayout.defaultRoot()),
            resolveSource: { task in try await resolver.resolve(task) },
            makeDownloader: { config in BTRDownloader(config: config, client: client, auto: nil, tuning: tuning) },
            settings: { AppSettings.shared.acceleration })
        live.mux = { video, audio, output in try await OfflineMuxer.mux(video: video, audio: audio, output: output) }
        live.inspect = { url in await OfflineMuxer.inspect(url) }
        live.fetchDanmaku = { task in await OfflineDanmakuFetcher.live(task) }
        live.network = { network.current }
        live.wifiOnly = { AppSettings.shared.general.offlineWiFiOnly }
        live.threads = { AppSettings.shared.general.offlineThreads }
        live.parallel = { AppSettings.shared.general.offlineParallel }
        live.reportsHistory = { AppSettings.shared.general.reportHistory }
        live.accountMid = { BiliHTTP.shared.isLoggedIn ? BiliHTTP.shared.mid : nil }
        live.sendHistory = { report in await OfflineHistorySender.send(report) }
        return live
    }
}

/// A download on 128 threads keeps well over a hundred sockets open (busy ones plus the keep-alive pool of every
/// CDN host), next to the files and the rest of the app; iOS starts a process with room for 256 descriptors.
enum OfflineOpenFileLimit {
    static let wanted: rlim_t = 4096

    static func raise() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < wanted else { return }
        limit.rlim_cur = min(wanted, limit.rlim_max)
        setrlimit(RLIMIT_NOFILE, &limit)
    }
}

/// One upstream client for every offline download (its keep-alive pool outlives single runs).
enum OfflineMediaClient {
    static let shared: MediaHTTPClient = EngineMediaClientSwitch(
        makePrimary: { H1MediaClient() },
        makeFallback: { URLSessionMediaClient() },
        useFallback: AccelerationEngine.forceURLSessionTransport)
}

/// What was watched from the cache, on its way to the account's history (`OfflineHistoryOutbox`).
enum OfflineHistorySender {
    /// false: not delivered, the report stays for the next occasion.
    static func send(_ report: OfflineHistoryReport) async -> Bool {
        let http = BiliHTTP.shared
        guard http.isLoggedIn, http.mid == report.mid else { return false }
        do {
            try await VideoAPI.heartbeat(aid: report.aid, bvid: report.bvid, cid: report.cid, epId: report.epId,
                                         seasonId: report.seasonId, playedTime: report.playedTime,
                                         type: report.epId > 0 ? 4 : 3)
            return true
        } catch let error as BiliError {
            // The server answered and refused this one (the video is gone, say): asking again changes nothing,
            // and it must not hold up the reports behind it. Anything else is the network: later.
            if case .api(let code, _) = error { return code != -101 && code != -352 && code != -412 }
            return false
        } catch {
            return false
        }
    }
}

/// Why the screen must not lock by itself. `isIdleTimerDisabled` is one switch for the whole app: it is on while
/// anybody has a reason, so the live room leaving does not end a download's hold (or the other way round).
@MainActor
enum ScreenAwake {
    enum Reason: Hashable {
        case liveRoom
        case offlineDownload
    }

    private static var reasons: Set<Reason> = []

    static func set(_ reason: Reason, _ on: Bool) {
        if on { reasons.insert(reason) } else { reasons.remove(reason) }
        UIApplication.shared.isIdleTimerDisabled = !reasons.isEmpty
    }
}

/// UIApplication notifications, the network and the settings → the manager (delivered on the main thread).
@MainActor
final class OfflineAppEventRelay: NSObject {
    static let shared = OfflineAppEventRelay()

    private weak var manager: OfflineDownloadManager?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Ends the background time early once nothing is downloading any more.
    private var backgroundWatch: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    func attach(_ manager: OfflineDownloadManager) {
        guard self.manager == nil else { return }
        self.manager = manager
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(didEnterBackground),
                       name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(willEnterForeground),
                       name: UIApplication.willEnterForegroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(willTerminate),
                       name: UIApplication.willTerminateNotification, object: nil)

        // After the change itself (`@Published` tells before it stores): the manager reads the new value.
        OfflineNetworkMonitor.shared.$state
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak manager] _ in
                manager?.networkChanged()
                self?.fetchMissingCovers()
            }
            .store(in: &cancellables)
        let general = AppSettings.shared.$general
        general.map(\.offlineWiFiOnly)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak manager] _ in manager?.networkChanged() }
            .store(in: &cancellables)
        // 「下载线程数」 / 「同时缓存」 apply to what is running, not only to the next cache.
        general.map { [$0.offlineThreads, $0.offlineParallel] }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak manager] _ in manager?.speedSettingsChanged() }
            .store(in: &cancellables)
        // Turned off: what was waiting to be reported is dropped, not kept for the day it is turned on again.
        general.map(\.reportHistory)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak manager] _ in manager?.flushHistory() }
            .store(in: &cancellables)
        // 「缓存时保持屏幕常亮」: iOS stops a download about half a minute after the screen locks.
        manager.$tasks.map { tasks in tasks.contains { $0.state == .downloading } }
            .removeDuplicates()
            .combineLatest(general.map(\.offlineKeepAwake).removeDuplicates())
            .receive(on: DispatchQueue.main)
            .sink { downloading, wanted in ScreenAwake.set(.offlineDownload, downloading && wanted) }
            .store(in: &cancellables)
    }

    /// Keeps downloading for the background time iOS grants; stops (bytes kept) when it expires.
    @objc private func didEnterBackground() {
        guard let manager else { return }
        guard manager.tasks.contains(where: { $0.state == .downloading }) else {
            manager.suspend()
            return
        }
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "离线缓存") { [weak self] in
            MainActor.assumeIsolated {
                self?.manager?.suspend()
                self?.manager?.flush()
                self?.endBackgroundTask()
            }
        }
        if backgroundTask == .invalid {
            manager.suspend()
            return
        }
        backgroundWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, self.backgroundTask != .invalid, let manager = self.manager else { return }
                if !manager.tasks.contains(where: { $0.state == .downloading }) {
                    manager.suspend()
                    self.endBackgroundTask()
                    return
                }
            }
        }
    }

    @objc private func willEnterForeground() {
        endBackgroundTask()
        manager?.resumeAfterSuspend()
        fetchMissingCovers()
    }

    /// A cover that could not be fetched when its part was queued: again, so the list has it without a network.
    func fetchMissingCovers() {
        guard let manager, OfflineNetworkMonitor.shared.current.isOnline else { return }
        OfflineCoverStore.saveMissing(for: manager.tasks)
    }

    @objc private func willTerminate() {
        manager?.suspend()
        manager?.flush()
    }

    private func endBackgroundTask() {
        backgroundWatch?.cancel()
        backgroundWatch = nil
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

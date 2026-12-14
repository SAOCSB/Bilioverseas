import Combine
import SwiftUI
import UIKit

/// Plays a cached part with the normal player (`PlaybackItem.localFileURL`: no playurl, proxy or heartbeat, works
/// without a network) — `Route.offlinePlayer`. The danmaku stored with the part are shown from their file. Below
/// the player: the video's info, 查看视频详情 / 删除缓存, and the other cached parts of the same video, 合集 or 番剧
/// (auto-next plays them in order). Where it stops is kept per part (`OfflineDownloadManager.recordPlayback`).
struct OfflinePlayerView: View {
    @StateObject private var model: OfflinePlayerModel
    @StateObject private var player = PlayerController()
    /// Stops the player when SwiftUI drops this page's state (a pop-to-root while covered sends no `onDisappear`).
    @StateObject private var lifetime = OfflinePlayerLifetime()
    @ObservedObject private var manager = OfflineDownloadManager.shared
    @EnvironmentObject private var router: TabRouter
    @Environment(\.dismiss) private var dismiss

    /// Navigation depth when this page first appeared (to tell "popped" from "covered").
    @State private var stackDepth: Int?
    /// Ends fullscreen for a page pushed above this one (`TabRouter.pushes`).
    @State private var pushObservation: AnyCancellable?
    @State private var resumeOnAppear = false
    @State private var confirmDelete = false

    init(taskId: String) {
        _model = StateObject(wrappedValue: OfflinePlayerModel(taskId: taskId))
    }

    var body: some View {
        GeometryReader { geo in
            let fullHeight = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    PlayerContainerView(controller: player)
                    if player.item == nil {
                        placeholder
                    }
                }
                .frame(width: geo.size.width, height: playerHeight(width: geo.size.width, fullHeight: fullHeight))
                ScrollView {
                    info
                }
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("离线播放")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .onAppear {
            let depth = stackDepth ?? router.path.count
            stackDepth = depth
            if pushObservation == nil {
                // A page pushed under the fullscreen player (a link from outside, `DeepLinkCenter`) shows once that
                // has gone.
                let pagePlayer = player
                pushObservation = router.pushes(above: depth) { [weak pagePlayer] in pagePlayer?.exitFullscreen() }
            }
            if lifetime.onRelease == nil {
                // The player too (the model only holds it weakly): it must outlive the page's state until
                // the position is saved and playback stopped.
                let pageModel = model, pagePlayer = player
                lifetime.onRelease = {
                    Task { @MainActor in
                        pageModel.close()
                        pagePlayer.stop()
                    }
                }
            }
            model.attach(player)
            if resumeOnAppear {
                resumeOnAppear = false
                // Not when the part was deleted meanwhile (离线缓存 pushed on top).
                if model.current != nil { player.play() }
            }
        }
        .onDisappear {
            // The player's own fullscreen presentation hides this page; never touch playback then.
            if player.isFullscreen { return }
            if let depth = stackDepth, router.path.count < depth {
                model.close()
                return
            }
            if player.isPiPActive { return }
            model.savePosition()
            if player.wantsToPlay {
                resumeOnAppear = true
                player.pause()
            }
        }
        .onChange(of: model.current == nil) { deleted in
            // Deleted in 离线缓存 while this page is open (covered, or playing in Picture in Picture): never go
            // on playing a removed file.
            if deleted { player.stop() }
        }
        .confirmationDialog("确定删除这个缓存吗？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除缓存", role: .destructive) {
                model.deleteCurrent()
                dismiss()
            }
            Button("取消", role: .cancel) {}
        }
    }

    /// 16:9, vertical videos taller (as on the video page), at most 65 % of the screen.
    private func playerHeight(width: CGFloat, fullHeight: CGFloat) -> CGFloat {
        let horizontal = (width * 9 / 16).rounded()
        guard fullHeight > 0 else { return horizontal }
        let cap = (fullHeight * 0.65).rounded()
        guard model.current?.isVertical == true else { return min(horizontal, cap) }
        let shortest = min(width, fullHeight)
        let longest = max(width, fullHeight)
        return min(max(horizontal, min(max(longest * 0.65, shortest), cap).rounded()), cap)
    }

    @ViewBuilder
    private var placeholder: some View {
        if let task = model.current {
            OfflineCoverView(task: task)
                .opacity(0.45)
                .allowsHitTesting(false)
        }
    }

    // MARK: Info

    @ViewBuilder
    private var info: some View {
        if let task = model.current {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.title)
                        .font(.headline)
                        .lineLimit(3)
                    if !task.displayPart.isEmpty {
                        Text(task.displayPart)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    Text(detailLine(task))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 10) {
                    Button {
                        router.push(.video(task.videoRef))
                    } label: {
                        Label("查看视频详情", systemImage: "play.rectangle")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("删除缓存", systemImage: "trash")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .tint(.biliPink)
                danmakuLine(task)
                if model.siblings.count > 1 {
                    partsList
                }
            }
            .padding(12)
        } else {
            StateMessageView(systemImage: "exclamationmark.triangle", message: "缓存已删除")
                .frame(height: 240)
        }
    }

    /// What is stored of the danmaku, and the way to get (new) ones while there is a network.
    private func danmakuLine(_ task: OfflineTask) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "text.bubble")
            Text(danmakuText(task))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 8)
            if task.danmakuState != .pending {
                Button(task.hasDanmaku ? "更新弹幕" : "下载弹幕") {
                    model.refreshDanmaku()
                }
                .foregroundColor(.biliPink)
            }
        }
        .font(.caption)
        .foregroundColor(.secondary)
    }

    private func danmakuText(_ task: OfflineTask) -> String {
        switch task.danmakuState {
        case .none: return "没有缓存弹幕（联网播放时照常加载）"
        case .pending: return "弹幕下载中…"
        case .failed: return "弹幕没有下载成功"
        case .saved:
            guard let at = task.danmakuSavedAt else { return "已缓存弹幕 \(task.danmakuCount) 条" }
            return "已缓存弹幕 \(task.danmakuCount) 条 · \(Fmt.dateTime(Int64(at.timeIntervalSince1970)))"
        }
    }

    private var partsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(model.listTitle)（\(model.siblings.count)）")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .padding(.bottom, 6)
            ForEach(Array(model.siblings.enumerated()), id: \.element.id) { index, part in
                Button {
                    model.play(part.id)
                } label: {
                    partRow(part, number: index + 1, selected: part.id == model.currentId)
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
    }

    private func partRow(_ part: OfflineTask, number: Int, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Text(model.isSeries ? "\(number)" : "P\(part.page)")
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .frame(minWidth: 34, alignment: .leading)
            Text(OfflinePlayerModel.rowTitle(part, inSeries: model.isSeries))
                .font(.system(size: 14))
                .lineLimit(2)
            Spacer(minLength: 8)
            if selected {
                Image(systemName: "waveform")
                    .font(.system(size: 12))
            } else if let watched = OfflineFormat.watched(part) {
                Text(watched)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(.secondary)
            } else if part.duration > 0 {
                Text(Fmt.duration(part.duration))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
        .foregroundColor(selected ? .biliPink : .primary)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    /// 「UP主 · 1080P 高清 · 120.3 MB · 缓存于 2026-10-29 18:30」.
    private func detailLine(_ task: OfflineTask) -> String {
        var parts: [String] = []
        if !task.ownerName.isEmpty { parts.append(task.ownerName) }
        if !task.qualityTitle.isEmpty { parts.append(task.qualityTitle) }
        if task.totalBytes > 0 { parts.append(Fmt.bytes(Double(task.totalBytes))) }
        if let at = task.completedAt { parts.append("缓存于 \(Fmt.dateTime(Int64(at.timeIntervalSince1970)))") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Model

/// The part on screen, the cached parts it plays on to, playback and the record of where each one stopped.
@MainActor
final class OfflinePlayerModel: ObservableObject {
    @Published private(set) var currentId: String
    private let manager: OfflineDownloadManager
    private weak var player: PlayerController?
    private var started = false
    private var cancellables: Set<AnyCancellable> = []

    /// How often the position is written down while it plays: an app closed from the switcher (or a flat battery)
    /// tells nobody.
    static let saveInterval: TimeInterval = 10

    init(taskId: String) {
        currentId = taskId
        manager = OfflineDownloadManager.shared
    }

    var current: OfflineTask? { manager.task(id: currentId) }

    /// The cached parts of the same video, 合集 or 番剧 season, in play order.
    var siblings: [OfflineTask] {
        guard let task = current else { return [] }
        return OfflineLibrary.siblings(of: task, in: manager.tasks)
    }

    /// They are videos of a 合集 or episodes of a 番剧 (not the parts of one video).
    var isSeries: Bool { !(current?.groupID.isEmpty ?? true) }

    var listTitle: String {
        guard let task = current, isSeries else { return "已缓存的分P" }
        return task.groupTitle.isEmpty ? "已缓存的选集" : "已缓存 · \(task.groupTitle)"
    }

    /// What a row of the list is called: the episode's own name in a 番剧, the video's in a 合集, the part's otherwise.
    static func rowTitle(_ part: OfflineTask, inSeries: Bool) -> String {
        if part.epId > 0 { return part.partTitle.isEmpty ? part.title : part.partTitle }
        if inSeries { return part.displayPart.isEmpty ? part.title : "\(part.title) · \(part.displayPart)" }
        return part.partTitle.isEmpty ? "P\(part.page)" : part.partTitle
    }

    func attach(_ player: PlayerController) {
        self.player = player
        player.onEnded = { [weak self] in
            Task { @MainActor in self?.advance() }
        }
        // 列表循环 with a single cached part: the player loops it itself (the screen lock stays).
        player.loopsAtEnd = { [weak self] in self?.loopsAlone ?? false }
        player.onSelectEpisode = { [weak self] id, _ in
            Task { @MainActor in self?.play(id) }
        }
        guard !started else { return }
        started = true
        player.$currentTime
            .throttle(for: .seconds(Self.saveInterval), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in self?.savePosition() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in self?.savePosition() }
            .store(in: &cancellables)
        play(currentId)
    }

    func play(_ id: String) {
        guard let player else { return }
        guard let task = manager.task(id: id), let file = manager.localFileURL(for: task) else {
            ToastCenter.shared.show("缓存文件不存在，请重新缓存")
            return
        }
        if id != currentId { savePosition() }
        currentId = id
        player.load(Self.playbackItem(task, file: file, danmaku: manager.danmakuFileURL(for: task)))
        updateNeighbours()
    }

    /// The current part finished: 「播放顺序」 as on the video page — 播完暂停 stops, 顺序播放 / 自动连播 play the next
    /// cached part, 列表循环 wraps to the first (单个循环 is replayed by the player itself).
    func advance() {
        if let task = current {
            let length = player.map(\.duration) ?? 0
            manager.recordPlayback(currentId, position: length > 0 ? length : task.duration, finished: true)
        }
        let next: OfflineTask?
        switch AppSettings.shared.player.playRepeat {
        case .pause, .singleCycle:
            return
        case .listOrder, .autoPlayRelated:
            next = OfflineLibrary.next(after: currentId, in: siblings)
        case .listCycle:
            guard current != nil else { return }
            next = OfflineLibrary.next(after: currentId, in: siblings, wrapping: true)
            if next == nil {
                // The only cached part (normally looped by the player, `loopsAlone`).
                player?.play()
                return
            }
        }
        guard let next else { return }
        play(next.id)
    }

    /// 列表循环 and no other cached part to go to.
    private var loopsAlone: Bool {
        AppSettings.shared.player.playRepeat == .listCycle && current != nil
            && siblings.allSatisfy { $0.id == currentId }
    }

    /// Writes down where the part on screen is. Not before its picture is there (the position is still 0 then and
    /// would wipe the one it is about to go on from), and not at its end (`advance` has recorded that).
    func savePosition() {
        guard let player, let item = player.item, item.localFileURL != nil, player.hasFirstFrame else { return }
        if case .ended = player.status { return }
        let id = OfflineTask.makeID(aid: item.aid, bvid: item.bvid, cid: item.cid)
        manager.recordPlayback(id, position: player.currentTime)
    }

    /// The page was popped.
    func close() {
        savePosition()
        cancellables.removeAll()
        player?.stop()
    }

    func deleteCurrent() {
        player?.stop()
        manager.delete([currentId])
    }

    /// 「更新弹幕」 / 「下载弹幕」 for the part on screen (they show the next time it is opened).
    func refreshDanmaku() {
        manager.refreshDanmaku([currentId])
        ToastCenter.shared.show(OfflineNetworkMonitor.shared.current.isOnline ? "正在下载弹幕，下次打开时生效"
                                : "没有网络，联网后自动下载弹幕")
    }

    /// 「下一集」 / 「上一集」 and the 选集 list of the fullscreen player.
    private func updateNeighbours() {
        guard let player else { return }
        let list = siblings
        let index = list.firstIndex { $0.id == currentId }
        let nextId = index.flatMap { $0 + 1 < list.count ? list[$0 + 1].id : nil }
        let previousId = index.flatMap { $0 > 0 ? list[$0 - 1].id : nil }
        player.onNext = nextId.map { id in { [weak self] in Task { @MainActor in self?.play(id) } } }
        player.onPrevious = previousId.map { id in { [weak self] in Task { @MainActor in self?.play(id) } } }
        let series = isSeries
        let entries = list.count > 1 ? list.map { part in
            PlayerEpisodeEntry(id: part.id, title: Self.rowTitle(part, inSeries: series), isCurrent: part.id == currentId)
        } : []
        // Only on a change: the page observes the player.
        if player.episodeEntries != entries { player.episodeEntries = entries }
    }

    /// Contract 1: the normal player with `localFileURL` set; starts at the saved position (0 = the beginning).
    static func playbackItem(_ task: OfflineTask, file: URL, danmaku: URL? = nil) -> PlaybackItem {
        var item = PlaybackItem(aid: task.aid, bvid: task.bvid, cid: task.cid, title: task.title)
        item.epId = task.epId
        item.seasonId = task.seasonId
        item.subtitle = task.displayPart
        item.cover = task.cover
        item.ownerName = task.ownerName
        item.ownerMid = task.ownerMid
        item.duration = task.duration
        item.isVertical = task.isVertical
        item.startTime = task.resumePosition
        item.localFileURL = file
        item.localDanmakuURL = danmaku
        return item
    }
}

/// Owned as a `@StateObject`, so it is released exactly when the page's state goes away (see
/// `VideoDetailPageLifetime`): the player is stopped and the position saved even without an `onDisappear`.
final class OfflinePlayerLifetime: ObservableObject {
    /// Set on the main actor by the page; must hop to the main actor itself.
    var onRelease: (() -> Void)?

    deinit {
        onRelease?()
    }
}

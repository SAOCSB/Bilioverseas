import SwiftUI
import UIKit

/// What the 缓存 sheet was opened for: a video (its parts and the other videos of its 合集) or a 番剧 season.
struct OfflineCacheTarget: Identifiable {
    let id: String
    let sections: [OfflineCandidateSection]
    let isPGC: Bool

    init(detail: VideoDetail, currentCid: Int64) {
        id = "v\(detail.aid)"
        sections = OfflineCandidates.sections(for: detail, currentCid: currentCid)
        isPGC = false
    }

    init(season: PGCSeason, current: PGCEpisode?) {
        id = "pgc\(season.seasonId)"
        sections = OfflineCandidates.sections(for: season, current: current)
        isPGC = true
    }

    var all: [OfflineCandidate] { sections.flatMap(\.items) }

    /// The part on screen: the one the sheet asks playurl about (its tiers and sizes).
    var current: OfflineCandidate? { all.first(where: \.isCurrent) ?? all.first }
}

/// 缓存 in the action row of a video or 番剧 page. Opens `OfflineCacheSheet`; shows 「已缓存」 (pink) / 「缓存中」 for
/// the part on screen.
struct OfflineCacheActionItem: View {
    @ObservedObject var model: VideoDetailModel
    @ObservedObject private var manager = OfflineDownloadManager.shared
    @EnvironmentObject private var router: TabRouter
    /// What the sheet was opened for (auto-next may replace the page while it is open).
    @State private var sheetTarget: OfflineCacheTarget?

    var body: some View {
        if model.detail != nil || model.season != nil {
            let state = partState
            Button {
                open(state: state)
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: state == .completed ? "arrow.down.circle.fill" : "arrow.down.circle")
                        .font(.system(size: 20))
                        .frame(width: 26, height: 26)
                    Text(title(state))
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundColor(state == .completed ? .biliPink : Color.primary.opacity(0.75))
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("离线缓存")
            .sheet(item: $sheetTarget) { target in
                OfflineCacheSheet(target: target, onShowList: { [router] in
                    router.push(.offline)
                })
            }
        }
    }

    private var target: OfflineCacheTarget? {
        if let season = model.season { return OfflineCacheTarget(season: season, current: model.currentEpisode) }
        if let detail = model.detail { return OfflineCacheTarget(detail: detail, currentCid: model.currentCid) }
        return nil
    }

    /// The sheet while something can still be queued; otherwise a toast leading to 离线缓存.
    private func open(state: OfflineTaskState?) {
        guard let target, !target.all.isEmpty else {
            ToastCenter.shared.show("这个内容暂时无法缓存")
            return
        }
        let queueable = target.all.contains { OfflineCacheSheet.canQueue($0, in: manager) }
        if queueable {
            sheetTarget = target
            return
        }
        let router = self.router
        ToastCenter.shared.show(state == .completed ? "已缓存，可在「离线缓存」中观看" : "已在缓存列表中",
                                duration: 3, actionTitle: "查看") { router.push(.offline) }
    }

    /// The state of the part on screen.
    private var partState: OfflineTaskState? {
        if model.season != nil {
            guard let ep = model.currentEpisode else { return nil }
            return manager.task(aid: ep.aid, bvid: ep.bvid, cid: ep.cid)?.state
        }
        guard let detail = model.detail else { return nil }
        let cid = model.currentCid != 0 ? model.currentCid : detail.cid
        return manager.task(aid: detail.aid, bvid: detail.bvid, cid: cid)?.state
    }

    private func title(_ state: OfflineTaskState?) -> String {
        switch state {
        case .completed: return "已缓存"
        case .downloading, .waiting: return "缓存中"
        default: return "缓存"
        }
    }
}

/// The 缓存 sheet: 清晰度 (what playurl offers this account, with the size where it is known), 「同时下载弹幕」, and
/// what to cache — the parts of the video, the other videos of its 合集, or the episodes of the 番剧 season — with
/// 全选 per list. Everything picked is queued with one tap.
struct OfflineCacheSheet: View {
    let target: OfflineCacheTarget
    /// 「查看」 on the confirmation toast.
    var onShowList: () -> Void = {}

    @ObservedObject private var manager = OfflineDownloadManager.shared
    @ObservedObject private var auth = AuthService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var options: [OfflineQualityOption]
    @State private var quality: Int
    @State private var danmaku: Bool
    @State private var selected: Set<String>
    @State private var loadingQualities = true
    /// Seconds of the part the sizes were asked for.
    @State private var sheetDuration: Double
    @State private var askMetered = false

    /// The quality picked here before it moved into the settings (kept so an update does not forget it).
    static let legacyQualityKey = "offline.cacheQuality"

    init(target: OfflineCacheTarget, onShowList: @escaping () -> Void = {}) {
        self.target = target
        self.onShowList = onShowList
        let general = AppSettings.shared.general
        _options = State(initialValue: OfflineQualityPlan.options(from: nil, isPGC: target.isPGC))
        _quality = State(initialValue: Self.rememberedQuality())
        _danmaku = State(initialValue: general.offlineDanmaku)
        _selected = State(initialValue: Set([target.current?.id].compactMap { $0 }))
        _sheetDuration = State(initialValue: target.current?.duration ?? 0)
    }

    /// The tier picked last time; before the first pick, the player's own preference but not above 1080P (a first
    /// cache should not quietly take gigabytes).
    static func rememberedQuality() -> Int {
        let saved = AppSettings.shared.general.offlineQuality
        if saved > 0 { return saved }
        let legacy = UserDefaults.standard.integer(forKey: legacyQualityKey)
        if legacy > 0 { return legacy }
        return min(AppSettings.shared.player.preferredQuality, OfflineProgressiveSource.maxQuality)
    }

    /// A part not in the list, or one that is paused / failed (queueing resumes it). A 合集 video with several
    /// parts is listed by its first one only, so it can always be picked: the parts already there are skipped.
    static func canQueue(_ candidate: OfflineCandidate, in manager: OfflineDownloadManager) -> Bool {
        if candidate.morePartsOf != nil { return true }
        guard let task = manager.task(id: candidate.id) else { return true }
        return task.state == .paused || task.state == .failed
    }

    private func canQueue(_ candidate: OfflineCandidate) -> Bool { Self.canQueue(candidate, in: manager) }

    /// What would be queued now.
    private var chosen: [OfflineCandidate] {
        target.all.filter { selected.contains($0.id) && canQueue($0) }
    }

    private var option: OfflineQualityOption? { options.first { $0.qn == quality } }

    private var estimate: Int64 {
        guard let option else { return 0 }
        return OfflineQualityPlan.estimate(option, durations: chosen.map(\.duration), sheetDuration: sheetDuration)
    }

    var body: some View {
        NavigationStack {
            List {
                qualitySection
                Section {
                    Toggle("同时下载弹幕", isOn: $danmaku)
                } footer: {
                    Text(danmaku ? "弹幕和视频存在一起，没有网络时照常显示，弹幕设置同样生效。"
                         : "不会下载弹幕；之后可以在「离线缓存」里补下。")
                }
                if target.all.count > 1 {
                    ForEach(target.sections) { section in
                        candidateSection(section)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("离线缓存")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                startBar
            }
        }
        .tint(.biliPink)
        .presentationDetents([.medium, .large])
        .task { await loadQualities() }
        .task(id: "\(quality)-\(loadingQualities)") { await loadExactSize(quality) }
        .confirmationDialog("正在使用移动数据", isPresented: $askMetered, titleVisibility: .visible) {
            Button(estimate > 0 ? "仍然下载（约 \(Fmt.bytes(Double(estimate)))）" : "仍然下载") { start(useMetered: true) }
            Button("等连上 Wi-Fi 再下载") { start(useMetered: false) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已开启「仅在 Wi-Fi 下缓存」。可以现在用移动数据下载，或加入列表等待 Wi-Fi。")
        }
    }

    // MARK: Quality

    private var qualitySection: some View {
        Section {
            ForEach(options) { option in
                qualityRow(option)
            }
        } header: {
            HStack(spacing: 6) {
                Text("清晰度")
                if loadingQualities { ProgressView().scaleEffect(0.7) }
            }
        } footer: {
            Text(qualityFooter)
        }
    }

    private var qualityFooter: String {
        var lines: [String] = []
        if target.all.count > 1, sheetDuration > 0 { lines.append("大小按当前这一集计算，其余按时长估算。") }
        if target.isPGC {
            lines.append("番剧会分别下载画面和声音，下完后自动合并成一个文件。")
        } else {
            lines.append("1080P 及以下是单个文件；更高的清晰度会分别下载画面和声音，下完后自动合并。")
        }
        lines.append("HDR、杜比视界和 8K 不能缓存。")
        return lines.joined(separator: "\n")
    }

    private func qualityRow(_ option: OfflineQualityOption) -> some View {
        Button {
            quality = option.qn
        } label: {
            HStack(spacing: 8) {
                Text(option.title)
                    .foregroundColor(option.available ? .primary : .secondary)
                if let badge = badge(option) {
                    Text(badge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(option.available ? .biliPink : .secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .overlay(RoundedRectangle(cornerRadius: 3)
                            .stroke(option.available ? Color.biliPink : Color.secondary, lineWidth: 0.5))
                }
                Spacer()
                if option.available, let size = sizeText(option) {
                    Text(size)
                        .font(.footnote.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                Image(systemName: "checkmark")
                    .foregroundColor(.biliPink)
                    .opacity(option.qn == quality ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!option.available)
    }

    /// 「大会员」 on the tiers that need it; on a tier this account cannot cache, why.
    private func badge(_ option: OfflineQualityOption) -> String? {
        if option.available { return option.needVip ? "大会员" : nil }
        if option.needVip, !(auth.profile?.isVip ?? false) { return "需要大会员" }
        if option.needLogin, !auth.isLoggedIn { return "需要登录" }
        return "无法缓存"
    }

    /// 「123.4 MB」 where the server said it, 「约 120 MB」 from the bit rate.
    private func sizeText(_ option: OfflineQualityOption) -> String? {
        let size = option.size(duration: sheetDuration)
        guard size.bytes > 0 else { return nil }
        return size.exact ? Fmt.bytes(Double(size.bytes)) : "约 \(Fmt.bytes(Double(size.bytes)))"
    }

    // MARK: What to cache

    private func candidateSection(_ section: OfflineCandidateSection) -> some View {
        let open = section.items.filter(canQueue)
        let allOn = !open.isEmpty && open.allSatisfy { selected.contains($0.id) }
        return Section {
            ForEach(section.items) { candidate in
                candidateRow(candidate)
            }
        } header: {
            HStack {
                Text("\(section.title)（\(section.items.count)）")
                    .lineLimit(1)
                Spacer()
                if !open.isEmpty {
                    Button(allOn ? "取消全选" : "全选") {
                        let ids = open.map(\.id)
                        if allOn { selected.subtract(ids) } else { selected.formUnion(ids) }
                    }
                    .font(.caption)
                    .foregroundColor(.biliPink)
                }
            }
        }
    }

    private func candidateRow(_ candidate: OfflineCandidate) -> some View {
        let existing = manager.task(id: candidate.id)
        let locked = !canQueue(candidate)
        let on = locked || selected.contains(candidate.id)
        return Button {
            if selected.contains(candidate.id) { selected.remove(candidate.id) } else { selected.insert(candidate.id) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(locked ? .secondary : on ? .biliPink : .secondary)
                if !candidate.index.isEmpty {
                    Text(candidate.index)
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .frame(minWidth: 30, alignment: .leading)
                }
                Text(candidate.label)
                    .font(.system(size: 14))
                    .lineLimit(2)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    if let existing {
                        Text(stateLabel(existing.state))
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    } else if candidate.duration > 0 {
                        Text(Fmt.duration(candidate.duration))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    if let episode = candidate.morePartsOf {
                        Text("共 \(episode.pageCount) P")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .foregroundColor(candidate.isCurrent ? .biliPink : .primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(locked)
    }

    private func stateLabel(_ state: OfflineTaskState) -> String {
        switch state {
        case .completed: return "已缓存"
        case .downloading: return "缓存中"
        case .waiting: return "等待缓存"
        case .paused: return "已暂停"
        case .failed: return "缓存失败"
        }
    }

    // MARK: Start

    private var startBar: some View {
        let count = chosen.count
        return VStack(spacing: 6) {
            Button {
                if manager.wouldUseMeteredNetwork { askMetered = true } else { start(useMetered: false) }
            } label: {
                Text(count > 1 ? "开始缓存（\(count)）" : "开始缓存")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(count == 0 || option?.available != true)
            Text(spaceLine)
                .font(.caption2)
                .foregroundColor(spaceIsShort ? Color(.systemRed) : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(.bar)
    }

    private var spaceIsShort: Bool {
        guard let free = manager.freeDiskBytes, estimate > 0 else { return false }
        return estimate > free
    }

    /// 「预计占用约 1.2 GB · 手机剩余 23.4 GB」.
    private var spaceLine: String {
        var parts: [String] = []
        if estimate > 0 { parts.append("预计占用约 \(Fmt.bytes(Double(estimate)))") }
        if let free = manager.freeDiskBytes {
            parts.append(spaceIsShort ? "手机只剩 \(OfflineFormat.storage(free))，可能不够" : "手机剩余 \(OfflineFormat.storage(free))")
        }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }

    private func start(useMetered: Bool) {
        let picked = chosen
        guard !picked.isEmpty, let option else { return }
        var general = AppSettings.shared.general
        if general.offlineQuality != quality || general.offlineDanmaku != danmaku {
            general.offlineQuality = quality
            general.offlineDanmaku = danmaku
            AppSettings.shared.general = general
        }
        if useMetered { manager.allowMeteredNetwork() }
        let wantsDanmaku = danmaku, length = sheetDuration
        OfflineCacheStarter.enqueue(picked) { task in
            var task = task
            task.requestedQuality = option.qn
            task.qualityTitle = option.title
            task.wantsDanmaku = wantsDanmaku
            task.estimatedBytes = OfflineQualityPlan.estimate(option, durations: [task.duration], sheetDuration: length)
            return task
        }
        let show = onShowList
        let waits = manager.hold != nil
        let text = picked.count > 1 ? "已加入缓存列表（\(picked.count)个）" : "已加入缓存列表"
        ToastCenter.shared.show(waits ? text + "，" + OfflineFormat.holdReason(manager.hold) : text,
                                duration: 3, actionTitle: "查看", action: show)
        dismiss()
    }

    // MARK: Loading

    /// The tiers playurl offers this account for the part on screen; the pick falls back to the best usable one.
    private func loadQualities() async {
        manager.refreshStorage()
        defer { loadingQualities = false }
        guard let current = target.current else { return }
        var probe = current.task
        probe.requestedQuality = quality
        if let info = try? await OfflineSourceResolver.dashPlayInfo(for: probe) {
            let listed = OfflineQualityPlan.options(from: info, isPGC: target.isPGC)
            if !listed.isEmpty { options = listed }
            if info.duration > 0 { sheetDuration = info.duration }
        }
        if option?.available != true,
           let best = OfflineQualityPlan.defaultQuality(options, preferred: quality, usable: \.available) {
            quality = best
        }
    }

    /// The real size of the single-file MP4 of the picked tier (one request per tier looked at).
    private func loadExactSize(_ qn: Int) async {
        guard !loadingQualities, !target.isPGC, let task = target.current?.task,
              let picked = options.first(where: { $0.qn == qn }),
              picked.available, picked.container == .progressive, picked.exactBytes == 0 else { return }
        guard let info = try? await VideoAPI.progressivePlayInfo(aid: task.aid, bvid: task.bvid, cid: task.cid, qn: qn),
              info.quality == qn, info.durl.count == 1, let size = info.durl.first?.size, size > 0,
              let i = options.firstIndex(where: { $0.qn == qn }) else { return }
        options[i].exactBytes = size
    }
}

/// Queues what the sheet picked. It outlives the sheet: a 合集 video with several parts is looked up first.
@MainActor
enum OfflineCacheStarter {
    /// `prepare` gives each task its quality, danmaku choice and expected size. The queue keeps the order of the
    /// list.
    static func enqueue(_ candidates: [OfflineCandidate], prepare: @escaping (OfflineTask) -> OfflineTask) {
        let manager = OfflineDownloadManager.shared
        // Everything up to the first video that has to be looked up is in the list at once.
        let split = candidates.firstIndex { $0.morePartsOf != nil } ?? candidates.count
        add(candidates[..<split].map { prepare($0.task) }, to: manager)
        let rest = Array(candidates[split...])
        guard !rest.isEmpty else { return }
        Task {
            for candidate in rest {
                var tasks = [candidate.task]
                if candidate.morePartsOf != nil, let detail = try? await VideoAPI.detail(candidate.task.videoRef) {
                    tasks = OfflineCandidates.parts(of: detail, like: candidate.task)
                }
                // The listed length is the whole video's: each part gets its own share of the estimate.
                add(tasks.map(prepare), to: manager)
            }
        }
    }

    private static func add(_ tasks: [OfflineTask], to manager: OfflineDownloadManager) {
        guard !tasks.isEmpty else { return }
        manager.enqueue(tasks)
        OfflineCoverStore.save(for: tasks)
    }
}

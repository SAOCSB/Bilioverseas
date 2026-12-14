import SwiftUI
import UIKit

/// 离线缓存 (我的 → 离线缓存, `Route.offline`, and 首页's banner when there is no network). 正在缓存: the queue's total
/// and every item's progress, tap to pause / continue / retry. 最近播放: what was watched from the cache, to go on
/// with. 已缓存: by video, 合集 or 番剧 in play order, tap to play without a network. 选择 deletes one, several or
/// all; the space the cache takes is on top.
struct OfflineDownloadsView: View {
    @ObservedObject private var manager = OfflineDownloadManager.shared
    @ObservedObject private var settings = AppSettings.shared
    @EnvironmentObject private var router: TabRouter
    @State private var editing = false
    @State private var selection: Set<String> = []
    @State private var confirmDelete = false

    private let rowInsets = EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)

    var body: some View {
        let pending = manager.pendingTasks
        let completed = manager.completedTasks
        List {
            if manager.tasks.isEmpty {
                Section {
                    StateMessageView(systemImage: "arrow.down.circle",
                                     message: "还没有缓存的视频\n在视频页点击「缓存」，没有网络时也能观看")
                        .frame(height: 260)
                        .listRowSeparator(.hidden)
                }
            } else {
                Section {
                    OfflineStorageSummary(count: completed.count, used: manager.usedBytes, free: manager.freeDiskBytes)
                        .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                }
            }
            if !pending.isEmpty {
                pendingSection(pending)
            }
            if !editing {
                recentSection
            }
            ForEach(OfflineLibrary.shelves(completed)) { group in
                Section {
                    ForEach(group.tasks) { task in
                        completedRow(task)
                    }
                } header: {
                    OfflineGroupHeader(group: group)
                }
            }
            if !editing {
                optionsSection
            }
        }
        .listStyle(.plain)
        .navigationTitle("离线缓存")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .safeAreaInset(edge: .bottom) {
            if editing { editBar }
        }
        .confirmationDialog(deleteTitle, isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                manager.delete(Array(selection))
                selection = []
                editing = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已下载的视频文件将从手机中移除")
        }
        .onAppear { manager.refreshStorage() }
        .onChange(of: manager.tasks.isEmpty) { empty in
            if empty { editing = false }
        }
    }

    // MARK: Sections

    private func pendingSection(_ pending: [OfflineTask]) -> some View {
        Section {
            if let hold = manager.hold, pending.contains(where: { $0.state == .waiting }) {
                OfflineHoldBanner(hold: hold) { manager.allowMeteredNetwork() }
                    .listRowInsets(rowInsets)
            }
            OfflineQueueSummaryRow(summary: manager.summary, threads: manager.threadLimit)
                .listRowInsets(rowInsets)
            ForEach(pending) { task in
                selectable(task) {
                    OfflinePendingRow(task: task, speed: manager.speeds[task.id],
                                      isMerging: manager.merging.contains(task.id), hold: manager.hold)
                } action: {
                    manager.toggle(task.id)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) { deleteButton(task) }
            }
        } header: {
            HStack {
                Text("正在缓存（\(pending.count)）")
                Spacer()
                if !editing {
                    Button(manager.isAllPaused ? "全部开始" : "全部暂停") {
                        if manager.isAllPaused { manager.resumeAll() } else { manager.pauseAll() }
                    }
                    .font(.caption)
                    .foregroundColor(.biliPink)
                }
            }
        }
    }

    /// What was last watched from the cache: the local record, there without a network.
    @ViewBuilder
    private var recentSection: some View {
        let recent = OfflineLibrary.recentlyPlayed(manager.tasks)
        if !recent.isEmpty {
            Section {
                ForEach(recent) { task in
                    Button {
                        router.push(.offlinePlayer(id: task.id))
                    } label: {
                        OfflineRecentRow(task: task)
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(rowInsets)
                }
            } header: {
                Text("最近播放")
            }
        }
    }

    private func completedRow(_ task: OfflineTask) -> some View {
        selectable(task) {
            OfflineCompletedRow(task: task)
        } action: {
            router.push(.offlinePlayer(id: task.id))
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) { deleteButton(task) }
        .contextMenu {
            Button {
                router.push(.video(task.videoRef))
            } label: {
                Label("查看视频详情", systemImage: "play.rectangle")
            }
            Button {
                refreshDanmaku([task.id])
            } label: {
                Label(task.hasDanmaku ? "更新弹幕" : "下载弹幕", systemImage: "text.bubble")
            }
            Button {
                editing = true
                selection = [task.id]
            } label: {
                Label("选择", systemImage: "checkmark.circle")
            }
            Button(role: .destructive) {
                manager.delete([task.id])
            } label: {
                Label("删除缓存", systemImage: "trash")
            }
        }
    }

    private var optionsSection: some View {
        Section {
            SettingsToggleRow(title: "仅在 Wi-Fi 下缓存", subtitle: "使用移动数据时先等待，或在开始缓存时询问",
                              isOn: $settings.general.offlineWiFiOnly)
            SettingsToggleRow(title: "缓存时保持屏幕常亮", subtitle: "下载进行中不自动锁屏，下完后恢复",
                              isOn: $settings.general.offlineKeepAwake)
            SettingsValuePicker(title: "下载线程数", selection: $settings.general.offlineThreads,
                                options: OfflineSpeedPlan.threadChoices) { "\($0) 线程" }
            SettingsValuePicker(title: "同时缓存", selection: $settings.general.offlineParallel,
                                options: OfflineSpeedPlan.parallelChoices) { "\($0) 个视频" }
        } header: {
            Text("缓存设置")
        } footer: {
            Text("多线程下载：每个视频拆成很多段，同时从多个 CDN 节点下载。线程越多越快，也更耗电、更热；同时缓存的几个视频平分这些线程。\niOS 不允许 App 在后台长时间下载：切到后台或锁屏约半分钟后会暂停，回到 App 自动接着下。出发前请保持 App 在前台，等全部显示「已缓存」。\n离线观看的进度记在本机；开启了「记录观看历史」时，联网后会同步到 B 站历史记录。")
        }
    }

    // MARK: Editing

    /// A row that plays / pauses on tap, or is ticked while 选择 is on.
    private func selectable<Row: View>(_ task: OfflineTask, @ViewBuilder row: () -> Row,
                                       action: @escaping () -> Void) -> some View {
        let on = selection.contains(task.id)
        return Button {
            if editing {
                if on { selection.remove(task.id) } else { selection.insert(task.id) }
            } else {
                action()
            }
        } label: {
            HStack(spacing: 10) {
                if editing {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundColor(on ? .biliPink : Color(.tertiaryLabel))
                }
                row()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(rowInsets)
    }

    private var deleteTitle: String {
        selection.count == manager.tasks.count ? "确定删除全部缓存吗？" : "确定删除选中的 \(selection.count) 个缓存吗？"
    }

    private var editBar: some View {
        let all = manager.tasks.map(\.id)
        let allOn = !all.isEmpty && selection.count == all.count
        return HStack {
            Button(allOn ? "取消全选" : "全选") {
                selection = allOn ? [] : Set(all)
            }
            Spacer()
            if !selection.isEmpty {
                Text(verbatim: Fmt.bytes(Double(selectedBytes)))
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            Button(selection.isEmpty ? "删除" : "删除（\(selection.count)）", role: .destructive) {
                confirmDelete = true
            }
            .disabled(selection.isEmpty)
            .padding(.leading, 12)
        }
        .font(.system(size: 16, weight: .medium))
        .tint(.biliPink)
        .padding(.horizontal, 20)
        .frame(height: 50)
        .background(.bar)
    }

    private var selectedBytes: Int64 {
        manager.tasks.reduce(0) { selection.contains($1.id) ? $0 + $1.receivedBytes : $0 }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            if editing {
                Button("完成") {
                    editing = false
                    selection = []
                }
            } else {
                Menu {
                    Button {
                        editing = true
                    } label: {
                        Label("选择", systemImage: "checkmark.circle")
                    }
                    Button {
                        manager.resumeAll()
                    } label: {
                        Label("全部开始", systemImage: "arrow.down.circle")
                    }
                    .disabled(manager.pendingTasks.isEmpty)
                    Button {
                        manager.pauseAll()
                    } label: {
                        Label("全部暂停", systemImage: "pause.circle")
                    }
                    .disabled(manager.pendingTasks.isEmpty)
                    Button {
                        refreshDanmaku(manager.completedTasks.filter(\.wantsDanmaku).map(\.id))
                    } label: {
                        Label("更新全部弹幕", systemImage: "text.bubble")
                    }
                    .disabled(!manager.completedTasks.contains(where: \.wantsDanmaku))
                    Button(role: .destructive) {
                        selection = Set(manager.tasks.map(\.id))
                        confirmDelete = true
                    } label: {
                        Label("删除全部缓存", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(manager.tasks.isEmpty)
            }
        }
    }

    private func refreshDanmaku(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        manager.refreshDanmaku(ids)
        ToastCenter.shared.show(OfflineNetworkMonitor.shared.current.isOnline ? "正在下载弹幕" : "没有网络，联网后自动下载弹幕")
    }

    private func deleteButton(_ task: OfflineTask) -> some View {
        Button(role: .destructive) {
            manager.delete([task.id])
        } label: {
            Label("删除", systemImage: "trash")
        }
    }
}

// MARK: - Rows

/// 设置 → 存储: 「离线缓存」 with the space it takes; opens the 离线缓存 screen.
struct OfflineStorageSettingsRow: View {
    @ObservedObject private var manager = OfflineDownloadManager.shared

    var body: some View {
        NavigationLink(value: Route.offline) {
            HStack {
                Text("离线缓存")
                Spacer()
                Text(verbatim: manager.tasks.isEmpty ? "无" : Fmt.bytes(Double(manager.usedBytes)))
                    .foregroundColor(.secondary)
            }
        }
    }
}

/// 「已缓存 3 个 · 1.2 GB　手机剩余 23.4 GB」 with a bar of the cache's share.
struct OfflineStorageSummary: View {
    var count = 0
    let used: Int64
    let free: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(count > 0 ? "已缓存 \(count) 个 · \(Fmt.bytes(Double(used)))" : "已占用 \(Fmt.bytes(Double(used)))")
                Spacer()
                if let free {
                    Text("手机剩余 \(OfflineFormat.storage(free))")
                }
            }
            .font(.caption)
            .foregroundColor(.secondary)
            if let free, free + used > 0 {
                GeometryReader { geo in
                    let share = Double(used) / Double(free + used)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color(.tertiarySystemFill))
                        Capsule().fill(Color.biliPink)
                            .frame(width: max(used > 0 ? 3 : 0, geo.size.width * share))
                    }
                }
                .frame(height: 4)
            }
        }
    }
}

/// Why the queue stands still: no network, or mobile data with 「仅在 Wi-Fi 下缓存」 on (「仍然下载」 lets it run).
struct OfflineHoldBanner: View {
    let hold: OfflineHold
    let allowMetered: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: hold == .offline ? "wifi.slash" : "antenna.radiowaves.left.and.right")
                .foregroundColor(Color(.systemOrange))
            Text(hold == .offline ? "没有网络，联网后自动继续" : "正在使用移动数据，等待 Wi-Fi")
                .font(.footnote)
            Spacer(minLength: 8)
            if hold == .metered {
                Button("仍然下载", action: allowMetered)
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.bordered)
                    .tint(.biliPink)
            }
        }
        .padding(.vertical, 2)
    }
}

/// The queue as a whole: 「1.2 GB / 3.4 GB · 4.5 MB/s · 64 线程 · 剩余约 8 分钟」 over one bar.
struct OfflineQueueSummaryRow: View {
    let summary: OfflineQueueSummary
    /// 「下载线程数」 in use (0: not shown).
    var threads = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(OfflineFormat.queue(summary, threads: threads))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                if summary.failedCount > 0 {
                    Text("\(summary.failedCount) 个失败")
                        .foregroundColor(Color(.systemRed))
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.secondary)
            ProgressView(value: summary.progress)
                .tint(.biliPink)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("全部缓存进度")
    }
}

/// 「合集 · 标题　3 个 · 1.2 GB · 已看 1」 above the cached parts of one 合集, 番剧 or multi-part video.
struct OfflineGroupHeader: View {
    let group: OfflineGroup

    var body: some View {
        HStack(spacing: 6) {
            // Videos cached on their own share one shelf, which has no title of its own.
            Text(OfflineLibrary.isAloneShelf(group) ? "视频" : group.title)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(detail)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .layoutPriority(1)
        }
    }

    private var detail: String {
        var parts = ["\(group.tasks.count) 个", Fmt.bytes(Double(group.bytes))]
        if group.watchedCount > 0 { parts.append("已看 \(group.watchedCount)") }
        return parts.joined(separator: " · ")
    }
}

/// A download in progress: cover, title, part, progress bar, state / speed and size.
struct OfflinePendingRow: View {
    let task: OfflineTask
    let speed: Double?
    var isMerging = false
    var hold: OfflineHold?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            OfflineCoverView(task: task)
                .overlay {
                    Image(systemName: stateSymbol)
                        .font(.system(size: 22))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.4), radius: 3)
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title)
                    .font(.subheadline)
                    .lineLimit(subtitle.isEmpty ? 2 : 1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                ProgressView(value: task.progress)
                    .tint(task.state == .failed ? Color(.systemRed) : .biliPink)
                HStack(spacing: 6) {
                    Text(OfflineFormat.status(task, speed: speed, isMerging: isMerging, hold: hold))
                        .foregroundColor(task.state == .failed ? Color(.systemRed) : .secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(OfflineFormat.size(task))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                .font(.caption2.monospacedDigit())
            }
            .frame(maxWidth: .infinity, minHeight: OfflineCoverView.height, maxHeight: OfflineCoverView.height,
                   alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(task.state == .paused || task.state == .failed ? "点击继续缓存" : "点击暂停")
    }

    /// 「P2 第二集 · 4K 超清」.
    private var subtitle: String {
        [task.displayPart, task.qualityTitle].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var stateSymbol: String {
        switch task.state {
        case .downloading: return isMerging ? "square.stack.3d.down.right" : "pause.circle"
        case .waiting: return "clock"
        case .paused: return "arrow.down.circle"
        case .failed: return "arrow.clockwise.circle"
        case .completed: return "checkmark.circle"
        }
    }
}

/// A cached part: cover with duration and how far it was watched, title, part, uploader, quality · size · danmaku.
struct OfflineCompletedRow: View {
    let task: OfflineTask

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            OfflineCoverView(task: task)
                .overlay(alignment: .bottomTrailing) {
                    if task.duration > 0 {
                        OfflineCoverChip(text: Fmt.duration(task.duration))
                    }
                }
                .overlay(alignment: .topLeading) {
                    if task.isWatched {
                        OfflineCoverChip(text: "已看完")
                    }
                }
                .overlay(alignment: .bottom) {
                    OfflineWatchedBar(task: task)
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title)
                    .font(.subheadline)
                    .lineLimit(task.displayPart.isEmpty ? 2 : 1)
                if !task.displayPart.isEmpty {
                    Text(task.displayPart)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if !task.ownerName.isEmpty {
                    Label(task.ownerName, systemImage: "person.crop.square")
                        .labelStyle(CompactLabelStyle())
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Text(OfflineFormat.completedLine(task))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, minHeight: OfflineCoverView.height, maxHeight: OfflineCoverView.height,
                   alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One line of 最近播放: small cover, title, where it stopped and when.
struct OfflineRecentRow: View {
    let task: OfflineTask

    var body: some View {
        HStack(spacing: 10) {
            OfflineCoverView(task: task, width: 80, height: 50)
                .overlay(alignment: .bottom) {
                    OfflineWatchedBar(task: task)
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(task.displayPart.isEmpty ? task.title : "\(task.title) · \(task.displayPart)")
                    .font(.subheadline)
                    .lineLimit(1)
                Text(line)
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "play.circle")
                .font(.system(size: 22))
                .foregroundColor(.biliPink)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// 「看到 03:12 / 24:00 · 12-14 08:30」.
    private var line: String {
        var parts = [OfflineFormat.watched(task, withTotal: true) ?? "从头播放"]
        if let at = task.lastPlayedAt { parts.append(Fmt.dateTime(Int64(at.timeIntervalSince1970))) }
        return parts.joined(separator: " · ")
    }
}

struct OfflineCoverChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.monospacedDigit())
            .foregroundColor(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
            .padding(4)
    }
}

/// The pink line at the foot of a cover: how far the part was watched.
struct OfflineWatchedBar: View {
    let task: OfflineTask

    var body: some View {
        if task.duration > 0, task.resumePosition > 0 || task.isWatched {
            GeometryReader { g in
                let share = task.isWatched ? 1 : min(1, task.resumePosition / task.duration)
                Rectangle()
                    .fill(Color.biliPink)
                    .frame(width: g.size.width * share, height: 2)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
    }
}

/// The cover saved next to the video (shown offline), else the network image.
struct OfflineCoverView: View {
    let task: OfflineTask
    var width: CGFloat = OfflineCoverView.width
    var height: CGFloat = OfflineCoverView.height
    static let width: CGFloat = 128
    static let height: CGFloat = 80

    var body: some View {
        Group {
            if let image = OfflineCoverStore.image(for: task.id) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                RemoteImage(url: task.cover, width: Self.width)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Text

enum OfflineFormat {
    /// 「缓存中 2.3 MB/s」 / 「正在合并音视频…」 / 「等待 Wi-Fi」 / 「已暂停」 / 「缓存失败：…」.
    static func status(_ task: OfflineTask, speed: Double?, isMerging: Bool = false, hold: OfflineHold? = nil) -> String {
        switch task.state {
        case .downloading:
            if isMerging { return "正在合并音视频…" }
            if let speed, speed > 0 { return "缓存中 \(Fmt.speed(speed))" }
            return task.totalBytes > 0 ? "缓存中" : "正在连接…"
        case .waiting: return hold == nil ? "等待缓存" : holdReason(hold)
        case .paused: return "已暂停，点击继续"
        case .failed: return "缓存失败：\(task.errorMessage ?? "请重试")，点击重试"
        case .completed: return "已缓存"
        }
    }

    static func holdReason(_ hold: OfflineHold?) -> String {
        switch hold {
        case .offline: return "等待网络"
        case .metered: return "等待 Wi-Fi"
        case nil: return ""
        }
    }

    /// 「45.2 MB / 120.3 MB」; before the server told the size, the sheet's estimate (「约 120 MB」).
    static func size(_ task: OfflineTask) -> String {
        let received = Fmt.bytes(Double(task.receivedBytes))
        guard task.totalBytes > 0 else {
            if task.estimatedBytes > 0 {
                let estimate = "约 \(Fmt.bytes(Double(task.estimatedBytes)))"
                return task.receivedBytes > 0 ? "\(received) / \(estimate)" : estimate
            }
            return task.receivedBytes > 0 ? received : ""
        }
        return "\(received) / \(Fmt.bytes(Double(task.expectedBytes)))"
    }

    /// 「3 个 · 1.2 GB / 3.4 GB · 4.5 MB/s · 64 线程 · 剩余约 8 分钟」; the threads only while something comes in.
    static func queue(_ summary: OfflineQueueSummary, threads: Int = 0) -> String {
        var parts = ["共 \(summary.count) 个"]
        let received = Fmt.bytes(Double(summary.receivedBytes))
        parts.append(summary.expectedBytes > 0 ? "\(received) / \(Fmt.bytes(Double(summary.expectedBytes)))" : received)
        if summary.bytesPerSecond > 0 {
            parts.append(Fmt.speed(summary.bytesPerSecond))
            if threads > 0 { parts.append("\(threads) 线程") }
        }
        if let left = summary.secondsLeft { parts.append(timeLeft(left)) }
        return parts.joined(separator: " · ")
    }

    /// 「剩余不到 1 分钟」 / 「剩余约 8 分钟」 / 「剩余约 1 小时 20 分钟」.
    static func timeLeft(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        if seconds < 60 { return "剩余不到 1 分钟" }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return "剩余约 \(minutes) 分钟" }
        let rest = minutes % 60
        return rest == 0 ? "剩余约 \(minutes / 60) 小时" : "剩余约 \(minutes / 60) 小时 \(rest) 分钟"
    }

    /// 「1080P 高清 · 120.3 MB · 弹幕 1234 · 看到 03:12」.
    static func completedLine(_ task: OfflineTask) -> String {
        var parts: [String] = []
        if !task.qualityTitle.isEmpty { parts.append(task.qualityTitle) }
        if task.totalBytes > 0 { parts.append(Fmt.bytes(Double(task.totalBytes))) }
        if let danmaku = danmaku(task) { parts.append(danmaku) }
        if let watched = watched(task) { parts.append(watched) }
        return parts.joined(separator: " · ")
    }

    /// 「弹幕 1234」 / 「弹幕下载中」 / 「弹幕未下载」; nil when none were asked for.
    static func danmaku(_ task: OfflineTask) -> String? {
        switch task.danmakuState {
        case .none: return nil
        case .pending: return "弹幕下载中"
        case .failed: return "弹幕未下载"
        case .saved: return "弹幕 \(Fmt.count(task.danmakuCount))"
        }
    }

    /// 「已看完」 / 「看到 03:12」 (`withTotal`: 「看到 03:12 / 24:00」); nil for a part not begun.
    static func watched(_ task: OfflineTask, withTotal: Bool = false) -> String? {
        if task.isWatched { return "已看完" }
        guard task.resumePosition > 0 else { return nil }
        let at = "看到 \(Fmt.duration(task.resumePosition))"
        return withTotal && task.duration > 0 ? "\(at) / \(Fmt.duration(task.duration))" : at
    }

    /// GB with one decimal for device storage.
    static func storage(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_073_741_824
        return gb >= 1 ? String(format: "%.1f GB", gb) : Fmt.bytes(Double(bytes))
    }
}

// MARK: - Cover files

/// `cover.jpg` in each task's directory, so 离线缓存 shows covers without a network.
@MainActor
enum OfflineCoverStore {
    static let fileName = "cover.jpg"
    private static let memory = NSCache<NSString, UIImage>()
    /// Ids whose file was looked for and not found (rows re-render twice a second while downloading).
    private static var missing = Set<String>()

    private static func url(for id: String) -> URL {
        OfflineDownloadManager.shared.dependencies.layout.directory(for: id).appendingPathComponent(fileName)
    }

    static func image(for id: String) -> UIImage? {
        if let hit = memory.object(forKey: id as NSString) { return hit }
        if missing.contains(id) { return nil }
        guard let data = try? Data(contentsOf: url(for: id)), let image = UIImage(data: data) else {
            missing.insert(id)
            return nil
        }
        memory.setObject(image, forKey: id as NSString)
        return image
    }

    /// Downloads the (resized) cover once per task, in the background.
    static func save(for tasks: [OfflineTask]) {
        let targets = tasks.filter { !$0.cover.isEmpty }.map { (id: $0.id, cover: $0.cover, file: url(for: $0.id)) }
        guard !targets.isEmpty else { return }
        Task.detached(priority: .utility) {
            for target in targets where !FileManager.default.fileExists(atPath: target.file.path) {
                let thumb = Fmt.thumb(target.cover, width: 384)
                guard let image = await ImagePipeline.shared.image(for: thumb),
                      let data = image.jpegData(compressionQuality: 0.85) else { continue }
                try? FileManager.default.createDirectory(at: target.file.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                guard (try? data.write(to: target.file, options: .atomic)) != nil else { continue }
                let id = target.id
                await MainActor.run {
                    missing.remove(id)
                    memory.setObject(image, forKey: id as NSString)
                }
            }
        }
    }

    /// Covers that could not be fetched when their part was queued (no network then): once more.
    static func saveMissing(for tasks: [OfflineTask]) {
        let lacking = tasks.filter { !$0.cover.isEmpty && !FileManager.default.fileExists(atPath: url(for: $0.id).path) }
        for task in lacking { missing.remove(task.id) }
        save(for: lacking)
    }
}

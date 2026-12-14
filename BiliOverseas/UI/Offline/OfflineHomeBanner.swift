import SwiftUI

/// 首页, under the top tabs: with no network (or 推荐 unable to load) and videos in the cache, one line that leads
/// to 离线缓存 — on a plane the feed has nothing to show, and what can be watched must not be three taps away.
struct OfflineHomeBanner: View {
    @ObservedObject var feed: PagedListModel<VideoCard>
    @ObservedObject private var network = OfflineNetworkMonitor.shared
    @ObservedObject private var manager = OfflineDownloadManager.shared
    @EnvironmentObject private var router: TabRouter

    var body: some View {
        let cached = manager.tasks.reduce(0) { $1.isCompleted ? $0 + 1 : $0 }
        let offline = !network.state.isOnline
        // A network that is there in name only (the plane's Wi-Fi without a pass) shows as a feed that fails.
        let feedFailed = feed.items.isEmpty && feed.errorMessage != nil
        if cached > 0, offline || feedFailed {
            Button {
                router.push(.offline)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.slash")
                    Text(offline ? "当前没有网络" : "网络好像不通")
                    Spacer(minLength: 8)
                    Text("看离线缓存（\(cached)）")
                        .fontWeight(.semibold)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                }
                .font(.system(size: 14))
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(Color.biliPink)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("当前没有网络，打开离线缓存")
        }
    }
}

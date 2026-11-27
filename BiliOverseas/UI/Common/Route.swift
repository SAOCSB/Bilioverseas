import Combine
import SwiftUI

/// Every push destination in the app. Views navigate with `NavigationLink(value: Route.x)` or
/// `router.push(.x)`; `RouteView` maps a route to its screen.
enum Route: Hashable {
    case video(VideoRef)
    case user(mid: Int64)
    /// A user's space opened on its 动态 tab (我的 → 动态).
    case userDynamics(mid: Int64)
    case searchHome
    case search(keyword: String)
    case favorites(mid: Int64?)
    case favFolder(id: Int64, title: String)
    case history
    case watchLater
    /// 离线缓存 (我的), and one cached part played offline.
    case offline
    case offlinePlayer(id: String)
    case bangumiFollows
    /// 番剧索引 (番剧 tab), opened on one season type (1 番剧, 4 国创, 2 电影, 5 电视剧, 3 纪录片).
    case bangumiIndex(seasonType: Int)
    /// Any comment area (`oid` + `type`, e.g. a 图文 dynamic), shown with the in-app comment UI.
    case comments(oid: Int64, type: Int, title: String)
    case popularWeekly
    case popularPrecious
    case following(mid: Int64)
    case fans(mid: Int64)
    case live(roomId: Int64)
    case login
    /// The login page on one way of logging in, to add it next to the other.
    case loginWith(LoginQRViewModel.Mode)
    case settings
    case settingsAcceleration
    case settingsPlayer
    case settingsDanmaku
    case settingsFeedFilter
    case settingsSmartSkip
    /// 广告跳过 → 空降助手 (BilibiliSponsorBlock source settings).
    case settingsSponsorBlock
    case about
    case web(URL)
    /// 消息中心 (首页 bell), one of its feeds, and a 私信 conversation.
    case messages
    case messageFeed(MessageFeedKind)
    case whisper(WhisperPeer)
    /// 短视频 (vertical swipe feed), entered by opening a portrait video, as in the official app.
    case shortVideos(start: ShortVideoItem?)
}

extension VideoCard {
    /// Where tapping this card goes. Portrait videos open the 短视频 feed (「竖屏视频进入短视频」).
    var route: Route? {
        switch kind {
        case .video:
            guard aid != 0 || !bvid.isEmpty else { return nil }
            if isPortraitVideo, AppSettings.shared.general.portraitOpensShortVideo {
                return .shortVideos(start: ShortVideoAPI.item(from: self))
            }
            return .video(videoRef)
        case .bangumi:
            return .video(videoRef)
        case .live:
            return roomId != 0 ? .live(roomId: roomId) : nil
        case .article, .ad, .other:
            if !bvid.isEmpty || aid != 0 { return .video(videoRef) }
            return URL(string: uri.biliHTTPS).map { .web($0) }
        }
    }
}

/// Navigation state for one tab's `NavigationStack`.
final class TabRouter: ObservableObject {
    @Published var path = NavigationPath()

    func push(_ route: Route) { path.append(route) }
    func pop() { if !path.isEmpty { path.removeLast() } }

    /// With no slide: something else moves (`VideoMorph`).
    func pushWithoutAnimation(_ route: Route) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { path.append(route) }
    }

    func popWithoutAnimation() {
        guard !path.isEmpty else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { path.removeLast() }
    }
    func popToRoot() { path = NavigationPath() }

    /// Calls `onPush` whenever the stack grows beyond `depth` (the depth at which the asking page is on top). A
    /// subscription and not `onChange`: SwiftUI does not serve a page while a fullscreen presentation covers it, and
    /// that is when a page opened from elsewhere (`DeepLinkCenter`: a link, the clipboard question) has to end the
    /// fullscreen above it.
    func pushes(above depth: Int, _ onPush: @escaping () -> Void) -> AnyCancellable {
        $path.map(\.count).removeDuplicates().sink { count in
            if count > depth { onPush() }
        }
    }
}

/// Resolves a route to its screen. Each screen type is implemented by its feature folder.
struct RouteView: View {
    let route: Route

    var body: some View {
        switch route {
        case .video(let ref):
            VideoDetailView(ref: ref)
        case .user(let mid):
            UserSpaceView(mid: mid)
        case .userDynamics(let mid):
            UserSpaceView(mid: mid, initialTab: .dynamics)
        case .searchHome:
            SearchView()
        case .search(let keyword):
            SearchResultView(keyword: keyword)
        case .favorites(let mid):
            FavoritesView(mid: mid)
        case .favFolder(let id, let title):
            FavFolderDetailView(folderId: id, title: title)
        case .history:
            HistoryView()
        case .watchLater:
            WatchLaterView()
        case .offline:
            OfflineDownloadsView()
        case .offlinePlayer(let id):
            OfflinePlayerView(taskId: id)
        case .bangumiFollows:
            MyBangumiFollowsView()
        case .bangumiIndex(let seasonType):
            BangumiIndexView(seasonType: seasonType)
        case .comments(let oid, let type, let title):
            VideoCommentsView(oid: oid, type: type)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
        case .popularWeekly:
            PopularWeeklyView()
        case .popularPrecious:
            PopularPreciousView()
        case .following(let mid):
            RelationListView(mid: mid, kind: .following)
        case .fans(let mid):
            RelationListView(mid: mid, kind: .fans)
        case .live(let roomId):
            LiveRoomView(roomId: roomId)
        case .login:
            LoginView()
        case .loginWith(let mode):
            LoginView(mode: mode)
        case .settings:
            SettingsView()
        case .settingsAcceleration:
            AccelerationSettingsView()
        case .settingsPlayer:
            PlayerSettingsView()
        case .settingsDanmaku:
            DanmakuSettingsView()
        case .settingsFeedFilter:
            FeedFilterSettingsView()
        case .settingsSmartSkip:
            SmartSkipSettingsView()
        case .settingsSponsorBlock:
            SponsorBlockSettingsView()
        case .about:
            AboutView()
        case .web(let url):
            if SafariView.canOpen(url) {
                SafariView(url: url)
                    .ignoresSafeArea()
                    .toolbar(.hidden, for: .tabBar)
            } else {
                ExternalLinkView(url: url)
            }
        case .messages:
            MessagesView()
        case .messageFeed(let kind):
            MessageFeedView(kind: kind)
        case .whisper(let peer):
            WhisperChatView(peer: peer)
        case .shortVideos(let start):
            ShortVideoFeedView(start: start)
        }
    }
}

enum RelationKind: String, Hashable {
    case following, fans
}

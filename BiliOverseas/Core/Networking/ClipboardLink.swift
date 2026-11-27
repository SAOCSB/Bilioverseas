import Foundation

/// 「识别剪贴板里的链接」: what the app offers to open for text found on the clipboard when it becomes active
/// (`ClipboardLinkWatcher`).
enum ClipboardLink {
    /// Never offered, by the first label of the host: sign-in pages (the QR login copies one itself, with its key)
    /// and API addresses, which nothing in the app opens usefully.
    static let ignoredHostLabels: Set<String> = ["passport", "account", "api", "app"]
    /// Longer texts are not looked through: a link someone means to open is copied alone or as share text.
    static let maxLength = 2000

    /// The Bilibili page the text points to, when it is worth asking about: a video, a user, a live room, a search,
    /// a short link or another page of the site. nil for other text, a bare id, the bare site, sign-in pages and
    /// API addresses.
    static func target(in text: String) -> BiliLinkTarget? {
        guard text.count <= maxLength else { return nil }
        // Links only: a bare 「BV…」 is a keyword for the search field, not something to ask about. A text with a
        // sign-in link in it is left alone altogether.
        let links = BiliLinkParser.linkCandidates(in: text)
        guard !links.contains(where: isIgnored),
              let target = links.lazy.compactMap({ BiliLinkParser.parse(url: $0) }).first else { return nil }
        switch target {
        case .video, .user, .live, .search, .shortLink:
            return target
        case .web(let page):
            return page.path.count <= 1 ? nil : target
        }
    }

    /// The title the official app's share text starts with (「【标题-哔哩哔哩】 https://b23.tv/…」; the title may
    /// have brackets of its own), for the question.
    static func title(in text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("【"), let close = text.lastIndex(of: "】") else { return nil }
        var title = String(text[text.index(after: text.startIndex)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in ["-哔哩哔哩", "- 哔哩哔哩", "_哔哩哔哩_bilibili"] where title.hasSuffix(suffix) {
            title = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        }
        guard !title.isEmpty else { return nil }
        return title.count > 60 ? String(title.prefix(60)) + "…" : title
    }

    /// What would open, for the question.
    static func summary(of target: BiliLinkTarget) -> String {
        switch target {
        case .video(let ref):
            if ref.epId != 0 { return "番剧 ep\(ref.epId)" }
            if ref.seasonId != 0 { return "番剧 ss\(ref.seasonId)" }
            return "视频 " + (ref.bvid.isEmpty ? "av\(ref.aid)" : ref.bvid)
        case .user(let mid):
            return "用户主页 \(mid)"
        case .live(let roomId):
            return "直播间 \(roomId)"
        case .search(let keyword):
            return "搜索「\(keyword)」"
        case .shortLink(let url), .web(let url):
            let page = (url.host ?? "") + url.path
            return page.count > 60 ? String(page.prefix(60)) + "…" : page
        }
    }

    /// The question's text: the share text's title when it has one, then what would open.
    static func message(for target: BiliLinkTarget, text: String) -> String {
        guard let title = title(in: text) else { return summary(of: target) }
        return title + "\n" + summary(of: target)
    }

    /// The same link gives the same key (whatever text came with it), so it is asked about once.
    static func key(of target: BiliLinkTarget) -> String {
        switch target {
        case .video(let ref): return "video:\(ref.bvid):\(ref.aid):\(ref.epId):\(ref.seasonId)"
        case .user(let mid): return "user:\(mid)"
        case .live(let roomId): return "live:\(roomId)"
        case .search(let keyword): return "search:\(keyword)"
        case .shortLink(let url), .web(let url): return "url:\(url.host?.lowercased() ?? "")\(url.path)"
        }
    }

    private static func isIgnored(_ url: URL) -> Bool {
        guard let label = url.host?.lowercased().split(separator: ".").first else { return true }
        return ignoredHostLabels.contains(String(label))
    }
}

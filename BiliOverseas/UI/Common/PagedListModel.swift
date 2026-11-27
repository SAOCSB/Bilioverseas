import SwiftUI

/// Generic infinite-scroll list state. `fetch` receives the previous page's `next` cursor
/// (nil for the first page). Items are de-duplicated by `id`.
@MainActor
final class PagedListModel<Item: Identifiable>: ObservableObject where Item.ID: Hashable {
    @Published private(set) var items: [Item] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = true
    /// A page has arrived since the last `replace` (tells "not loaded yet" from "loaded, nothing to show").
    @Published private(set) var didLoad = false
    @Published var errorMessage: String?

    private var next: String?
    private var seen = Set<Item.ID>()
    /// Rows removed `forGood` (不感兴趣 / 隐藏 in the feeds): no later page or refresh brings them back.
    private var removed = Set<Item.ID>()
    /// The last rows came on screen while a page was loading; their `onAppear` will not fire again, so
    /// the next page is loaded once that one is in.
    private var wantsMore = false
    /// `loadIfNeeded` came while a load was still marked as running. When that load was a cancelled one (SwiftUI
    /// restarts a view's `.task`, and the old run takes a moment to unwind), nothing would load the first page:
    /// it is asked again once that load has ended without one.
    private var wantsFirstPage = false
    private var generation = 0
    private let fetch: (String?) async throws -> Page<Item>
    /// Optional post-filter (e.g. FeedFilter) applied to every page.
    var filter: ((Item) -> Bool)?
    /// 「保留首页推荐刷新」: a refresh puts the new first page above the rows already shown (keeping at
    /// most 50 of them once there are more than 200) instead of replacing them.
    var keepOnRefresh = false
    /// After such a refresh: the first row that was shown before it (「上次看到这里」), else nil.
    @Published private(set) var lastSeenID: Item.ID?

    init(filter: ((Item) -> Bool)? = nil, fetch: @escaping (String?) async throws -> Page<Item>) {
        self.fetch = fetch
        self.filter = filter
    }

    var isEmpty: Bool { items.isEmpty }

    /// Reloads from the first page. `next` / `hasMore` are only replaced once the first page
    /// arrives, so a failed or cancelled refresh keeps paging from where the shown rows end.
    func refresh() async {
        generation += 1
        errorMessage = nil
        isLoading = false
        wantsMore = false
        wantsFirstPage = false
        await load(reset: true)
    }

    /// First load only: a list that already loaded (even empty, e.g. everything filtered) is not
    /// re-requested every time it reappears; a failed first load is retried.
    func loadIfNeeded() async {
        guard items.isEmpty, !didLoad else { return }
        if isLoading {
            wantsFirstPage = true
            return
        }
        await load(reset: false)
    }

    func loadMore() async {
        guard hasMore, !isLoading else { return }
        await load(reset: false)
    }

    /// Call from a row's `.onAppear`; loads more when one of the last items appears.
    func onItemAppear(_ item: Item) {
        guard hasMore, items.suffix(4).contains(where: { $0.id == item.id }) else { return }
        if isLoading { wantsMore = true } else { Task { await loadMore() } }
    }

    /// Drops rows from the list. `forGood`: they also stay out of later pages and refreshes until `replace`
    /// (不感兴趣 / 隐藏 in the feeds). Otherwise a refresh shows them again while the server still has them,
    /// which is how a failed delete is rolled back and how a taken-back filter rule shows its rows again.
    func remove(where predicate: (Item) -> Bool, forGood: Bool = false) {
        if forGood { for item in items where predicate(item) { removed.insert(item.id) } }
        items.removeAll(where: predicate)
    }

    /// Replaces the rows (e.g. `replace([])` when the query changes): paging restarts from the first
    /// page and a page still in flight for the old rows is dropped.
    func replace(_ newItems: [Item]) {
        generation += 1
        items = newItems
        seen = Set(newItems.map(\.id))
        removed = []
        wantsMore = false
        wantsFirstPage = false
        lastSeenID = nil
        next = nil
        hasMore = true
        didLoad = !newItems.isEmpty
        isLoading = false
        errorMessage = nil
    }

    private func load(reset: Bool) async {
        isLoading = true
        let gen = generation
        var emptyStreak = 0
        /// `keepOnRefresh`: where this refresh's rows go (above the kept ones).
        var insertAt: Int?
        do {
            var cursor = reset ? nil : next
            while true {
                let page = try await fetch(cursor)
                guard gen == generation else { return }
                if reset && cursor == nil {
                    if keepOnRefresh && !items.isEmpty {
                        if items.count > 200 { items = Array(items.prefix(50)) }
                        seen = Set(items.map(\.id))
                        lastSeenID = items.first?.id
                        insertAt = 0
                    } else {
                        items = []
                        seen = []
                        lastSeenID = nil
                    }
                }
                var fresh: [Item] = []
                for item in page.items where !seen.contains(item.id) && !removed.contains(item.id) {
                    if let filter, !filter(item) { continue }
                    seen.insert(item.id)
                    fresh.append(item)
                }
                if let at = insertAt {
                    items.insert(contentsOf: fresh, at: at)
                    insertAt = at + fresh.count
                } else {
                    items.append(contentsOf: fresh)
                }
                next = page.next
                hasMore = page.hasMore
                didLoad = true
                // A fully filtered page should not stall infinite scroll.
                if fresh.isEmpty && page.hasMore && emptyStreak < 3 {
                    emptyStreak += 1
                    cursor = page.next
                    continue
                }
                break
            }
            errorMessage = nil
            // A refresh that kept the rows and found nothing new would otherwise look like it did nothing.
            if insertAt == 0 { ToastCenter.shared.show("暂时没有新的推荐，稍后再刷新试试") }
        } catch BiliError.cancelled {
        } catch is CancellationError {
        } catch {
            if gen == generation {
                errorMessage = error.localizedDescription
                // The rows shown stay; the footer with the error is out of sight below them.
                if reset && !items.isEmpty { ToastCenter.shared.show("刷新失败：\(error.localizedDescription)") }
            }
        }
        if gen == generation {
            isLoading = false
            if wantsFirstPage {
                wantsFirstPage = false
                // Cancelled before a page came: the caller that was turned away still waits for the first one.
                if items.isEmpty && !didLoad && errorMessage == nil { Task { await loadIfNeeded() } }
            }
            if wantsMore {
                wantsMore = false
                if hasMore { Task { await loadMore() } }
            }
        }
    }
}

/// Standard loading / error / empty footer for lists.
struct ListFooter: View {
    let isLoading: Bool
    let hasMore: Bool
    let isEmpty: Bool
    let error: String?
    var emptyText: String = "这里什么都没有"
    var retry: (() -> Void)?

    var body: some View {
        Group {
            if let error {
                VStack(spacing: 8) {
                    Text(error).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if let retry { Button("重试", action: retry).buttonStyle(.bordered) }
                }
            } else if isLoading {
                ProgressView()
            } else if isEmpty && !(hasMore && retry != nil) {
                Text(emptyText).font(.footnote).foregroundStyle(.secondary)
            } else if !hasMore {
                Text("没有更多了").font(.caption).foregroundStyle(.tertiary)
            } else if let retry {
                // Normally the last rows' onAppear already started the next page. This is shown when
                // nothing will (e.g. several fully filtered pages in a row), so scrolling cannot stall.
                Button("加载更多", action: retry)
                    .font(.footnote)
                    .buttonStyle(.borderless)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }
}

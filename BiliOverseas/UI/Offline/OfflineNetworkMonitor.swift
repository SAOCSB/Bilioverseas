import Combine
import Foundation
import Network

/// What the device is connected through. The 离线缓存 queue asks it whether a download may run (no network at all,
/// or mobile data with 「仅在 Wi-Fi 下缓存」 on), and 首页 shows the way into the cache while there is no network.
final class OfflineNetworkMonitor: ObservableObject {
    static let shared = OfflineNetworkMonitor()

    /// Changes on the main thread.
    @Published private(set) var state: OfflineNetworkState

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var latest: OfflineNetworkState

    private init() {
        // The debug cut (`-BiliNoNetwork`) stands for a plane: nothing is reachable, whatever the Mac is on.
        let first = NetworkCut.isOn ? OfflineNetworkState(isOnline: false, isMetered: false)
            : OfflineNetworkState(isOnline: true, isMetered: NetworkCut.pretendsMetered)
        state = first
        latest = first
        guard !NetworkCut.isOn else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            self?.update(OfflineNetworkState(isOnline: path.status == .satisfied,
                                             isMetered: path.isExpensive || NetworkCut.pretendsMetered))
        }
        monitor.start(queue: DispatchQueue(label: "bili.offline.network", qos: .utility))
    }

    /// The latest state, from any thread (the download manager reads it while it decides what may run).
    var current: OfflineNetworkState {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    private func update(_ new: OfflineNetworkState) {
        lock.lock()
        let changed = latest != new
        latest = new
        lock.unlock()
        guard changed else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state != new else { return }
            self.state = new
        }
    }
}

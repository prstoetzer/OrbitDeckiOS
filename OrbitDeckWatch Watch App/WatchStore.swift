import Foundation
import Combine
import WatchConnectivity

/// The watch side of the iPhone link: receives the pass list the iPhone publishes
/// (WatchConnectivity application context), keeps the last copy so the app opens
/// with something to show, and asks a reachable iPhone for a fresh one.
@MainActor
final class WatchStore: NSObject, ObservableObject {
    @Published private(set) var payload: OrbitDeckWatchPayload?
    /// True while waiting for a reply to a refresh request.
    @Published private(set) var isRequesting = false

    private static let savedKey = "lastPayload"

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.savedKey) {
            payload = try? OrbitDeckWatchPayload.decode(data)
        }
    }

    #if DEBUG
    /// Previews: a store showing a fixed payload instead of the saved copy.
    init(preview: OrbitDeckWatchPayload?) {
        super.init()
        payload = preview
    }
    #endif

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    /// Ask the iPhone for the latest passes (only while it's reachable; otherwise
    /// the next application-context update arrives by itself).
    func requestRefresh() {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable, !isRequesting else { return }
        isRequesting = true
        session.sendMessage([OrbitDeckWatchPayload.requestKey: true]) { [weak self] reply in
            let data = reply[OrbitDeckWatchPayload.contextKey] as? Data
            Task { @MainActor in
                if let data { self?.apply(data) }
                self?.isRequesting = false
            }
        } errorHandler: { [weak self] _ in
            Task { @MainActor in self?.isRequesting = false }
        }
    }

    fileprivate func apply(_ data: Data) {
        guard let decoded = try? OrbitDeckWatchPayload.decode(data) else { return }
        // Replies and context updates can arrive out of order: keep the newest.
        if let current = payload, current.generatedAt > decoded.generatedAt { return }
        payload = decoded
        UserDefaults.standard.set(data, forKey: Self.savedKey)
    }

    /// The iPhone was factory reset (it sends an empty context).
    fileprivate func clear() {
        payload = nil
        UserDefaults.standard.removeObject(forKey: Self.savedKey)
    }
}

extension WatchStore: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {
        guard state == .activated else { return }
        let data = session.receivedApplicationContext[OrbitDeckWatchPayload.contextKey] as? Data
        Task { @MainActor in
            if let data { self.apply(data) }
            self.requestRefresh()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        let data = context[OrbitDeckWatchPayload.contextKey] as? Data
        let cleared = context.isEmpty
        Task { @MainActor in
            if let data { self.apply(data) } else if cleared { self.clear() }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in self.requestRefresh() }
    }
}

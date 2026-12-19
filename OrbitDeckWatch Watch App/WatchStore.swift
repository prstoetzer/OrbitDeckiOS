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
        #if DEBUG
        // Launch argument for testing the UI without an iPhone link (simulator,
        // screenshots): sample passes, one of them in progress.
        if ProcessInfo.processInfo.arguments.contains("-odWatchSamplePasses") {
            payload = Self.samplePayload()
        }
        #endif
    }

    #if DEBUG
    /// Sample passes for previews and `-odWatchSamplePasses`: one in progress (sky
    /// plot live) and four upcoming, with a long name and an hours-away pass.
    static func samplePayload(now: Date = .now) -> OrbitDeckWatchPayload {
        func pass(_ name: String, norad: UInt, aosIn minutes: Double, length: Double,
                  maxEl: Double, from az0: Double, to az1: Double) -> OrbitDeckWatchPayload.Pass {
            let aos = now.addingTimeInterval(minutes * 60)
            let steps = 30
            let offsets = (0...steps).map { Int(length * 60 * Double($0) / Double(steps)) }
            let az = (0...steps).map { Int(((az0 + (az1 - az0) * Double($0) / Double(steps)) * 10).rounded()) }
            let el = (0...steps).map { Int((sin(Double.pi * Double($0) / Double(steps)) * maxEl * 10).rounded()) }
            return OrbitDeckWatchPayload.Pass(
                satellite: name, norad: norad, aos: aos, tca: aos.addingTimeInterval(length * 30),
                los: aos.addingTimeInterval(length * 60), maxElevation: maxEl, aosAzimuth: az0, losAzimuth: az1,
                trackOffsets: offsets, trackAzimuths: az, trackElevations: el)
        }
        return OrbitDeckWatchPayload(
            generatedAt: now, siteName: "Home", utc: true, priorities: false,
            passes: [
                pass("SO-50", norad: 27607, aosIn: -3, length: 12, maxEl: 48, from: 200, to: 30),
                pass("ISS (ZARYA)", norad: 25544, aosIn: 4, length: 10, maxEl: 72, from: 300, to: 120),
                pass("TEVEL2-9 (RADFXSAT-2)", norad: 99001, aosIn: 61, length: 13, maxEl: 18, from: 10, to: 160),
                pass("AO-91", norad: 43017, aosIn: 140, length: 14, maxEl: 35, from: 160, to: 340),
                pass("AO-7_[U/v]", norad: 7530, aosIn: 300, length: 18, maxEl: 62, from: 350, to: 190),
            ])
    }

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

    private var lastRequest = Date.distantPast
    private var requestTimeout: Task<Void, Never>?

    /// Ask the iPhone for the latest passes (only while it's reachable; otherwise
    /// the next application-context update arrives by itself). Opening the app
    /// asks at most once a minute; the Refresh button (`force`) always asks.
    func requestRefresh(force: Bool = false) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable, !isRequesting else { return }
        guard force || Date.now.timeIntervalSince(lastRequest) > 60 else { return }
        lastRequest = .now
        isRequesting = true
        // A request to an iPhone that never answers must not leave the spinner up.
        requestTimeout?.cancel()
        requestTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            self?.isRequesting = false
        }
        // WatchConnectivity calls both handlers on a background queue. They must be
        // @Sendable (not main-actor closures inherited from this method), or the
        // Swift 6 runtime isolation check traps the app when the reply arrives.
        session.sendMessage([OrbitDeckWatchPayload.requestKey: true], replyHandler: { @Sendable [weak self] reply in
            let data = reply[OrbitDeckWatchPayload.contextKey] as? Data
            Task { @MainActor in
                if let data { self?.apply(data) }
                self?.finishRequest()
            }
        }, errorHandler: { @Sendable [weak self] _ in
            Task { @MainActor in self?.finishRequest() }
        })
    }

    private func finishRequest() {
        requestTimeout?.cancel()
        isRequesting = false
    }

    fileprivate func apply(_ data: Data) {
        guard let decoded = try? OrbitDeckWatchPayload.decode(data) else { return }
        // Replies and context updates can arrive out of order: keep the newest.
        if let current = payload, current.generatedAt > decoded.generatedAt { return }
        // The iPhone often answers with the copy the watch already has: don't
        // redraw (or rewrite storage) for it.
        guard decoded != payload else { return }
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

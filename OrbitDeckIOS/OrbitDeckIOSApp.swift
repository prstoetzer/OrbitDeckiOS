import SwiftUI

@main
struct OrbitDeckIOSApp: App {
    @StateObject private var store = OrbitStore()
    @StateObject private var notifications = NotificationRouter()
    @StateObject private var rig = RigController()
    @StateObject private var rotator = RotatorController()
    @StateObject private var audio = AudioHub()
    @StateObject private var qsoLog = QSOStore()
    @StateObject private var recorder = PassRecorder()
    @StateObject private var sstv = SSTVDecoder()
    @StateObject private var ft4 = FT4Engine()
    @StateObject private var voice = RemoteVoiceController()
    @StateObject private var autoSwitch = AutoSwitchController()
    @StateObject private var packet = PacketEngine()
    @StateObject private var ssdv = SSDVReceiver()
    @StateObject private var cw = CWDecoder()
    @StateObject private var cwKeyer = CWKeyer()
    @StateObject private var liveActivity = LiveActivityController()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Background refresh for the next-pass Live Activity; must be registered
        // before launch finishes, including a cold launch in the background.
        LiveActivityController.registerBackgroundRefresh()
        // Listen for the watch from the start (see WatchSyncService.activate).
        WatchSyncService.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(notifications)
                .environmentObject(rig)
                .environmentObject(rotator)
                .environmentObject(audio)
                .environmentObject(qsoLog)
                .environmentObject(recorder)
                .environmentObject(sstv)
                .environmentObject(ft4)
                .environmentObject(voice)
                .environmentObject(autoSwitch)
                .environmentObject(packet)
                .environmentObject(ssdv)
                .environmentObject(cw)
                .environmentObject(cwKeyer)
                .environmentObject(liveActivity)
                .preferredColorScheme(.dark)
                .task {
                    notifications.activate()
                    rig.attach(store)
                    rotator.attach(store, autoSwitch: autoSwitch)
                    RigctldServer.shared.attach(rig)
                    RotctldServer.shared.attach(rotator)
                    audio.attach(rig)
                    qsoLog.attach()
                    recorder.attach(qsoLog)
                    sstv.attach(qsoLog)
                    ft4.attach(rig: rig, qso: qsoLog)
                    // Per-satellite TX audio delay: follows the selected satellite.
                    ft4.satelliteTxAudioDelayOverride = { [weak orbit = store] in
                        guard let orbit, let id = orbit.selectedSatellite?.id else { return nil }
                        return orbit.txDelayOverride(for: id).ft4AudioDelayMs
                    }
                    voice.attach(rig: rig, hub: audio)
                    packet.attach(rig: rig, audio: audio, store: store, qso: qsoLog)
                    cwKeyer.attach(rig: rig, qso: qsoLog, store: store, decoder: cw, audio: audio)
                    ssdv.attach(packet: packet, qso: qsoLog, store: store)
                    await store.bootstrap()
                    // After bootstrap so the first tick sees the loaded catalog/selection.
                    autoSwitch.attach(store)
                    liveActivity.attach(store: store, autoSwitch: autoSwitch)
                    WatchSyncService.shared.attach(store: store, autoSwitch: autoSwitch)
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        // A Live Activity can only start (or be scheduled) in the foreground.
                        liveActivity.didBecomeActive()
                        Task { await liveActivity.refresh() }
                        Task { await WatchSyncService.shared.syncIfNeeded() }
                    case .background:
                        liveActivity.didEnterBackground()
                        qsoLog.flushFT4Traffic()   // the coalesced FT4 activity write
                    default:
                        break
                    }
                }
        }
    }
}

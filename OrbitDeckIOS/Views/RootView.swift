import SwiftUI
import UIKit
import UserNotifications

/// Routes a tapped pass-reminder notification to the Home screen. Mirrors the
/// `@preconcurrency` delegate pattern used by LocationProvider; the notification
/// callbacks are delivered on the main thread.
@MainActor
final class NotificationRouter: NSObject, ObservableObject, @preconcurrency UNUserNotificationCenterDelegate {
    @Published var openHomeRequested = false
    /// In-app navigation request (e.g. a readiness-checklist fix); RootView selects it.
    @Published var openDestination: OrbitDestination?

    func activate() { UNUserNotificationCenter.current().delegate = self }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Suppress the alert *sound* while a digital-audio op is running (FT4, SSTV,
        // recording) — a beep would be transmitted on FT4 or corrupt a decode.
        completionHandler(AudioActivity.isActive ? [.banner] : [.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        openHomeRequested = true
        completionHandler()
    }
}

enum OrbitDestination: String, CaseIterable, Identifiable, Hashable {
    case home, track, globe, radar, gridfinder
    case passes, skyglance, schedule, passdetail, groundtrack, tenday
    case orbit, orbithistory, illum, zones, ao7, mutual, transits, astronomy, skymap, conjunction, grids
    case radio, log, sstv, planning, tools, graphcalc, tinybasic, datafeeds, amsatstatus, nearby, oscarsim, oscarref, learn, references, exports, notes
    case sunmoon, celestial, eme, spacewx, muf, propagation
    case satellites, newlaunch, sites, calibrations, autoswitch, settings, help, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: String(localized: "nav.home")
        case .track: String(localized: "nav.track")
        case .globe: String(localized: "nav.globe")
        case .radar: String(localized: "nav.radar")
        case .gridfinder: String(localized: "nav.gridFinder")
        case .passes: String(localized: "nav.nextPasses")
        case .skyglance: String(localized: "nav.skyAtGlance")
        case .schedule: String(localized: "nav.dailySchedule")
        case .passdetail: String(localized: "nav.passDetail")
        case .groundtrack: String(localized: "nav.groundTrack")
        case .tenday: String(localized: "nav.passProgression")
        case .orbit: String(localized: "nav.orbitalAnalysis")
        case .orbithistory: String(localized: "nav.orbitalHistory")
        case .illum: String(localized: "nav.illumination")
        case .zones: String(localized: "nav.orbitalZones")
        case .ao7: String(localized: "nav.ao7Mode")
        case .mutual: String(localized: "nav.mutualWindows")
        case .transits: String(localized: "nav.sunMoonTransits")
        case .astronomy: String(localized: "nav.astronomy")
        case .skymap: String(localized: "nav.skyMap")
        case .conjunction: String(localized: "nav.conjunctions")
        case .grids: String(localized: "nav.workable")
        case .radio: String(localized: "nav.radio")
        case .log: String(localized: "nav.log")
        case .sstv: String(localized: "nav.sstvImages")
        case .planning: String(localized: "nav.planning")
        case .tools: String(localized: "nav.tools")
        case .graphcalc: String(localized: "nav.graphingCalc")
        case .tinybasic: String(localized: "nav.tinyBasic")
        case .datafeeds: String(localized: "nav.activationsQRZ")
        case .amsatstatus: String(localized: "nav.amsatStatus")
        case .nearby: String(localized: "nav.nearbyDX")
        case .oscarsim: String(localized: "nav.oscarLocatorSim")
        case .oscarref: String(localized: "nav.oscarLocatorReferenceOrbits")
        case .learn: String(localized: "nav.learn")
        case .references: String(localized: "nav.references")
        case .exports: String(localized: "nav.exports")
        case .notes: String(localized: "nav.notes")
        case .sunmoon: String(localized: "nav.sunMoon")
        case .celestial: String(localized: "nav.celestial")
        case .eme: String(localized: "nav.eme")
        case .spacewx: String(localized: "nav.spaceWeather")
        case .muf: String(localized: "nav.mufHFPropagation")
        case .propagation: String(localized: "nav.propagation")
        case .satellites: String(localized: "nav.satellites")
        case .newlaunch: String(localized: "nav.newLaunches")
        case .sites: String(localized: "nav.sites")
        case .calibrations: String(localized: "nav.calibrations")
        case .autoswitch: String(localized: "nav.autoSwitching")
        case .settings: String(localized: "nav.settings")
        case .help: String(localized: "nav.help")
        case .about: String(localized: "nav.about")
        }
    }

    /// Title for the navigation bar. The bar sits between the menu button and the
    /// satellite switcher, so a name too long for it gets a shorter form there; the
    /// menu keeps the full `title`.
    var navigationTitle: String {
        switch self {
        case .oscarref: String(localized: "nav.referenceOrbits")
        default: title
        }
    }

    var icon: String {
        switch self {
        case .home: "house"
        case .track: "scope"
        case .globe: "globe.americas"
        case .radar: "dot.radiowaves.left.and.right"
        case .gridfinder: "location.north.line.fill"
        case .passes: "clock.arrow.2.circlepath"
        case .skyglance: "sparkles"
        case .schedule: "calendar.badge.clock"
        case .passdetail: "chart.xyaxis.line"
        case .groundtrack: "map"
        case .tenday: "chart.line.uptrend.xyaxis"
        case .orbit: "circle.dashed.inset.filled"
        case .orbithistory: "clock.arrow.circlepath"
        case .illum: "sun.max"
        case .zones: "circle.grid.cross"
        case .ao7: "7.circle"
        case .mutual: "person.2.wave.2"
        case .transits: "sun.horizon"
        case .astronomy: "star"
        case .skymap: "sparkle.magnifyingglass"
        case .conjunction: "arrow.trianglehead.merge"
        case .grids: "square.grid.3x3"
        case .radio: "radio"
        case .log: "book.pages"
        case .sstv: "photo.on.rectangle.angled"
        case .planning: "calendar"
        case .tools: "wrench.and.screwdriver"
        case .graphcalc: "function"
        case .tinybasic: "terminal"
        case .datafeeds: "antenna.radiowaves.left.and.right"
        case .amsatstatus: "waveform.path.ecg"
        case .nearby: "dot.radiowaves.up.forward"
        case .oscarsim: "scope"
        case .oscarref: "calendar.badge.clock"
        case .learn: "book"
        case .references: "books.vertical"
        case .exports: "square.and.arrow.up"
        case .notes: "note.text"
        case .sunmoon: "sun.and.horizon"
        case .celestial: "moon.stars"
        case .eme: "moon"
        case .spacewx: "sun.max.trianglebadge.exclamationmark"
        case .muf: "wave.3.right"
        case .propagation: "point.3.connected.trianglepath.dotted"
        case .satellites: "list.bullet"
        case .newlaunch: "airplane.departure"
        case .sites: "mappin.and.ellipse"
        case .calibrations: "tuningfork"
        case .autoswitch: "arrow.triangle.swap"
        case .settings: "gearshape"
        case .help: "questionmark.circle"
        case .about: "info.circle"
        }
    }

    /// Screens that don't act on the active satellite shouldn't show the global
    /// satellite switcher in their toolbar.
    var usesSelectedSatellite: Bool {
        switch self {
        case .radar, .gridfinder, .schedule, .sunmoon, .spacewx, .muf, .propagation, .tools, .graphcalc, .tinybasic,
             .datafeeds, .nearby, .learn, .references, .newlaunch, .sites, .astronomy, .eme, .log, .sstv,
             .satellites, .calibrations, .autoswitch, .settings, .about, .notes, .help, .ao7:
            return false
        default:
            return true
        }
    }

    var implemented: Bool {
        switch self {
        case .home, .track, .globe, .radar, .gridfinder, .passes, .skyglance, .schedule, .passdetail, .groundtrack, .tenday,
             .orbit, .orbithistory, .illum, .zones, .ao7, .mutual, .transits, .astronomy,
             .skymap, .conjunction, .grids,
             .radio, .log, .sstv, .planning, .tools, .graphcalc, .tinybasic, .datafeeds, .amsatstatus, .nearby, .oscarsim, .oscarref, .learn, .references, .exports, .sunmoon, .celestial, .eme, .spacewx, .muf, .propagation,
             .satellites, .newlaunch, .sites, .calibrations, .autoswitch, .settings, .about, .notes, .help:
            true
        default:
            false
        }
    }
}

private struct NavGroup: Identifiable {
    let id: String
    let title: String
    let items: [OrbitDestination]
}

private let navGroups: [NavGroup] = [
    NavGroup(id: "live", title: String(localized: "navGroup.live"), items: [.home, .globe, .radar, .gridfinder]),
    NavGroup(id: "passes", title: String(localized: "navGroup.passes"), items: [.passes, .skyglance, .schedule, .groundtrack, .tenday]),
    NavGroup(id: "analysis", title: String(localized: "navGroup.analysis"), items: [.orbit, .orbithistory, .illum, .zones, .ao7, .mutual, .transits, .astronomy, .skymap, .conjunction, .grids]),
    NavGroup(id: "operating", title: String(localized: "navGroup.operatingTools"), items: [.radio, .log, .sstv, .planning, .tools, .graphcalc, .tinybasic, .datafeeds, .amsatstatus, .nearby, .oscarsim, .oscarref, .learn, .references, .exports, .notes]),
    NavGroup(id: "sky", title: String(localized: "navGroup.skySpace"), items: [.sunmoon, .celestial, .eme, .spacewx, .muf, .propagation]),
    NavGroup(id: "catalog", title: String(localized: "navGroup.catalogConfiguration"), items: [.satellites, .newlaunch, .sites, .calibrations, .autoswitch, .settings, .help, .about])
]

/// Reports whether any receive/transmit session that shouldn't be interrupted by
/// auto-lock is running: FT4, SSTV listening, packet, CW decoding or a pass recording.
/// A separate leaf view so only it re-renders when the engines publish.
private struct SessionActivityProbe: View {
    @EnvironmentObject private var ft4: FT4Engine
    @EnvironmentObject private var sstv: SSTVDecoder
    @EnvironmentObject private var packet: PacketEngine
    @EnvironmentObject private var cw: CWDecoder
    @EnvironmentObject private var recorder: PassRecorder
    @Binding var running: Bool

    private var anyRunning: Bool {
        ft4.isRunning || sstv.isListening || packet.isRunning || cw.isRunning || recorder.isRecording
    }

    var body: some View {
        Color.clear
            .onChange(of: anyRunning, initial: true) { _, now in if running != now { running = now } }
    }
}

struct RootView: View {
    @EnvironmentObject private var store: OrbitStore
    @EnvironmentObject private var notifications: NotificationRouter
    @EnvironmentObject private var rig: RigController
    @EnvironmentObject private var rotator: RotatorController
    // Whether a receive/transmit session runs (reported by SessionActivityProbe, which
    // observes the engines so their 10 Hz meter updates don't re-render the whole app).
    @State private var sessionRunning = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @StateObject private var autoLocation = LocationProvider()
    // App Store screenshot automation: `-odScreen <rawValue>` (parsed into UserDefaults by
    // iOS) opens straight to that screen on launch, so a simctl script can capture each one.
    // No-op in normal use.
    static var launchScreen: OrbitDestination? {
        UserDefaults.standard.string(forKey: "odScreen").flatMap(OrbitDestination.init(rawValue:))
    }
    @State private var selection: OrbitDestination? = RootView.launchScreen ?? .home
    // The last non-nil selection. NavigationSplitView can briefly hand the detail
    // a nil selection while a heavy screen re-renders; falling back to `.home`
    // there made the detail flash the Home screen. Falling back to the last real
    // selection keeps the current screen on-screen through that transient.
    @State private var lastSelection: OrbitDestination = .home
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    // When on, the device won't auto-lock while the Home screen is showing, so an
    // operator can leave it up as a live "shack clock" during a pass. iOS resets
    // the idle timer whenever the app backgrounds, so it's re-applied on foreground.
    @AppStorage("orbitdeck.keepScreenAwakeHome") private var keepScreenAwakeHome = false
    // Throttle how often a current-location fix is written into the observer, so
    // the live screens (which recompute against the observer) update at most once
    // per second rather than on every high-rate GPS fix.
    @State private var lastLocationApply = Date.distantPast
    @AppStorage("orbitdeck.readiness.firstRunShown") private var readinessShown = false
    @State private var showReadiness = false

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: $selection) {
                ForEach(navGroups) { group in
                    Section(group.title) {
                        ForEach(group.items) { destination in
                            menuRow(destination)
                        }
                    }
                }
                Section {
                    Text(refreshHelp).font(.caption).foregroundStyle(ODTheme.muted)
                } header: {
                    Text("UPDATING ELEMENTS")
                }
            }
            .navigationTitle("OrbitDeck")
            // On iPhone the menu is the root of the collapsed stack. Once a screen is
            // pushed over it, hide it so no part of it peeks out from under the
            // destination's edge (or stays reachable to VoiceOver) after the transition.
            .opacity(menuCovered ? 0 : 1)
            .accessibilityHidden(menuCovered)
            .animation(.easeInOut(duration: 0.25), value: menuCovered)
            .toolbar {
                if horizontalSizeClass == .compact {
                    ToolbarItem(placement: .topBarLeading) {
                        // Return to the screen the menu was opened from.
                        Button { selection = lastSelection } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("Close menu")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if store.isRefreshingGP {
                        ProgressView()
                    } else {
                        Button {
                            Task { await store.refreshGP() }
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        .accessibilityLabel("Update orbital elements")
                    }
                }
            }
        } detail: {
            // Resolve a nil selection to the last real screen rather than Home, so
            // a transient nil during a heavy re-render doesn't flash the Home view.
            let shown = selection ?? lastSelection
            // The detail column gets its OWN NavigationStack. Without it, a screen that
            // uses a NavigationLink (e.g. Log → FT4 traffic) pushes onto the split view's
            // shared detail stack, and that push lingers when you change the sidebar
            // selection — the detail freezes on the old screen while the menu highlight
            // moves, needing an app restart. Keying the stack by `shown` gives each screen
            // a fresh stack, so switching screens always discards any in-screen push.
            NavigationStack {
                destinationView(shown)
                    // Cap reading-oriented screens at a comfortable width and center
                    // them so cards/text don't stretch across a wide iPad detail pane.
                    // Full-bleed visual screens (globe, radar, ground-track map) keep
                    // the whole width. On iPhone the cap never bites (screen < 700).
                    .frame(maxWidth: isFullBleed(shown) ? .infinity : 720)
                    .frame(maxWidth: .infinity)
                    .scrollContentBackground(.hidden)
                    .background(ODTheme.background.ignoresSafeArea())
                    // Show the app name on the landing page; other screens keep their
                    // own function title.
                    .navigationTitle(shown == .home ? "OrbitDeck" : shown.navigationTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    // On iPhone the split view collapses to a stack; hide the default
                    // "‹ OrbitDeck" back chevron (which reads as "go back", not "open
                    // the menu") and offer an explicit hamburger instead.
                    .navigationBarBackButtonHidden(horizontalSizeClass == .compact)
                    .toolbar {
                        if horizontalSizeClass == .compact {
                            ToolbarItem(placement: .topBarLeading) {
                                Button { selection = nil } label: {
                                    Image(systemName: "line.3.horizontal")
                                }
                                .accessibilityLabel("Menu")
                            }
                        }
                        if shown.usesSelectedSatellite {
                            ToolbarItem(placement: .topBarTrailing) {
                                SatelliteSwitcherButton()
                            }
                        }
                    }
            }
            .id(shown)
        }
        .navigationSplitViewStyle(.balanced)
        .tint(ODTheme.accent)
        // On returning to the foreground, refresh space weather if stale and the
        // catalogs on their weekly cadence.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task {
                    await store.refreshSpaceWeatherIfNeeded()
                    await store.refreshCatalogsIfNeeded()
                }
                updateLocationFollow()
                // Re-establish any radio/rotator link that dropped while the app was
                // backgrounded or suspended (iOS reclaims BLE + UDP sockets). No-op unless
                // the operator had a connection up. Audio decoders recover on their own via
                // the AVAudioSession interruption handler in USBAudioSource.
                rig.resumeIfNeeded()
                rotator.resumeIfNeeded()
            } else {
                // Release the GPS while backgrounded; it resumes on foreground.
                autoLocation.stopFollowing()
            }
            applyIdleTimer(active: phase == .active)
        }
        // Follow the device when the operator has chosen "always use current
        // location": continuously track the device while the mode is on and write
        // each fix into the primary observer site, so every live screen recomputes
        // against the operator's real position as they move. On the Home screen the
        // follow runs at full navigation precision so the grid-line/corner readout
        // updates as continuously as the hardware allows.
        .task { updateLocationFollow(); applyIdleTimer(active: scenePhase == .active) }
        .onChange(of: store.locationMode) { _, _ in updateLocationFollow() }
        .onChange(of: selection) { _, newValue in
            if let newValue { lastSelection = newValue }
            updateLocationFollow(); applyIdleTimer(active: scenePhase == .active)
        }
        .onChange(of: keepScreenAwakeHome) { _, _ in applyIdleTimer(active: scenePhase == .active) }
        .background(SessionActivityProbe(running: $sessionRunning))
        .onChange(of: sessionRunning) { _, _ in applyIdleTimer(active: scenePhase == .active) }
        .onChange(of: notifications.openHomeRequested) { _, requested in
            if requested { selection = .home; notifications.openHomeRequested = false }
        }
        .onChange(of: notifications.openDestination) { _, destination in
            if let destination { selection = destination; notifications.openDestination = nil }
        }
        // A tapped Live Activity (orbitdeck://satellite/<NORAD ID>); other URLs are ignored.
        .onOpenURL { url in openSatelliteLink(url) }
        // A new rigctld/rotctld client asks for approval from any screen.
        .hamlibClientApprovalAlert()
        // Station readiness checklist, once on first run (not during screenshot automation).
        // Upgrading users (existing preferences) skip it; it stays in Settings and Help.
        .onAppear {
            if !readinessShown && OrbitStore.hadPreferencesAtLaunch {
                readinessShown = true
            } else if !readinessShown && RootView.launchScreen == nil && !UserDefaults.standard.bool(forKey: "odDemo") {
                readinessShown = true
                showReadiness = true
            }
        }
        .sheet(isPresented: $showReadiness) {
            NavigationStack {
                StationReadinessView(firstRun: true)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showReadiness = false } } }
            }
        }
        .onChange(of: autoLocation.location) { _, location in
            guard store.locationMode == .currentLocation, let location else { return }
            // Coalesce high-rate fixes to ~1 Hz so downstream live screens don't
            // re-render faster than once per second.
            let now = Date()
            guard now.timeIntervalSince(lastLocationApply) >= 1 else { return }
            lastLocationApply = now
            store.applyCurrentLocation(latitude: location.coordinate.latitude,
                                       longitude: location.coordinate.longitude,
                                       altitudeMeters: location.altitude)
        }
        .alert("OrbitDeck", isPresented: Binding(
            get: { store.lastError != nil },
            set: { if !$0 { store.clearError() } }
        )) {
            Button("Confirm alert", role: .cancel) { store.clearError() }
        } message: {
            Text(store.lastError ?? "")
        }
    }

    /// Follow the device at coarse (battery-friendly, ~50 m) precision. High-rate
    /// precise fixes are reserved for the Grid Finder (its own provider); a coarse
    /// shared follow keeps the observer current without re-rendering the app faster
    /// than the ~1 Hz throttle below allows.
    private func updateLocationFollow() {
        guard store.locationMode == .currentLocation else { autoLocation.stopFollowing(); return }
        autoLocation.setPrecise(false)
        autoLocation.startFollowing()
    }

    /// Keep the display awake while the app is foreground-active and either a
    /// receive/transmit session is running (on any screen), or the operator opted in
    /// and Home is the current selection. Otherwise the idle timer is released so the
    /// app auto-locks normally — including as soon as the last session stops.
    private func applyIdleTimer(active: Bool) {
        UIApplication.shared.isIdleTimerDisabled =
            active && (sessionRunning || (keepScreenAwakeHome && (selection ?? .home) == .home))
    }

    /// Select the satellite a Live Activity link names and show it on Home, which
    /// tracks the selected satellite. Malformed links, and IDs not in the loaded
    /// catalog, are ignored; before the catalog has loaded the ID is taken as is
    /// (loading falls back to another satellite if it isn't cataloged).
    private func openSatelliteLink(_ url: URL) {
        guard let norad = OrbitDeckPassAttributes.norad(from: url) else { return }
        guard store.satellites.isEmpty || store.satellites.contains(where: { $0.id == norad }) else { return }
        if store.preferences.selectedNorad != norad { store.select(norad) }
        selection = .home
    }

    /// On iPhone, a screen is pushed over the menu (the menu isn't on-screen).
    private var menuCovered: Bool {
        horizontalSizeClass == .compact && selection != nil
    }

    /// One menu row. Selection is left to the List (a Button inside a selectable
    /// List fights its tap handling); VoiceOver still hears a button named by the
    /// row's text, with the icon decorative. The current screen is tinted and marked
    /// selected — on iPhone the list selection is nil while the menu is open, so it
    /// falls back to the last screen shown.
    private func menuRow(_ destination: OrbitDestination) -> some View {
        let isCurrent = (selection ?? lastSelection) == destination
        return Label {
            Text(destination.title)
                .fontWeight(isCurrent ? .semibold : .regular)
                .foregroundStyle(isCurrent ? ODTheme.accent : .primary)
        } icon: {
            Image(systemName: destination.icon)
                .foregroundStyle(ODTheme.accent)
                .accessibilityHidden(true)
        }
        .font(.body)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(destination.title)
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
        .tag(destination)
    }

    /// Explains the toolbar refresh button in the menu.
    private var refreshHelp: String {
        let base = String(localized: "The ↻ button (top of this menu) downloads the latest orbital element sets (GP/TLE) for the whole catalog from your configured source.")
        if let updated = store.lastGPRefresh {
            return base + " " + String(localized: "Last updated \(updated.formatted(date: .abbreviated, time: .shortened)).")
        }
        return base + " " + String(localized: "Not updated yet this session.")
    }

    /// Visual/full-bleed screens that should use the entire detail width rather
    /// than the centered reading column.
    private func isFullBleed(_ destination: OrbitDestination) -> Bool {
        switch destination {
        case .globe, .radar, .groundtrack: return true
        default: return false
        }
    }

    @ViewBuilder
    private func destinationView(_ destination: OrbitDestination) -> some View {
        switch destination {
        case .home: HomeView()
        case .track: TrackView()
        case .globe: GlobeView()
        case .radar: SkyRadarView()
        case .gridfinder: GridFinderView()
        case .passes: PassesView()
        case .skyglance: SkyGlanceView()
        case .schedule: ScheduleView()
        case .passdetail: PassDetailView()
        case .groundtrack: GroundTrackView()
        case .tenday: TenDayView()
        case .orbit: OrbitalAnalysisView()
        case .orbithistory: OrbitalHistoryView()
        case .illum: IlluminationView()
        case .zones: OrbitalZonesView()
        case .ao7: AO7View()
        case .mutual: MutualView()
        case .transits: TransitsView()
        case .astronomy: AstronomyView()
        case .skymap: SkyMapView()
        case .conjunction: ConjunctionView()
        case .grids: WorkableView()
        case .calibrations: CalibrationsView()
        case .autoswitch: AutoSwitchView()
        case .radio: RadioView()
        case .log: LogScreen()
        case .sstv: SSTVGalleryScreen()
        case .planning: PlanningView()
        case .tools: DeepToolsView()
        case .graphcalc: GraphCalcView()
        case .tinybasic: DeepTinyBasicView()
        case .datafeeds: DataFeedsView()
        case .amsatstatus: AmsatStatusInteractiveView()
        case .nearby: NearbyDXView()
        case .oscarsim: OscarLocatorView()
        case .oscarref: OscarReferenceOrbitsView()
        case .learn: DeepLearnView()
        case .references: ReferencesView()
        case .exports: ExportsView()
        case .notes: NotesView()
        case .sunmoon: SunMoonView()
        case .celestial: CelestialView()
        case .eme: EMEView()
        case .spacewx: SpaceWeatherView()
        case .muf: MUFView()
        case .propagation: PropagationView()
        case .satellites: SatellitesView()
        case .newlaunch: NewLaunchesView()
        case .sites: SitesView()
        case .settings: SettingsView()
        case .help: HelpView()
        case .about: AboutView()
        default: FeaturePlaceholderView(destination: destination)
        }
    }
}

struct FeaturePlaceholderView: View {
    let destination: OrbitDestination

    var body: some View {
        ContentUnavailableView {
            Label(destination.title, systemImage: destination.icon)
        } description: {
            Text("This screen is registered in the navigation model, but its implementation is not part of the current build yet.")
        } actions: {
            Text("Core tracking, passes, orbital analysis/history/zones, transits, astronomy, AO-7, mutual windows, sky/celestial tools, conjunction awareness, workable grids, planning, EME, radio, catalog, and settings are functional in this build.")
                .font(.caption)
                .foregroundStyle(ODTheme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
        }
    }
}

import SwiftUI
import CoreLocation

private struct FleetPass: Identifiable, Sendable {
    let id: UInt
    let name: String
    let pass: PredictedPass
}

/// A reference-type memo for the Home sky-track arc, held in `@State` so it
/// persists across renders. Mutating its fields does not invalidate the view
/// (that's intentional — the live TimelineView already re-renders each second),
/// so it's a safe render-time cache that avoids recomputing the arc every tick.
private final class TrackArcCache {
    var key = ""
    var arc: [SkyPoint] = []
    var pass: PredictedPass?
}

/// While automatic satellite switching is on, shows its status with a one-tap off
/// switch (SatPC32's A+/A- button). Hidden when the feature is off.
private struct AutoSwitchBanner: View {
    @EnvironmentObject private var auto: AutoSwitchController
    @EnvironmentObject private var store: OrbitStore

    var body: some View {
        if auto.settings.enabled {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "arrow.triangle.swap").foregroundStyle(ODTheme.good)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("AUTO").font(.caption.weight(.bold)).foregroundStyle(ODTheme.good)
                        Text(auto.status).font(.caption).foregroundStyle(ODTheme.muted)
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                    // Re-render each 30 s so "in N min" stays current.
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(nextLine(now: context.date))
                            .font(.caption2).foregroundStyle(ODTheme.muted)
                            .lineLimit(2).minimumScaleFactor(0.85)
                    }
                }
                Spacer()
                Button(String(localized: "Turn off")) { auto.settings.enabled = false }
                    .font(.caption)
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal)
            .accessibilityElement(children: .combine)
        }
    }

    private func name(_ norad: UInt) -> String { store.satellites.first { $0.id == norad }?.name ?? "NORAD \(norad)" }

    /// "Next: AO-91 at 14:05 UTC (in 12 min) when it reaches 10°" — worded from the
    /// rule that will fire, using the elevations actually configured.
    private func nextLine(now: Date) -> String {
        guard let next = auto.nextSwitch, next.date > now else {
            let switchIn = ODFormat.angle(auto.threshold(for: store), decimals: 0)
            return auto.settings.priorities.isEmpty
                ? String(localized: "Add priority satellites in Auto Switching.")
                : String(localized: "No switch in the next \(Int(AutoSwitchController.lookAheadHours)) h. Switches in at \(switchIn).")
        }
        let minutes = max(1, Int((next.date.timeIntervalSince(now) / 60).rounded()))
        let remaining = minutes < 90
            ? String(localized: "\(minutes) min")
            : String(format: String(localized: "%.1f h"), Double(minutes) / 60)
        let when = String(localized: "\(ODFormat.primaryClock(next.date)) (in \(remaining))")
        let target = name(next.norad)
        switch next.reason {
        case .reachedMinimum:
            return String(localized: "Next: \(target) at \(when), when it reaches \(ODFormat.angle(auto.threshold(for: store), decimals: 0)).")
        case .preempted(let from):
            return String(localized: "Next: \(target) at \(when), taking over from \(name(from)) \(auto.settings.takeOverPhrase).")
        case .fellBack(let from):
            return String(localized: "Next: \(target) at \(when), when \(name(from)) sets.")
        }
    }
}

/// KlaTrack-style elevation timeline of the favorites' passes, from 30 minutes ago
/// to a selectable span ahead. Its own view (not inline in HomeView) so the Home
/// screen's frequent redraws, like compass heading updates, don't redraw it; it
/// refreshes on a 30 s clock instead. Tap a peak to select that satellite.
private struct FavoritePassTimelineCard: View {
    @EnvironmentObject private var store: OrbitStore
    @AppStorage("homeTimelineHours") private var hours = 6
    @AppStorage("homeTimelineEclipse") private var eclipseShading = false
    @State private var passes: [TimelinePass] = []
    @State private var loading = false

    private static let lookBack: TimeInterval = 1800
    private static let slot: TimeInterval = 1800

    var body: some View {
        SectionCard(String(localized: "Pass timeline")) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                let now = context.date
                PassTimelineChart(
                    passes: passes,
                    start: now.addingTimeInterval(-Self.lookBack),
                    end: now.addingTimeInterval(Double(hours) * 3600),
                    now: now,
                    minElevation: store.preferences.minElevation,
                    eclipseShading: eclipseShading,
                    highlighted: store.selectedSatellite?.id,
                    palette: store.satellitePalette,
                    onSelect: { store.select($0) }
                )
                .overlay {
                    if passes.isEmpty {
                        Text(loading ? String(localized: "Computing…") : String(localized: "No favorite passes in the next \(hours) h."))
                            .font(.caption).foregroundStyle(ODTheme.muted)
                    }
                }
                // Reload on a 30-minute slot so the precomputed window always
                // covers what's on screen, and whenever the inputs change.
                .task(id: loadKey(now)) { await load(around: now) }
            }
            HStack {
                Picker("Span", selection: $hours) {
                    Text(String(localized: "\(3) h")).tag(3)
                    Text(String(localized: "\(6) h")).tag(6)
                    Text(String(localized: "\(12) h")).tag(12)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
                Spacer()
                Button {
                    eclipseShading.toggle()
                } label: {
            Label(eclipseShading ? String(localized: "Eclipse") : String(localized: "Colors"),
                          systemImage: eclipseShading ? "sun.max.fill" : "paintpalette")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .tint(eclipseShading ? ODTheme.warn : ODTheme.muted)
                .accessibilityHint("Switch between per-satellite colors and sunlit/eclipse shading")
            }
            Text(LocalizedStringKey(eclipseShading ? "Gold: sunlit · gray: in eclipse. Tap a pass to select it."
                                : "Elevation of each favorite's passes over time. Tap a pass to select it."))
                .font(.caption2).foregroundStyle(ODTheme.muted)
        }
    }

    private var favorites: [SatelliteRecord] {
        store.satellites.filter { store.preferences.favorites.contains($0.id) }.sorted { $0.id < $1.id }
    }

    private func loadKey(_ now: Date) -> String {
        let ids = favorites.map { String($0.id) }.joined(separator: ",")
        let slot = Int(now.timeIntervalSince1970 / Self.slot)
        return "\(ids)-\(store.preferences.observer.stableKey)-\(hours)-\(slot)"
    }

    @MainActor
    private func load(around now: Date) async {
        let sats = favorites
        guard !sats.isEmpty else { passes = []; return }
        let observer = store.preferences.observer
        // Cover from the look-back edge to the end of the span one slot from now.
        let start = now.addingTimeInterval(-Self.lookBack)
        let end = now.addingTimeInterval(Double(hours) * 3600 + Self.slot)
        loading = true
        let result = await Task.detached(priority: .utility) {
            PassTimeline.load(sats, observer: observer, from: start, to: end)
        }.value
        // Publish regardless of cancellation (same reasoning as loadFleet): the
        // detached work ran to completion, and last-writer-wins is fine here.
        loading = false
        passes = result
    }
}

struct HomeView: View {
    @EnvironmentObject private var store: OrbitStore
    @EnvironmentObject private var rig: RigController
    @Environment(\.scenePhase) private var scenePhase
    @State private var nextPass: PredictedPass?
    @State private var passError: String?
    @State private var fleetPasses: [FleetPass] = []
    @State private var fleetLoading = false
    // Bumped by refreshExpiredPasses() to restart the pass tasks once a shown
    // pass has ended (see passTaskKey / fleetKey).
    @State private var passRefreshEpoch = 0
    @State private var fleetRefreshEpoch = 0
    // The sky-track arc and its pass are memoized inline by the live TimelineView
    // (see resolveTrack) rather than loaded via a `.task`. On this device a `.task`
    // can be canceled by the split-view navigation transition, which left the arc
    // empty (the satellite dot still drew, from the inline look, but the polar path
    // did not). Computing it in the reliably-firing TimelineView fixes that.
    @State private var arcCache = TrackArcCache()
    @StateObject private var location = LocationProvider()
    // Persist the sky-plot orientation choice (north-up vs compass-up) until the
    // operator changes it.
    @AppStorage("homeCompassUp") private var compassUp = false
    // A fixed schedule anchor so frequent re-renders (e.g. compass heading updates)
    // don't re-anchor the periodic TimelineView to "now" and fire it faster than
    // once per second.
    @State private var clockAnchor = Date()
    @State private var selectedTransponderID: String?
    // Offset (Hz) from the transponder center for the passband tuning slider on a
    // linear bird; 0 = center (the default). Reset whenever the satellite or
    // transponder changes.
    @State private var passbandOffsetHz: Double = 0
    // Whether the unobtrusive per-satellite calibration sliders are expanded.
    @State private var showCalibration = false

    var body: some View {
        ScrollView {
            ScrollViewReader { proxy in
            VStack(spacing: 14) {
                SelectedSatelliteHeader()
                AutoSwitchBanner()

                if let satellite = store.selectedSatellite {
                    liveTrack(satellite)
                    // Inset the cards from the screen edges (like the live readouts above)
                    // so trailing controls — switches, menus, buttons — sit clear of the
                    // vertical scroll indicator. `Group` applies the padding to each card.
                    Group {
                        transponderCard(satellite)
                        HomeRigControlCard(satellite: satellite,
                                           selectedTransponderID: selectedTransponder(satellite)?.id,
                                           passbandOffsetHz: $passbandOffsetHz,
                                           selectTransponder: { selectedTransponderID = $0 })
                        HomeRotatorCard(satellite: satellite)
                        HomeQuickLogCard(satellite: satellite)
                        HomeRemoteAudioCard(satellite: satellite)
                        HomeRecordingCard(satellite: satellite)
                        HomeSSTVCard(satellite: satellite).id("odHome.sstv")
                        HomeFT4Card(satellite: satellite).id("odHome.ft4")
                        HomeCWCard(satellite: satellite).id("odHome.cw")
                        HomePacketCard(satellite: satellite).id("odHome.packet")
                        HomeAmsatQuickReport(satellite: satellite)
                    }
                    .padding(.horizontal)
                }

                Group { fleetDashboard }
                    .padding(.horizontal)

                if let satellite = store.selectedSatellite {
                    Group {
                        SectionCard(String(localized: "Station")) {
                            MetricRow("Name", store.preferences.observer.name == OrbitStore.currentLocationName ? String(localized: "Current location") : store.preferences.observer.name)
                            MetricRow(
                                "Coordinates",
                                String(
                                    format: "%.5f°, %.5f°",
                                    store.preferences.observer.latitude,
                                    store.preferences.observer.longitude
                                )
                            )
                            MetricRow("Grid", store.operatorGrid6)
                            let vucc = store.operatorVuccGrids
                            if vucc.count > 1 {
                                MetricRow(
                                    vucc.count >= 4 ? "On grid corner — VUCC grids" : "On grid line — VUCC grids",
                                    vucc.joined(separator: ", "),
                                    valueColor: ODTheme.good
                                )
                            }
                            // In current-location mode, annotate with the reverse-geocoded
                            // DXCC entity and administrative subdivisions.
                            CurrentLocationEntityInfo { info in
                                MetricRow("DXCC", info.dxccLabel ?? "—", valueColor: ODTheme.good)
                                if let primary = info.primarySubdivision {
                                    MetricRow("Primary subdivision", primary)
                                }
                                if let secondary = info.secondarySubdivision {
                                    MetricRow("Secondary subdivision", secondary)
                                }
                            }
                            MetricRow("Altitude", ODFormat.units(String(format: "%.0f m", store.preferences.observer.altitudeMeters)))
                            MetricRow("Minimum elevation", ODFormat.angle(store.preferences.minElevation))
                        }

                        SectionCard(String(localized: "Next qualifying pass")) {
                            if let pass = nextPass {
                                MetricRow("AOS", ODFormat.utc.string(from: pass.aos), valueColor: ODTheme.good)
                                MetricRow("TCA", ODFormat.utc.string(from: pass.tca))
                                MetricRow("LOS", ODFormat.utc.string(from: pass.los), valueColor: ODTheme.warning)
                                MetricRow("Maximum elevation", ODFormat.angle(pass.maxElevation, decimals: 1))
                                MetricRow(
                                    String(localized: "AOS → LOS"),
                                    "\(ODFormat.compass(pass.aosAzimuth)) \(ODFormat.angle(pass.aosAzimuth, decimals: 0)) → \(ODFormat.compass(pass.losAzimuth)) \(ODFormat.angle(pass.losAzimuth, decimals: 0))"
                                )
                                if pass.aos > Date() {
                                    HStack {
                                        Spacer()
                                        PassAlarmButton(satellite: satellite, pass: pass,
                                                        observer: store.preferences.observer,
                                                        leadMinutes: store.preferences.passAlarmLeadMinutes ?? 10)
                                    }
                                }
                            } else if let passError {
                                Text(passError)
                                    .foregroundStyle(ODTheme.warning)
                            } else {
                                ProgressView()
                            }
                        }

                        SectionCard(String(localized: "Elements")) {
                            MetricRow("NORAD", "\(satellite.id)")
                            MetricRow("International", satellite.internationalDesignator.isEmpty ? "—" : satellite.internationalDesignator)
                            MetricRow("Epoch", ODFormat.utc.string(from: satellite.epoch))
                            MetricRow("Period", String(format: String(localized: "%.2f min"), satellite.periodMinutes))
                            MetricRow("Inclination", ODFormat.angle(satellite.inclinationDeg, decimals: 3))
                            MetricRow("Perigee", ODFormat.units(String(format: "%.0f km", satellite.perigeeKm)))
                            MetricRow("Apogee", ODFormat.units(String(format: "%.0f km", satellite.apogeeKm)))
                        }
                    }
                    .padding(.horizontal)
                } else {
                    LoadingOrError(
                        isLoading: store.isRefreshingGP,
                        error: store.lastError,
                        emptyText: String(localized: "No satellite catalog")
                    )
                }
            }
            .padding(.bottom, 24)
            #if DEBUG
            // Website screenshot automation: `-odHomeScroll <sstv|ft4|cw|packet>` scrolls
            // Home to that card once it has loaded. No-op in normal use.
            .task {
                guard let card = UserDefaults.standard.string(forKey: "odHomeScroll") else { return }
                try? await Task.sleep(for: .seconds(4))
                proxy.scrollTo("odHome.\(card)", anchor: .top)
            }
            #endif
            }
        }
        .task { await store.refreshSpaceWeatherIfNeeded() }
        .task(id: passTaskKey) {
            await loadNextPass()
        }
        .task(id: fleetKey) {
            await loadFleet()
        }
        // Expiry clock: the pass keys above only change with satellite/observer/
        // mask, so a long foreground session would keep showing passes that have
        // ended. A TimelineView (not a sleeping `.task`, which navigation can cancel
        // for good) checks periodically and bumps the keys' refresh epochs.
        .background {
            TimelineView(.periodic(from: clockAnchor, by: 15)) { context in
                Color.clear.onChange(of: context.date) { _, now in refreshExpiredPasses(at: now) }
            }
        }
        .onAppear { if compassUp { location.startHeading() } }
        .onDisappear { location.stopHeading() }
        .onChange(of: store.preferences.selectedNorad) { _, _ in
            selectedTransponderID = nil
            passbandOffsetHz = 0
        }
        .onChange(of: selectedTransponderID) { _, _ in passbandOffsetHz = 0 }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if compassUp { location.startHeading() }
                Task {
                    await loadFleet() // Recalculate upcoming passes for favorites
                }
                refreshExpiredPasses(at: .now)
            } else if phase == .background {
                location.stopHeading()
            }
        }
    }

    @ViewBuilder
    private var fleetDashboard: some View {
        let favorites = store.satellites.filter { store.preferences.favorites.contains($0.id) }
        if !favorites.isEmpty {
            if let wx = store.spaceWeather {
                        SectionCard(String(localized: "Space weather")) {
                    MetricRow("Solar flux (SFI)", wx.flux.map { String(format: "%.0f · %@", $0, localizedWeatherLabel(wx.fluxLabel)) } ?? "—")
                    MetricRow("Planetary Kp", wx.kp.map { String(format: "%.1f · %@", $0, localizedWeatherLabel(wx.kpLabel)) } ?? "—")
                }
            }
            TimelineView(.periodic(from: clockAnchor, by: 5)) { context in
                let overhead = overheadNow(favorites: favorites, at: context.date)
                SectionCard(String(format: String(localized: "Overhead now (%lld)"), Int64(overhead.count))) {
                    if overhead.isEmpty {
                        Text("No favorites above the horizon right now.")
                            .font(.caption).foregroundStyle(ODTheme.muted)
                    } else {
                        ForEach(overhead, id: \.0.id) { entry in
                            Button { store.select(entry.0.id) } label: {
                                HStack {
                                    Text(entry.0.name)
                                        .foregroundStyle(entry.0.id == store.selectedSatellite?.id ? ODTheme.accent : .primary)
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 2) {
                                            Text(String(format: String(localized: "el %@ · %@"), ODFormat.angle(entry.1.elevation), ODFormat.compass(entry.1.azimuth)))
                                            .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.muted)
                                        if let los = entry.2 {
                                            Text(String(format: String(localized: "LOS in %@"), ODFormat.duration(max(0, los.timeIntervalSinceNow))))
                                                .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.good)
                                        }
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
                SectionCard(String(localized: "Upcoming favorite passes")) {
                let upcoming = fleetPasses.filter { $0.pass.aos > Date() }

                if upcoming.isEmpty {
                    Text(fleetLoading ? String(localized: "Computing…") : String(localized: "No upcoming favorite passes above \(ODFormat.angle(store.preferences.minElevation))."))
                        .font(.caption).foregroundStyle(ODTheme.muted)
                } else {
                    ForEach(upcoming.prefix(12)) { fleet in
                        HStack(spacing: 8) {
                            Button { store.select(fleet.id) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(fleet.name)
                                            .foregroundStyle(fleet.id == store.selectedSatellite?.id ? ODTheme.accent : .primary)
                                        Text([String(localized: "AOS \(ODFormat.utcShort.string(from: fleet.pass.aos))"), ODFormat.secondaryClock(fleet.pass.aos)].filter { !$0.isEmpty }.joined(separator: " · "))
                                            .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.muted)
                                            .lineLimit(1).minimumScaleFactor(0.7)
                                    }
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 2) {
                                        Text(String(format: String(localized: "in %@"), ODFormat.duration(max(0, fleet.pass.aos.timeIntervalSinceNow))))
                                            .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.good)
                                        Text(String(format: String(localized: "max %@"), ODFormat.angle(fleet.pass.maxElevation)))
                                            .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.muted)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.primary)

                            if fleet.pass.aos > Date(), let satellite = store.satellites.first(where: { $0.id == fleet.id }) {
                                PassAlarmButton(satellite: satellite, pass: fleet.pass,
                                                observer: store.preferences.observer,
                                                leadMinutes: store.preferences.passAlarmLeadMinutes ?? 10)
                            } else {
                                PassAlarmUnavailable()   // keep rows aligned
                            }
                        }
                    }
                }
            }
            FavoritePassTimelineCard()
        }
    }

    /// Favorites currently above the horizon, with the LOS of the in-progress pass
    /// when known. The LOS comes from the already-computed `fleetPasses` rather than
    /// a fresh pass search: that keeps SGP4 work off this 5 s main-thread timeline,
    /// and a pass that peaks below the minimum elevation (absent from `fleetPasses`)
    /// still lists the satellite, just without an LOS, instead of showing the next
    /// qualifying pass's LOS or dropping the row.
    private func overheadNow(favorites: [SatelliteRecord], at date: Date) -> [(SatelliteRecord, LiveLook, Date?)] {
        let observer = store.preferences.observer
        return favorites.compactMap { (sat) -> (SatelliteRecord, LiveLook, Date?)? in
            guard let look = try? OrbitPredictor.look(sat, observer: observer, at: date),
                  look.elevation >= 0 else { return nil }
            let los = fleetPasses.first { $0.id == sat.id && $0.pass.aos <= date && $0.pass.los > date }?.pass.los
            return (sat, look, los)
        }
        .sorted { $0.1.elevation > $1.1.elevation }
    }

    private func localizedWeatherLabel(_ label: String) -> String {
        switch label.lowercased() {
        case "quiet": return String(localized: "quiet")
        case "moderate": return String(localized: "moderate")
        case "unsettled": return String(localized: "unsettled")
        case "minor storm": return String(localized: "minor storm")
        case "moderate storm": return String(localized: "moderate storm")
        case "major storm": return String(localized: "major storm")
        default: return label
        }
    }

    private var fleetKey: String {
        let favorites = store.satellites.filter { store.preferences.favorites.contains($0.id) }
            .map { String($0.id) }.sorted().joined(separator: ",")
        return "\(favorites)-\(store.preferences.observer.stableKey)-\(store.preferences.minElevation)-\(fleetRefreshEpoch)"
    }

    /// Re-run the pass loads once a displayed pass has reached LOS. A reload
    /// predicts from now, so every refreshed LOS is in the future and this
    /// doesn't re-fire until the next pass ends.
    private func refreshExpiredPasses(at now: Date) {
        if !fleetLoading, fleetPasses.contains(where: { $0.pass.los <= now }) {
            fleetRefreshEpoch += 1
        }
        if let nextPass, nextPass.los <= now {
            passRefreshEpoch += 1
        }
    }

    @MainActor
    private func loadFleet() async {
        let favorites = store.satellites.filter { store.preferences.favorites.contains($0.id) }
        guard !favorites.isEmpty else { fleetPasses = []; return }
        let observer = store.preferences.observer
        let minimum = store.preferences.minElevation
        fleetLoading = true
        let result = await Task.detached(priority: .userInitiated) { () -> [FleetPass] in
            var output: [FleetPass] = []
            for sat in favorites {
                if let pass = try? OrbitPredictor.predictPasses(sat, observer: observer, minElevation: minimum, maxCount: 1).first {
                    output.append(FleetPass(id: sat.id, name: sat.name, pass: pass))
                }
            }
            return output.sorted { $0.pass.aos < $1.pass.aos }
        }.value
        // Always publish the result. The detached computation runs to completion
        // regardless of parent-task cancellation, so bailing on `Task.isCancelled`
        // here (as before) could leave the list stuck on "Computing…" when a coarse
        // location update restarted the task. The stable observer key above means
        // restarts are now rare, so a last-writer-wins update is safe.
        fleetLoading = false
        fleetPasses = result
    }

    @ViewBuilder
    private func liveCards(satellite: SatelliteRecord, look: LiveLook?) -> some View {
        if let look {
            let tiles: [(String, String)] = [
                ("AZIMUTH", "\(ODFormat.angle(look.azimuth)) \(ODFormat.compass(look.azimuth))"),
                ("ELEVATION", ODFormat.angle(look.elevation)),
                ("RANGE", ODFormat.distance(look.rangeKm)),
                ("RANGE RATE", ODFormat.velocity(look.rangeRateKmS))
            ]
            // Every tile is sized for the widest value, so four across is chosen
            // only when all four fit at full size; otherwise two by two. (Sizing
            // each tile for its own value let "−1.274 mi/s" shrink in an equal
            // quarter of the row.)
            let widest = tiles.map(\.1).max { $0.count < $1.count } ?? ""
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    ForEach(tiles, id: \.0) { compactCard($0.0, $0.1, template: widest) }
                }
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        compactCard(tiles[0].0, tiles[0].1)
                        compactCard(tiles[1].0, tiles[1].1)
                    }
                    HStack(spacing: 10) {
                        compactCard(tiles[2].0, tiles[2].1)
                        compactCard(tiles[3].0, tiles[3].1)
                    }
                }
            }
            .padding(.horizontal)

            HStack(spacing: 8) {
                Label(
                    look.elevation > 0 ? String(localized: "Above horizon") : String(localized: "Below horizon"),
                    systemImage: look.elevation > 0 ? "eye.fill" : "eye.slash"
                )
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(look.elevation > 0 ? ODTheme.good : ODTheme.muted)

                Label(
                    look.sunlit ? String(localized: "Sunlit") : String(localized: "Eclipsed"),
                    systemImage: look.sunlit ? "sun.max.fill" : "moon.fill"
                )
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .layoutPriority(1)
                .foregroundStyle(look.sunlit ? ODTheme.warning : ODTheme.muted)

                Spacer(minLength: 4)

                Text(ODFormat.utc.string(from: look.date))
                    .font(.caption.monospacedDigit())
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .foregroundStyle(ODTheme.muted)
            }
            .padding(.horizontal)
        } else {
            SectionCard(String(localized: "Live tracking")) {
                Text("Propagation is unavailable for the selected element set.")
                    .foregroundStyle(ODTheme.warning)
            }
            .padding(.horizontal)
        }
    }

    private func compactCard(_ label: String, _ value: String, template: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LocalizedStringKey(label))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ODTheme.accent)
                .lineLimit(1)
            // An invisible template (the widest of the row's values) sets the
            // tile's natural width, so ViewThatFits compares like with like.
            Text(template ?? value)
                .hidden()
                .overlay(alignment: .leading) { Text(value) }
                .font(.title3.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(ODTheme.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func liveTrack(_ satellite: SatelliteRecord) -> some View {
        TimelineView(.periodic(from: clockAnchor, by: 1)) { context in
            let observer = store.preferences.observer
            let look = try? OrbitPredictor.look(satellite, observer: observer, at: context.date)
            let track = resolveTrack(satellite: satellite, observer: observer, now: context.date)
            VStack(spacing: 12) {
                ZStack(alignment: .topTrailing) {
                    PolarSkyPlot(
                        points: track.arc,
                        currentPoint: look.map {
                            SkyPoint(id: context.date, date: context.date, azimuth: $0.azimuth, elevation: $0.elevation)
                        },
                        minimumElevation: store.preferences.minElevation,
                        orientation: compassUp ? (location.heading ?? 0) : 0
                    )
                    Button {
                        compassUp.toggle()
                        if compassUp { location.startHeading() } else { location.stopHeading() }
                    } label: {
                        Label(compassUp ? String(localized: "Compass up") : String(localized: "North up"), systemImage: "location.north.line")
                            .font(.caption2.weight(.semibold))
                            .labelStyle(.titleAndIcon)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .tint(compassUp ? ODTheme.accent : ODTheme.muted)
                    .foregroundStyle(compassUp ? ODTheme.accent : ODTheme.muted)
                    .padding(4)
                }
                .frame(maxHeight: 380)
                .padding(.horizontal)

                nextEventBanner(now: context.date, pass: track.pass)

                liveCards(satellite: satellite, look: look)

                if let look, let transponder = selectedTransponder(satellite) {
                    dopplerCard(satellite: satellite, transponder: transponder, rangeRateKmS: look.rangeRateKmS)
                        .padding(.horizontal)
                }
            }
        }
    }

    private func selectedTransponder(_ satellite: SatelliteRecord) -> TransponderRecord? {
        satellite.transponders.first { $0.id == selectedTransponderID } ?? satellite.transponders.first
    }

    @ViewBuilder
    private func transponderCard(_ satellite: SatelliteRecord) -> some View {
        SectionCard(String(localized: "Transponder")) {
            if let transponder = selectedTransponder(satellite) {
                if satellite.transponders.count > 1 {
                    AdaptiveMenuRow {
                        Text("Transponder").foregroundStyle(ODTheme.muted)
                    } control: {
                        TransponderPicker(transponders: satellite.transponders, selection: $selectedTransponderID)
                            .equatable()
                    }
                }
                MetricRow("Type", transponder.localizedKind)
                if !transponder.mode.isEmpty { MetricRow("Mode", transponder.mode) }
                MetricRow("Downlink", passband(transponder.downlinkLow, transponder.downlinkHigh))
                if transponder.uplinkLow > 0 {
                    MetricRow("Uplink", passband(transponder.uplinkLow, transponder.uplinkHigh))
                }
                if transponder.isLinear {
                    MetricRow("Passband", "\(String(format: "%.0f", Double(transponder.bandwidth) / 1000)) kHz\(transponder.invert ? " · \(String(localized: "Inverting"))" : "")")
                }
            } else {
                Text("No transmitter data for \(satellite.name). Cache the SatNOGS database to populate transponders for the whole catalog.")
                    .font(.caption)
                    .foregroundStyle(ODTheme.muted)
                Button {
                    Task { await store.refreshAllTransponders() }
                } label: {
                    HStack {
                        Label("Cache all transponders (SatNOGS)", systemImage: "square.and.arrow.down.on.square")
                        if store.isRefreshingTransponders {
                            Spacer()
                            ProgressView().accessibilityLabel("Fetching transmitters")
                        }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(store.isRefreshingTransponders)
            }
        }
    }

    /// A transponder edge range with one shared unit ("145.900–145.950 MHz"), short
    /// enough to show at the same size as the other values; two full
    /// `ODFormat.frequency` strings didn't fit and were scaled down.
    private func passband(_ low: Int64, _ high: Int64) -> String {
        guard high > low else { return ODFormat.frequency(low) }
        let wholeKHz = low % 1000 == 0 && high % 1000 == 0
        if low >= 1_000_000_000 {
            return String(format: "%.*f–%.*f GHz", wholeKHz ? 6 : 9, Double(low) / 1e9, wholeKHz ? 6 : 9, Double(high) / 1e9)
        }
        if low >= 1_000_000, high < 1_000_000_000 {
            return String(format: "%.*f–%.*f MHz", wholeKHz ? 3 : 6, Double(low) / 1e6, wholeKHz ? 3 : 6, Double(high) / 1e6)
        }
        return "\(ODFormat.frequency(low)) – \(ODFormat.frequency(high))"
    }

    @ViewBuilder
    private func nextEventBanner(now: Date, pass: PredictedPass?) -> some View {
        if let pass {
            if OrbitPredictor.isContinuousWindow(pass), now >= pass.aos, now <= pass.los {
                Label(String(format: String(localized: "Continuously visible · max %@"), ODFormat.angle(pass.maxElevation)), systemImage: "dot.radiowaves.up.forward")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ODTheme.good)
            } else if now < pass.aos {
                Label(String(format: String(localized: "AOS in %@ · max %@"), ODFormat.duration(pass.aos.timeIntervalSince(now)), ODFormat.angle(pass.maxElevation)), systemImage: "arrow.up.right")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ODTheme.accent)
            } else if now <= pass.los {
                Label(String(format: String(localized: "LOS in %@"), ODFormat.duration(pass.los.timeIntervalSince(now))), systemImage: "dot.radiowaves.up.forward")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ODTheme.good)
            }
        }
    }

    /// SSB or CW on a linear transponder. Drives the CAT radio's mode (both legs) when
    /// one is connected, and the quick-log mode/RST either way.
    private var linearModePicker: some View {
        Picker("Mode", selection: Binding(
            get: { rig.config.tuning.linearCW },
            set: { rig.config.tuning.linearCW = $0; rig.persist() }
        )) {
            Text("SSB").tag(false)
            Text("CW").tag(true)
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("Linear transponder mode")
    }

    private func dopplerCard(satellite: SatelliteRecord, transponder: TransponderRecord, rangeRateKmS: Double) -> some View {
        // Passband tuning: move the operating frequency off the transponder center on
        // a linear bird. An inverting transponder walks the uplink the opposite way.
        let offset = transponder.isLinear ? Int64(passbandOffsetHz.rounded()) : 0
        let downlink = transponder.downlinkCenter + offset
        let uplink: Int64 = {
            let u = transponder.uplinkCenter
            guard transponder.isLinear, u > 0 else { return u }
            return transponder.invert ? u - offset : u + offset
        }()
        let cal = store.downlinkCalibrationHz(for: satellite.id, transponder: transponder.id, invert: transponder.invert)
        // Calibrated dials for the tune readouts; the uncalibrated pair gives the
        // true Doppler shift shown on the Doppler (DN/UP) rows.
        let corrected = OrbitPredictor.dopplerFrequencies(downlinkHz: downlink, uplinkHz: uplink, rangeRateKmS: rangeRateKmS,
                                                          downlinkCalibrationHz: cal, uplinkCalibrationHz: 0)
        let trueShift = OrbitPredictor.dopplerFrequencies(downlinkHz: downlink, uplinkHz: uplink, rangeRateKmS: rangeRateKmS)
        let transponderName = transponder.displayName
        let title = transponder.description.isEmpty
            ? "\(String(localized: "Live Doppler")) · \(transponder.localizedKind)"
            : "\(String(localized: "Live Doppler")) · \(transponderName)"
        return SectionCard(title) {
            MetricRow("Downlink", ODFormat.frequency(downlink))
            MetricRow("RX (tune)", ODFormat.frequency(corrected.rx), valueColor: ODTheme.good)
            MetricRow("Doppler (DN)", String(format: "%+lld Hz", trueShift.rx - downlink))
            if uplink > 0 {
                MetricRow("Uplink", ODFormat.frequency(uplink))
                MetricRow("TX (tune)", ODFormat.frequency(corrected.tx), valueColor: ODTheme.warning)
                MetricRow("Doppler (UP)", String(format: "%+lld Hz", trueShift.tx - uplink))
            }
            if transponder.isLinear {
                linearModePicker
                if !rig.config.tuning.linearCW {
                    Toggle(isOn: Binding(get: { rig.config.tuning.cwUplink },
                                         set: { rig.config.tuning.cwUplink = $0; rig.persist() })) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("CW uplink").font(.subheadline)
                            Text("Uplink in CW, downlink stays \(RigMode.downlink(for: transponder).label): send CW, hear it as a \(rig.config.tuning.cwPitchHz) Hz tone.")
                                .font(.caption2).foregroundStyle(ODTheme.muted)
                        }
                    }
                    .toggleStyle(.switch)
                }
            }
            if transponder.isLinear, transponder.bandwidth > 0 {
                passbandSlider(bandwidth: transponder.bandwidth)
            }
            // No CAT radio: hold one leg at a fixed dial and read the other's live.
            ManualDopplerCalculator(transponder: transponder, rangeRateKmS: rangeRateKmS,
                                    downlinkCalibrationHz: cal, currentRx: corrected.rx, currentTx: corrected.tx)
            if cal != 0 { calibratedNote }
            calibrationDisclosure(satellite: satellite)
        }
    }

    /// Passband tuning slider for a linear transponder — walks the operating point
    /// ±half-bandwidth around center (0 = center, the default).
    @ViewBuilder private func passbandSlider(bandwidth: Int64) -> some View {
        let half = Double(bandwidth) / 2
        Divider().padding(.vertical, 2)
        // The adjuster clamps into range: switching to a narrower transponder can
        // momentarily leave a wider offset in place before the reset fires.
        // The value is the offset from the transponder center, so name it as such
        // and spell out the neutral state rather than a bare "center".
        PreciseAdjuster(title: String(localized: "Passband offset"), value: $passbandOffsetHz, range: -half...half,
                        steps: [10, 100, 1000, 5000],
                        valueLabel: { $0 == 0 ? String(localized: "0 kHz (center)") : String(format: "%+.2f kHz", $0 / 1000) },
                        sliderStep: 100)
    }

    /// An unobtrusive expander that reveals per-satellite calibration sliders.
    @ViewBuilder private func calibrationDisclosure(satellite: SatelliteRecord) -> some View {
        Divider().padding(.vertical, 2)
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { showCalibration.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: showCalibration ? "chevron.down" : "chevron.right")
                Label("Calibrate this satellite", systemImage: "tuningfork")
                Spacer()
            }
            .font(.caption).foregroundStyle(ODTheme.muted)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if showCalibration {
            calibrationSlider(title: String(localized: "Downlink"), value: calibrationBinding(satellite.id, uplink: false))
            calibrationSlider(title: String(localized: "Uplink"), value: calibrationBinding(satellite.id, uplink: true))
            Text("Combined oscillator correction folded into the receive dial (uplink sign-flipped on inverting transponders). Shared with every Doppler screen and the Calibrations editor.")
                .font(.caption2).foregroundStyle(ODTheme.muted)
        }
    }

    private static let calibrationLimitHz = 10_000.0

    @ViewBuilder private func calibrationSlider(title: String, value: Binding<Double>) -> some View {
        let limit = Self.calibrationLimitHz
        PreciseAdjuster(title: title, value: value, range: -limit...limit,
                        steps: [1, 10, 100, 1000], sliderStep: 10)
    }

    private func calibrationBinding(_ norad: UInt, uplink: Bool) -> Binding<Double> {
        Binding(
            get: { uplink ? store.calibration(for: norad).uplinkHz : store.calibration(for: norad).downlinkHz },
            set: {
                var c = store.calibration(for: norad)
                if uplink { c.uplinkHz = $0 } else { c.downlinkHz = $0 }
                store.setCalibration(c, for: norad)
            }
        )
    }

    /// Unobtrusive note shown when a per-satellite calibration is folded into the
    /// displayed frequencies.
    private var calibratedNote: some View {
        Label("Includes your calibration for this satellite.", systemImage: "tuningfork")
            .font(.caption2).foregroundStyle(ODTheme.muted)
    }

    /// Resolve (and cache) the sky-track arc and its pass for the current
    /// satellite/observer. Recomputes only when the satellite, observer or minimum
    /// elevation changes, or when the cached pass has ended (rollover to the next
    /// pass). Runs synchronously inside the live TimelineView — SGP4 is fast and
    /// this only does real work occasionally — so the arc is always drawn without
    /// depending on a `.task` that navigation transitions can cancel.
    /// Staying synchronous relies on the predictor's bounded cost: an always-up
    /// GEO bird resolves via the 30-min continuity probe (~500 propagations, not
    /// ~90k), slow orbits scan at a period-scaled step, and skyPath caps the arc
    /// at a few hundred points (collapsing a near-stationary GEO arc further).
    private func resolveTrack(satellite: SatelliteRecord, observer: ObserverSite, now: Date) -> (arc: [SkyPoint], pass: PredictedPass?) {
        let key = "\(satellite.id)-\(observer.coarseKey)-\(store.preferences.minElevation)"
        let stale = arcCache.pass.map { now > $0.los } ?? false
        if arcCache.key != key || stale {
            // currentOrNextPass already falls back to predictPasses (minimum 0°) when
            // the satellite is down, so a second predictPasses here only repeated the
            // same scan when no pass exists.
            let pass = try? OrbitPredictor.currentOrNextPass(satellite, observer: observer)
            arcCache.key = key
            arcCache.pass = pass
            arcCache.arc = pass.flatMap { try? OrbitPredictor.skyPath(satellite, observer: observer, pass: $0) } ?? []
        }
        return (arcCache.arc, arcCache.pass)
    }

    private var passTaskKey: String {
        "\(store.selectedSatellite?.id ?? 0)-\(store.preferences.observer.stableKey)-\(store.preferences.minElevation)-\(passRefreshEpoch)"
    }

    @MainActor
    private func loadNextPass() async {
        nextPass = nil
        passError = nil
        guard let satellite = store.selectedSatellite else { return }
        let observer = store.preferences.observer
        let minimum = store.preferences.minElevation
        do {
            let passes = try await Task.detached(priority: .userInitiated) {
                try OrbitPredictor.predictPasses(
                    satellite,
                    observer: observer,
                    minElevation: minimum,
                    maxCount: 1
                )
            }.value
            nextPass = passes.first
            if nextPass == nil {
                passError = String(localized: "No qualifying pass was found in the next 10 days.")
            }
        } catch {
            passError = error.localizedDescription
        }
    }
}

// MARK: - Home AMSAT quick report

/// One-tap AMSAT status reporting from Home for the selected satellite, covering
/// every status type. Resolves the AMSAT catalog/operating name (session-cached)
/// and posts an attributed report through the same path as the full AMSAT status
/// screen — always behind an explicit confirmation.
struct HomeAmsatQuickReport: View {
    @EnvironmentObject private var store: OrbitStore
    let satellite: SatelliteRecord

    @State private var apiMatches: [String] = []
    @State private var apiName = ""
    @State private var pendingStatus: String?
    @State private var isSending = false
    @State private var message = ""
    @State private var succeeded = false

    private var confirmBinding: Binding<Bool> {
        Binding(get: { pendingStatus != nil }, set: { if !$0 { pendingStatus = nil } })
    }

    var body: some View {
        SectionCard("Report AMSAT status") {
            let call = store.preferences.callsign ?? ""
            if call.isEmpty {
                Text("Set your callsign in Settings to file an AMSAT status report.")
                    .font(.caption).foregroundStyle(ODTheme.warning)
            } else {
                if apiMatches.count > 1 {
                    // Labeled like the MetricRow below; a bare menu picker shows only its value.
                    AdaptiveMenuRow {
                        Text("AMSAT name").foregroundStyle(ODTheme.muted)
                    } control: {
                        Picker("AMSAT name", selection: $apiName) {
                            ForEach(apiMatches, id: \.self) { Text(AmsatStatusService.displayName(forAPIName: $0)).tag($0) }
                        }
                        .pickerStyle(.menu).labelsHidden().lineLimit(1)
                    }
                } else if !apiName.isEmpty {
                    MetricRow("AMSAT name", AmsatStatusService.displayName(forAPIName: apiName))
                }
                MetricRow("Attribution", "\(call.uppercased()) · \(store.operatorGrid)")

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(AmsatStatusService.reportStatuses, id: \.self) { status in
                        Button {
                            pendingStatus = status
                        } label: {
                            Text(AmsatStatusService.statusLabel(status)).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isSending || apiName.isEmpty)
                    }
                }
                .padding(.top, 2)

                if isSending { ProgressView("Posting…") }
                if !message.isEmpty {
                    Text(message).font(.caption)
                        .foregroundStyle(succeeded ? ODTheme.good : ODTheme.warning)
                }
                Text("Public, attributed report. OrbitDeck posts only after you confirm.")
                    .font(.caption2).foregroundStyle(ODTheme.muted)
            }
        }
        .task(id: satellite.id) { await resolve() }
        .confirmationDialog("Post public AMSAT status report?",
                            isPresented: confirmBinding, titleVisibility: .visible) {
            if let status = pendingStatus {
                Button("Post “\(AmsatStatusService.statusLabel(status))”") { submit(status) }
            }
            Button("Cancel", role: .cancel) { pendingStatus = nil }
        } message: {
            Text("This publicly posts \(AmsatStatusService.statusLabel(pendingStatus ?? "")) for \(AmsatStatusService.displayName(forAPIName: apiName)) as \((store.preferences.callsign ?? "").uppercased()) / \(store.operatorGrid) on amsat.org.")
        }
    }

    private func resolve() async {
        // A new satellite: drop the previous one's AMSAT name and any posting result
        // first, so a slow or failed lookup can't leave a report aimed at the old bird.
        apiMatches = []; apiName = ""; message = ""; succeeded = false; pendingStatus = nil
        // Retry quietly on cold networks; the catalog is session-cached once it
        // succeeds. Fall back to the satellite name so manual reporting still works.
        for attempt in 0..<5 {
            if Task.isCancelled { return }
            do {
                let matches = try await AmsatStatusService.catalogMatches(commonName: satellite.name)
                if Task.isCancelled { return }
                apiMatches = matches
                apiName = matches.first ?? satellite.name
                return
            } catch {
                if attempt < 4 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            }
        }
        if apiName.isEmpty { apiName = satellite.name }
    }

    private func submit(_ status: String) {
        let name = apiName
        let call = store.preferences.callsign ?? ""
        let grid = store.operatorGrid
        pendingStatus = nil
        isSending = true; message = ""; succeeded = false
        Task {
            do {
                message = try await AmsatStatusService.submitReport(apiName: name, status: status, callsign: call, grid: grid)
                succeeded = true
            } catch {
                message = error.localizedDescription
            }
            isSending = false
        }
    }
}

// MARK: - Grid Finder

/// Live GPS tool that helps an operator walk onto a Maidenhead grid line or the
/// corner where four grids meet (for VUCC rove operating). Shows a precise
/// position/grid readout, VUCC line/corner status, compass dials guiding to the
/// nearest corner and nearest line, a north-up proximity map, and fix telemetry.
/// The compass is enabled automatically while the screen is visible, and location
/// runs at best-for-navigation precision so the operator can walk to within a
/// VUCC-quality fix of the boundary while being guided.
struct GridFinderView: View {
    @StateObject private var location = LocationProvider()

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let fix = location.location, fix.horizontalAccuracy >= 0 {
                    content(fix)
                } else {
                    SectionCard("Acquiring fix") {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Waiting for a GPS fix…").foregroundStyle(ODTheme.muted)
                        }
                        if let err = location.errorMessage {
                            Text(err).font(.caption).foregroundStyle(ODTheme.warning)
                        }
                    }
                }
            }
            .padding()
        }
        // Drive location + heading for the whole time the view is alive. Using
        // `.task` (not onAppear/onDisappear) avoids a spurious onDisappear during
        // the iPhone split-view push transition tearing the compass down while the
        // screen is still visible; the updates stop cleanly when the view is
        // actually dismissed and the provider is released.
        .task {
            location.setPrecise(true)
            location.geocodeEnabled = true
            location.startHeading()
        }
    }

    @ViewBuilder private func content(_ fix: CLLocation) -> some View {
        let lat = fix.coordinate.latitude
        let lon = fix.coordinate.longitude
        let g = GridGeometry(latitude: lat, longitude: lon)
        let vucc = FeatureEngine.vuccGrids(latitude: lat, longitude: lon)

        statusBanner(vucc: vucc)

        SectionCard("Location") {
            MetricRow("Grid (6)", FeatureEngine.latLonToGrid6(latitude: lat, longitude: lon), valueColor: ODTheme.good)
            MetricRow("Grid (8)", g.grid8)
            MetricRow("Latitude", String(format: "%+.6f°", lat))
            MetricRow("Longitude", String(format: "%+.6f°", lon))
            MetricRow("DMS", GeoFormats.dms(latitude: lat, longitude: lon))
            MetricRow("Altitude", fix.verticalAccuracy >= 0 ? ODFormat.units(String(format: "%.0f m", fix.altitude)) : "—")
            // Core Location reports −1 when speed/course are unknown (e.g. standing
            // still or no GPS); hide the rows rather than show a stale value.
            if fix.speed >= 0, fix.speedAccuracy >= 0 {
                MetricRow("Ground speed", ODFormat.units(String(format: "%.1f km/h", fix.speed * 3.6)))
            }
            if fix.course >= 0, fix.courseAccuracy >= 0 {
                MetricRow("Course", String(format: "%.0f° %@", fix.course, cardinal(fix.course)))
            }
            if let entity = location.entity, entity.hasAnything {
                MetricRow("DXCC", entity.dxccLabel ?? "—", valueColor: ODTheme.good)
                if let primary = entity.primarySubdivision {
                    MetricRow("Primary subdivision", primary)
                }
                if let secondary = entity.secondarySubdivision {
                    MetricRow("Secondary subdivision", secondary)
                }
            }
        }

        SectionCard("Guide to nearest grid corner") {
            CompassDial(heading: location.heading, bearing: g.cornerBearing,
                        distance: metersString(g.cornerDistance), tint: ODTheme.good)
            MetricRow("Corner grids", g.cornerGrids.joined(separator: " / "))
            MetricRow("Distance", metersString(g.cornerDistance), valueColor: ODTheme.good)
            MetricRow("Bearing", String(format: "%.0f° %@", g.cornerBearing, cardinal(g.cornerBearing)))
            walkHint
        }

        SectionCard("Guide to nearest grid line") {
            CompassDial(heading: location.heading, bearing: g.nearestLineBearing,
                        distance: metersString(g.nearestLineDistance), tint: ODTheme.accent)
            MetricRow("Line", g.nearestLineLabel)
            MetricRow("Grids across it", g.nearestLineGrids.joined(separator: " / "))
            MetricRow("Distance", metersString(g.nearestLineDistance), valueColor: ODTheme.accent)
            MetricRow("Bearing", String(format: "%.0f° %@", g.nearestLineBearing, cardinal(g.nearestLineBearing)))
            walkHint
        }

        SectionCard("Both boundary lines") {
            MetricRow(String(localized: "Latitude line (\(g.latLineDirection))"), metersString(g.latLineDistance))
            MetricRow(String(localized: "Longitude line (\(g.lonLineDirection))"), metersString(g.lonLineDistance))
            Text(ODFormat.units(String(format: String(localized: "VUCC counts a fix within %.1f m of a line as on it (ARRL 20-ft rule)."),
                        FeatureEngine.vuccBoundaryToleranceMeters)))
                .font(.caption).foregroundStyle(ODTheme.muted)
        }

        SectionCard("Grid proximity map") {
            polarMap(g: g)
                .frame(height: 300)
                .frame(maxWidth: .infinity)
            Text("North-up. The center is you; dashed lines are the nearest grid boundaries, the green dot is the corner and the blue ring is the nearest point on the closest line. The amber needle is your heading.")
                .font(.caption).foregroundStyle(ODTheme.muted)
        }

        SectionCard("Fix quality") {
            MetricRow("Horizontal accuracy",
                      ODFormat.units(String(format: "± %.1f m", fix.horizontalAccuracy)),
                      valueColor: accuracyColor(fix.horizontalAccuracy))
            MetricRow("Vertical accuracy", fix.verticalAccuracy >= 0 ? ODFormat.units(String(format: "± %.1f m", fix.verticalAccuracy)) : "—")
            MetricRow("Heading", location.heading.map { String(format: "%.0f° %@", $0, cardinal($0)) } ?? "—")
            let vuccGrade = fix.horizontalAccuracy <= FeatureEngine.vuccBoundaryToleranceMeters
            MetricRow("VUCC-grade fix", vuccGrade ? ODFormat.units(String(localized: "Yes (≤ 6.1 m)")) : String(localized: "No"),
                      valueColor: vuccGrade ? ODTheme.good : ODTheme.warning)
            MetricRow("Fix age", String(format: String(localized: "%.0f s"), max(0, -fix.timestamp.timeIntervalSinceNow)))
        }
    }

    @ViewBuilder private var walkHint: some View {
        Text(LocalizedStringKey(location.heading == nil
             ? "North-up: the arrow points to the true bearing. (Device compass not reporting — a magnetometer is required, e.g. this won't work in the Simulator.)"
             : "Hold the phone flat and walk the way the arrow points."))
            .font(.caption).foregroundStyle(ODTheme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Sub-views

    @ViewBuilder private func statusBanner(vucc: [String]) -> some View {
        let onCorner = vucc.count >= 4
        let onLine = vucc.count >= 2
        let color: Color = onLine ? ODTheme.good : ODTheme.muted
        VStack(spacing: 4) {
            Text(LocalizedStringKey(onCorner ? "ON GRID CORNER" : (onLine ? "ON GRID LINE" : "INSIDE GRID")))
                .font(.title3.bold()).foregroundStyle(color)
            Text(vucc.joined(separator: " · "))
                .font(.subheadline.monospaced()).foregroundStyle(ODTheme.muted)
        }
        .frame(maxWidth: .infinity)
        .padding()
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(color.opacity(0.5)))
    }

    @ViewBuilder private func polarMap(g: GridGeometry) -> some View {
        let heading = location.heading
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let R = min(size.width, size.height) / 2 - 10
            let range = max(g.cornerDistance * 1.35, 25)
            let scale = R / range

            for f in [0.25, 0.5, 0.75, 1.0] {
                let rr = R * f
                ctx.stroke(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: 2 * rr, height: 2 * rr)),
                           with: .color(ODTheme.grid), lineWidth: f == 1.0 ? 1.5 : 0.6)
                ctx.draw(Text(metersString(range * f)).font(.system(size: 8)).foregroundStyle(ODTheme.muted),
                         at: CGPoint(x: c.x, y: c.y - rr + 7))
            }

            // Nearest grid boundaries (north = up = -y, east = +x), drawn as chords
            // so they stay contained within the circular map.
            let oyLat = -g.dNorthCorner * scale           // vertical offset of the lat line
            if abs(oyLat) < R {
                let half = (R * R - oyLat * oyLat).squareRoot()
                let y = c.y + oyLat
                var p = Path(); p.move(to: CGPoint(x: c.x - half, y: y)); p.addLine(to: CGPoint(x: c.x + half, y: y))
                ctx.stroke(p, with: .color(ODTheme.accent.opacity(0.7)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
            let oxLon = g.dEastCorner * scale              // horizontal offset of the lon line
            if abs(oxLon) < R {
                let half = (R * R - oxLon * oxLon).squareRoot()
                let x = c.x + oxLon
                var p = Path(); p.move(to: CGPoint(x: x, y: c.y - half)); p.addLine(to: CGPoint(x: x, y: c.y + half))
                ctx.stroke(p, with: .color(ODTheme.accent.opacity(0.7)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }

            // Corner dot (clamped into the outer ring for safety).
            var corner = CGPoint(x: c.x + g.dEastCorner * scale, y: c.y - g.dNorthCorner * scale)
            let dx = corner.x - c.x, dy = corner.y - c.y, d = hypot(dx, dy)
            let cornerClamped = d > R
            if cornerClamped { corner = CGPoint(x: c.x + dx / d * R, y: c.y + dy / d * R) }
            ctx.fill(Path(ellipseIn: CGRect(x: corner.x - 5, y: corner.y - 5, width: 10, height: 10)),
                     with: .color(cornerClamped ? ODTheme.warning : ODTheme.good))

            // Nearest point on the closest line (blue ring), clamped into the ring.
            var lineTarget = CGPoint(x: c.x + g.dEastLine * scale, y: c.y - g.dNorthLine * scale)
            let ldx = lineTarget.x - c.x, ldy = lineTarget.y - c.y, ld = hypot(ldx, ldy)
            if ld > R { lineTarget = CGPoint(x: c.x + ldx / ld * R, y: c.y + ldy / ld * R) }
            ctx.stroke(Path(ellipseIn: CGRect(x: lineTarget.x - 5, y: lineTarget.y - 5, width: 10, height: 10)),
                       with: .color(ODTheme.accent), lineWidth: 2.5)

            // Heading needle.
            if let h = heading {
                let a = h * .pi / 180
                let tip = CGPoint(x: c.x + sin(a) * R * 0.9, y: c.y - cos(a) * R * 0.9)
                var needle = Path(); needle.move(to: c); needle.addLine(to: tip)
                ctx.stroke(needle, with: .color(ODTheme.warning), lineWidth: 2)
            }

            // Operator at center and the N marker.
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)), with: .color(.white))
            ctx.draw(Text(ODFormat.compassLabel("N")).font(.system(size: 10, weight: .bold)).foregroundStyle(ODTheme.muted),
                     at: CGPoint(x: c.x, y: c.y - R + 8))
        }
    }

    // MARK: Formatting helpers

    private func metersString(_ m: Double) -> String {
        m < 1000 ? ODFormat.units(String(format: "%.0f m", m)) : ODFormat.units(String(format: "%.2f km", m / 1000))
    }

    private func cardinal(_ deg: Double) -> String {
        let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let i = Int((deg / 45).rounded()) % 8
        return ODFormat.compassLabel(dirs[(i + 8) % 8])
    }

    private func accuracyColor(_ acc: Double) -> Color {
        if acc <= FeatureEngine.vuccBoundaryToleranceMeters { return ODTheme.good }
        if acc <= 15 { return ODTheme.accent }
        return ODTheme.warning
    }
}

/// A compass rose that points to a target bearing relative to the device heading,
/// with N/E/S/W labels and tick marks rotating to true north, and the distance
/// shown neatly inside the ring. Falls back to north-up when no heading is
/// available yet.
private struct CompassDial: View {
    let heading: Double?
    let bearing: Double
    let distance: String
    var tint: Color = ODTheme.accent

    var body: some View {
        let h = heading ?? 0
        ZStack {
            Canvas { ctx, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let r = min(size.width, size.height) / 2 - 2
                ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                           with: .color(ODTheme.grid), lineWidth: 2)

                // Tick marks every 15°, majors + cardinal labels every 90°, rotated
                // so the labels track true north relative to the phone.
                for k in 0..<24 {
                    let a = (Double(k) * 15 - h) * .pi / 180
                    let dir = CGPoint(x: sin(a), y: -cos(a))
                    let major = k % 6 == 0
                    let len = major ? 10.0 : 5.0
                    var tick = Path()
                    tick.move(to: CGPoint(x: c.x + dir.x * r, y: c.y + dir.y * r))
                    tick.addLine(to: CGPoint(x: c.x + dir.x * (r - len), y: c.y + dir.y * (r - len)))
                    ctx.stroke(tick, with: .color(major ? ODTheme.muted : ODTheme.grid), lineWidth: major ? 1.6 : 0.8)
                    if major {
                        let label = ODFormat.compassLabel(["N", "E", "S", "W"][(k / 6) % 4])
                        ctx.draw(Text(label).font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(k == 0 ? ODTheme.warning : ODTheme.muted),
                                 at: CGPoint(x: c.x + dir.x * (r - 22), y: c.y + dir.y * (r - 22)))
                    }
                }

                // Target arrow at (bearing − heading).
                let a = (bearing - h) * .pi / 180
                let dir = CGPoint(x: sin(a), y: -cos(a))
                let perp = CGPoint(x: -dir.y, y: dir.x)
                let tip = CGPoint(x: c.x + dir.x * (r - 14), y: c.y + dir.y * (r - 14))
                let base = CGPoint(x: c.x + dir.x * (r * 0.30), y: c.y + dir.y * (r * 0.30))
                var shaft = Path(); shaft.move(to: base); shaft.addLine(to: tip)
                ctx.stroke(shaft, with: .color(tint), lineWidth: 4)
                let back = CGPoint(x: tip.x - dir.x * 12, y: tip.y - dir.y * 12)
                var head = Path()
                head.move(to: tip)
                head.addLine(to: CGPoint(x: back.x + perp.x * 7, y: back.y + perp.y * 7))
                head.addLine(to: CGPoint(x: back.x - perp.x * 7, y: back.y - perp.y * 7))
                head.closeSubpath()
                ctx.fill(head, with: .color(tint))
            }
            // Distance readout, contained within the circle (its opaque hub also
            // masks the arrow's base so the needle reads as pointing outward).
            Text(distance)
                .font(.headline.monospacedDigit())
                .lineLimit(1)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(ODTheme.panel, in: Capsule())
                .overlay(Capsule().strokeBorder(ODTheme.grid))
        }
        .frame(width: 190, height: 190)
        .frame(maxWidth: .infinity)
    }
}

/// Geometry of the nearest Maidenhead 4-character (VUCC) grid boundaries to a
/// position: distances/directions to the nearest latitude and longitude lines,
/// and the bearing/distance to the corner where they meet.
private struct GridGeometry {
    let latLineDistance: Double
    let lonLineDistance: Double
    let latLineDirection: String
    let lonLineDirection: String
    let cornerDistance: Double
    let cornerBearing: Double
    let dNorthCorner: Double
    let dEastCorner: Double
    let cornerGrids: [String]
    let grid8: String
    // Nearest single boundary line (whichever of the lat/lon lines is closer).
    let nearestLineDistance: Double
    let nearestLineBearing: Double
    let nearestLineLabel: String
    let nearestLineGrids: [String]
    let dNorthLine: Double
    let dEastLine: Double

    init(latitude: Double, longitude: Double) {
        // 4-char grids are 1° tall (integer-degree lat lines) and 2° wide (even-
        // degree lon lines measured from the −180° antimeridian).
        let latBoundary = latitude.rounded()
        let lonBoundary = ((longitude + 180.0) / 2.0).rounded() * 2.0 - 180.0
        let mPerDegLat = 111_320.0
        let mPerDegLon = 111_320.0 * cos(latitude * .pi / 180.0)
        let dNorth = (latBoundary - latitude) * mPerDegLat   // + = boundary is north
        let dEast = (lonBoundary - longitude) * mPerDegLon    // + = boundary is east

        latLineDistance = abs(dNorth)
        lonLineDistance = abs(dEast)
        latLineDirection = dNorth >= 0 ? String(localized: "north") : String(localized: "south")
        lonLineDirection = dEast >= 0 ? String(localized: "east") : String(localized: "west")
        dNorthCorner = dNorth
        dEastCorner = dEast
        cornerDistance = (dNorth * dNorth + dEast * dEast).squareRoot()
        var bearing = atan2(dEast, dNorth) * 180.0 / .pi
        if bearing < 0 { bearing += 360 }
        cornerBearing = bearing

        // The four grids that meet at that corner (nudge across each boundary).
        let otherLat = latBoundary - (latitude >= latBoundary ? 0.0005 : -0.0005)
        let otherLon = lonBoundary - (longitude >= lonBoundary ? 0.0005 : -0.0005)
        let grids: Set<String> = [
            FeatureEngine.latLonToGrid4(latitude: latitude, longitude: longitude),
            FeatureEngine.latLonToGrid4(latitude: otherLat, longitude: longitude),
            FeatureEngine.latLonToGrid4(latitude: latitude, longitude: otherLon),
            FeatureEngine.latLonToGrid4(latitude: otherLat, longitude: otherLon)
        ]
        cornerGrids = grids.sorted()

        // The closer of the two boundary lines, and the perpendicular route onto it.
        let currentGrid = FeatureEngine.latLonToGrid4(latitude: latitude, longitude: longitude)
        if latLineDistance <= lonLineDistance {
            nearestLineDistance = latLineDistance
            nearestLineBearing = dNorth >= 0 ? 0 : 180
            nearestLineLabel = String(localized: "Latitude line to the \(latLineDirection)")
            nearestLineGrids = [currentGrid, FeatureEngine.latLonToGrid4(latitude: otherLat, longitude: longitude)].sorted()
            dNorthLine = dNorth; dEastLine = 0
        } else {
            nearestLineDistance = lonLineDistance
            nearestLineBearing = dEast >= 0 ? 90 : 270
            nearestLineLabel = String(localized: "Longitude line to the \(lonLineDirection)")
            nearestLineGrids = [currentGrid, FeatureEngine.latLonToGrid4(latitude: latitude, longitude: otherLon)].sorted()
            dNorthLine = 0; dEastLine = dEast
        }

        // Extend the 6-char locator with a numeric (0–9) extended-square pair.
        let base = FeatureEngine.latLonToGrid6(latitude: latitude, longitude: longitude)
        let la = max(-90.0, min(89.999999, latitude)) + 90.0
        let lo = max(-180.0, min(179.999999, longitude)) + 180.0
        let subLon = 2.0 / 24.0, subLat = 1.0 / 24.0
        let d1 = min(9, Int((lo.truncatingRemainder(dividingBy: subLon)) / subLon * 10))
        let d2 = min(9, Int((la.truncatingRemainder(dividingBy: subLat)) / subLat * 10))
        grid8 = "\(base)\(d1)\(d2)"
    }
}

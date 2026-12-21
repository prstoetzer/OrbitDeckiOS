import SwiftUI

// MARK: - Daily schedule

private struct ScheduleEntry: Identifiable {
    let id: String
    let satelliteID: UInt
    let name: String
    let pass: PredictedPass
}

/// A day-by-day agenda of every favorite satellite's passes, ordered by AOS time.
/// Shows the past 7 days and extends forward automatically as the operator scrolls
/// past the last populated day. All times are UTC (ham-satellite convention).
struct ScheduleView: View {
    @EnvironmentObject private var store: OrbitStore
    // Passes grouped by UTC start-of-day for O(1) per-day lookup (recomputed once
    // per load instead of filtering the whole list on every render), plus the id of
    // the first pass at/after now for the open-position scroll.
    @State private var entriesByDay: [Date: [ScheduleEntry]] = [:]
    // The first pass at/after now: its row id (for a precise snap once the list has
    // laid out) and its UTC start-of-day (a static section row, always present). The
    // immediate scroll uses the day to avoid targeting a pass row still being inserted
    // as the schedule streams in — that resolved to an out-of-bounds index path and
    // tripped UICollectionView's _validateScrollingTargetIndexPath assertion (crash).
    // The precise row snap runs only in the deferred re-scroll, after layout settles.
    @State private var upcomingTargetID: String?
    @State private var upcomingTargetDay: Date?
    @State private var loading = false
    // Bumped after each satellite's passes are merged in, so the view re-pins the
    // "now" row while the schedule streams in (content inserted above would
    // otherwise drift the snapped position downward).
    @State private var streamTick = 0
    // Supersession token: a load stops publishing only when a newer load starts.
    // We deliberately do NOT gate on Task.isCancelled — a spurious `.task` cancel
    // during the split-view push transition would otherwise abort the load and,
    // since scheduleKey is unchanged, it would never restart (stuck on "Computing…").
    @State private var loadGeneration = 0

    private let daysBack = 7
    // A fixed window loaded in one pass. Incrementally growing this via row
    // onAppear cascaded to the max while the list was still empty (every
    // "Computing…" row fit on screen), which thrashed the reload and left the
    // schedule stuck. SGP4 is fast, so computing the whole window once is fine.
    private let daysForward = 60

    private var utcCalendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC") ?? .current
        return c
    }

    private var favorites: [SatelliteRecord] {
        store.satellites.filter { store.preferences.favorites.contains($0.id) }
    }

    private var days: [Date] {
        let base = utcCalendar.startOfDay(for: Date()).addingTimeInterval(-Double(daysBack) * 86400)
        return (0...(daysBack + daysForward)).compactMap { utcCalendar.date(byAdding: .day, value: $0, to: base) }
    }

    private func entries(on day: Date) -> [ScheduleEntry] {
        entriesByDay[utcCalendar.startOfDay(for: day)] ?? []
    }

    private var scheduleKey: String {
        let favs = favorites.map { String($0.id) }.sorted().joined(separator: ",")
        // Use the ~1 km stable key so following the device doesn't churn the reload.
        return "\(favs)-\(store.preferences.observer.stableKey)-\(store.preferences.minElevation)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            if favorites.isEmpty {
                ContentUnavailableView("No favorite satellites", systemImage: "star",
                                       description: Text("Star satellites on the Satellites screen to see their passes here."))
            } else {
                VStack(spacing: 0) {
                    nowHeader(proxy)
                    scheduleList(proxy)
                }
            }
        }
        .task(id: scheduleKey) { await load() }
    }

    /// A live "now" reference so the operator can read the current UTC time the
    /// schedule is pinned against (updates every second), shows an "updating…"
    /// indicator while passes are still streaming in, and — tapped — snaps the list
    /// back to the current time.
    private func nowHeader(_ proxy: ScrollViewProxy) -> some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            HStack(spacing: 6) {
                Image(systemName: "clock").font(.caption)
                Text("Now \(Self.nowClock.string(from: context.date)) UTC")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                if loading {
                    ProgressView().controlSize(.mini).padding(.leading, 2)
                    Text("updating…").font(.caption2).foregroundStyle(ODTheme.muted)
                }
                Spacer()
                Image(systemName: "arrow.up.to.line").font(.caption2).foregroundStyle(ODTheme.muted)
            }
            .foregroundStyle(ODTheme.accent)
            .padding(.horizontal)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture { pin(proxy, settle: true) }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Scroll to current time")
        }
    }

    private func scheduleList(_ proxy: ScrollViewProxy) -> some View {
            List {
                Group {
                    ForEach(days, id: \.self) { day in
                        Section {
                            // Day label as a normal (non-sticky) row so it always
                            // renders cleanly below the navigation bar rather than
                            // tucking under it like a sticky section header.
                            Text(dayLabel(day))
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(ODTheme.accent)
                                .id(day)
                            let dayEntries = entries(on: day)
                            if dayEntries.isEmpty {
                                Text(LocalizedStringKey(loading ? "Computing…" : "No favorite passes."))
                                    .font(.caption).foregroundStyle(ODTheme.muted)
                            } else {
                                ForEach(dayEntries) { entry in scheduleRow(entry) }
                            }
                        }
                    }
                }
            }
            // Keep the current time pinned to the top: re-pin as each satellite's
            // passes stream in (they can insert rows above and drift the position),
            // settle once the stream finishes, and always snap on appear.
            .onChange(of: streamTick) { _, _ in pin(proxy) }
            .onChange(of: loading) { _, isLoading in if !isLoading { pin(proxy, settle: true) } }
            .onAppear { pin(proxy, settle: true) }
    }

    /// The first pass at or after the current instant — the row the schedule opens
    /// to. Falls back to the start of today if no upcoming pass has loaded yet.
    /// The day section of the next pass — a static row (from `days`), always present,
    /// so it's a safe scroll target even while pass rows are still being inserted.
    private var dayTarget: AnyHashable {
        AnyHashable(upcomingTargetDay ?? utcCalendar.startOfDay(for: Date()))
    }

    /// The exact next-pass row when it has actually been inserted; otherwise the day.
    private var preciseTarget: AnyHashable {
        if let id = upcomingTargetID, passRowExists(id) { return AnyHashable(id) }
        return dayTarget
    }

    private func passRowExists(_ id: String) -> Bool {
        entriesByDay.values.contains { $0.contains { $0.id == id } }
    }

    /// Snap the schedule to the next upcoming pass. The immediate scroll always targets
    /// the day section — a static row whose index path is always valid, so it's safe to
    /// scroll to even while pass rows stream in. The precise pass-row snap runs only in
    /// the deferred re-scroll AND only once loading has finished: scrolling to a pass row
    /// while the list is still publishing streamed rows resolved to an out-of-bounds
    /// index path and tripped UICollectionView's _validateScrollingTargetIndexPath
    /// assertion (crash). While loading, the day scroll keeps the position pinned; the
    /// onChange(loading→false) settle does the precise snap once content is stable.
    private func pin(_ proxy: ScrollViewProxy, settle: Bool = false) {
        guard !favorites.isEmpty else { return }
        withAnimation(.none) { proxy.scrollTo(dayTarget, anchor: .top) }
        guard settle else { return }
        for delay in [0.1, 0.35] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard !favorites.isEmpty, !loading else { return }
                withAnimation(.none) { proxy.scrollTo(preciseTarget, anchor: .top) }
            }
        }
    }

    @ViewBuilder private func scheduleRow(_ entry: ScheduleEntry) -> some View {
        HStack(spacing: 10) {
            Button { store.select(entry.satelliteID) } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(entry.name)
                                .foregroundStyle(entry.satelliteID == store.selectedSatellite?.id ? ODTheme.accent : .primary)
                                .lineLimit(1)
                            SatelliteNoticeBadge(notices: store.notices(for: entry.satelliteID))
                        }
                        let direction = "\(ODFormat.compass(entry.pass.aosAzimuth)) → \(ODFormat.compass(entry.pass.losAzimuth))"
                        let duration = ODFormat.duration(entry.pass.duration)
                        ViewThatFits(in: .horizontal) {
                            Text("\(direction) · \(duration)").fixedSize()
                            VStack(alignment: .leading, spacing: 1) {
                                Text(direction)
                                Text(duration)
                            }
                        }
                        .font(.caption).foregroundStyle(ODTheme.muted)

                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(ODFormat.primaryClock(entry.pass.aos)).font(.body.monospacedDigit())
                            .lineLimit(1).minimumScaleFactor(0.7)
                        Text([ODFormat.secondaryClock(entry.pass.aos), String(format: String(localized: "max %@"), ODFormat.angle(entry.pass.maxElevation))].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption2.monospacedDigit()).foregroundStyle(ODTheme.muted)
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.primary)

            if entry.pass.aos > Date(), let satellite = store.satellites.first(where: { $0.id == entry.satelliteID }) {
                PassAlarmButton(satellite: satellite, pass: entry.pass,
                                observer: store.preferences.observer,
                                leadMinutes: store.preferences.passAlarmLeadMinutes ?? 10)
            } else {
                PassAlarmUnavailable()
            }
        }
        .id(entry.id)
    }

    private func dayLabel(_ day: Date) -> String {
        let now = utcCalendar.startOfDay(for: Date())
        let dateText = Self.dayFormatter.string(from: day) + " UTC"
        if utcCalendar.isDate(day, inSameDayAs: now) { return "\(String(localized: "Today")) · \(dateText)" }
        if let tomorrow = utcCalendar.date(byAdding: .day, value: 1, to: now), utcCalendar.isDate(day, inSameDayAs: tomorrow) { return "\(String(localized: "Tomorrow")) · \(dateText)" }
        if let yesterday = utcCalendar.date(byAdding: .day, value: -1, to: now), utcCalendar.isDate(day, inSameDayAs: yesterday) { return "\(String(localized: "Yesterday")) · \(dateText)" }
        return dateText
    }

    @MainActor private func load() async {
        loadGeneration &+= 1
        let gen = loadGeneration
        let sats = favorites
        guard !sats.isEmpty else { entriesByDay = [:]; upcomingTargetID = nil; upcomingTargetDay = nil; loading = false; return }
        loading = true
        var acc: [Date: [ScheduleEntry]] = [:]
        upcomingTargetID = nil
        upcomingTargetDay = nil
        let observer = store.preferences.observer
        let minEl = store.preferences.minElevation
        let cal = utcCalendar
        let start = cal.startOfDay(for: Date()).addingTimeInterval(-Double(daysBack) * 86400)
        let span = Double(daysBack + daysForward + 1)
        let cap = max(500, Int(span) * 20)
        let now = Date()
        var best: (aos: Date, id: String)?
        // Stream one satellite at a time and publish after each so days fill in
        // progressively instead of the whole window landing at once.
        for sat in sats {
            let passes = await Task.detached(priority: .userInitiated) { () -> [PredictedPass] in
                (try? OrbitPredictor.predictPasses(sat, observer: observer, from: start,
                                                   minElevation: minEl, maxCount: cap, horizonDays: span)) ?? []
            }.value
            // Stop only if a newer load has superseded this one.
            if gen != loadGeneration { return }
            guard !passes.isEmpty else { continue }
            var touched = Set<Date>()
            for p in passes {
                let id = "\(sat.id)-\(p.aos.timeIntervalSince1970)"
                let key = cal.startOfDay(for: p.aos)
                acc[key, default: []].append(
                    ScheduleEntry(id: id, satelliteID: sat.id, name: sat.name, pass: p))
                touched.insert(key)
                if p.aos >= now, best == nil || p.aos < best!.aos { best = (p.aos, id) }
            }
            for key in touched { acc[key]?.sort { $0.pass.aos < $1.pass.aos } }
            entriesByDay = acc
            upcomingTargetID = best?.id
            upcomingTargetDay = best.map { cal.startOfDay(for: $0.aos) }
            streamTick &+= 1
        }
        loading = false
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? Locale.current.identifier)
        f.setLocalizedDateFormatFromTemplate("MMMEd")
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private static let nowClock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()
}

struct PassesView: View {
    @EnvironmentObject private var store: OrbitStore
    @State private var passes: [PredictedPass] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var alarmMessage: String?
    @State private var detailPass: PredictedPass?
    @State private var minEl = 5
    // Optional Moon rise/set rows (off by default). Kept apart from `passes`: Moon
    // windows are their own type, so they never reach alarms, hams.at, the Live
    // Activity, the watch or the quality score.
    @AppStorage("passes.showMoon") private var showMoon = false
    @State private var moonWindows: [MoonWindow] = []
    @State private var moonGuard = StaleResultGuard<MoonRequest>()
    @State private var detailMoon: MoonWindow?

    private let minElevationPresets = [0, 5, 10, 20, 30]
    private static let maxPasses = 20
    private static let searchDays = 10.0

    var body: some View {
        VStack(spacing: 0) {
            SelectedSatelliteHeader()
            if let satellite = store.selectedSatellite, !store.notices(for: satellite.id).isEmpty {
                SatelliteNoticeBanner(satellite: satellite, editable: false)
                    .padding(.horizontal)
                    .padding(.top, 8)
            }
            minElevationBar
            Toggle(isOn: $showMoon) {
                Label("Show Moon rise and set", systemImage: "moon.fill")
            }
            .font(.subheadline)
            .padding(.horizontal)
            .padding(.bottom, 6)
            content
        }
        .task(id: taskKey) { await load() }
        .task(id: moonRequest) { await loadMoon() }
        .sheet(item: $detailMoon) { window in
            MoonWindowDetailSheet(window: window, upcoming: moonWindows,
                                  observer: store.preferences.observer)
        }
        .alert("Pass alarm", isPresented: Binding(
            get: { alarmMessage != nil },
            set: { if !$0 { alarmMessage = nil } }
        )) {
            Button("Dismiss") { alarmMessage = nil }
        } message: {
            Text(alarmMessage ?? "")
        }
        .sheet(item: $detailPass) { pass in
            if let satellite = store.selectedSatellite {
                PassDetailSheet(satellite: satellite, pass: pass, observer: store.preferences.observer)
                    .environmentObject(store)
            }
        }
        .onChange(of: minEl) { _, _ in
            Task { await load() }
        }
        .onChange(of: store.selectedSatellite?.id) { _, _ in
            Task { await load() }
        }
    }

    private var minElevationBar: some View {
        HStack(spacing: 12) {
            Text("Min El")
                .font(.subheadline)
                .foregroundStyle(ODTheme.muted)
            Picker("Minimum elevation", selection: $minEl) {
                ForEach(minElevationPresets, id: \.self) { Text(verbatim: "\($0)°").tag($0) }
            }
            .pickerStyle(.segmented)
            // Local to this screen only: seed from the global default once, but do
            // not write it back. Changing the mask here re-filters just this list
            // (via taskKey) and leaves the app-wide minimum untouched.
            .onAppear {
                let current = Int(store.preferences.minElevation.rounded())
                minEl = minElevationPresets.min(by: { abs($0 - current) < abs($1 - current) }) ?? 5
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && passes.isEmpty {
            Spacer()
            ProgressView("Computing passes…")
            Spacer()
        } else if let errorMessage, passes.isEmpty, visibleMoonWindows.isEmpty {
            Spacer()
            ContentUnavailableView("Pass prediction failed", systemImage: "exclamationmark.triangle", description: Text(errorMessage))
            Spacer()
        } else if passes.isEmpty, visibleMoonWindows.isEmpty {
            Spacer()
            ContentUnavailableView(
                "No qualifying passes",
                systemImage: "moon.stars",
                description: Text("No passes above \(ODFormat.angle(Double(minEl))) were found in the next 10 days.")
            )
            Spacer()
        } else {
            let best = bestPassIndex
            List {
                Section(listHeader) {
                    ForEach(listRows(bestIndex: best)) { row in
                        switch row {
                        case .satellite(let pass, let isBest): passRow(pass, isBest: isBest)
                        case .moon(let window): moonRow(window)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .refreshable { await load() }
        }
    }

    private func passRow(_ pass: PredictedPass, isBest: Bool) -> some View {
        let score = quality(pass)
        return HStack(spacing: 8) {
            Button {
                detailPass = pass
            } label: {
                HStack(spacing: 12) {
                VStack(spacing: 1) {
                    Text(ODFormat.angle(pass.maxElevation, decimals: 0))
                        .font(.headline.monospacedDigit())
                    Text("MAX EL")
                        .font(.system(size: 8).weight(.semibold))
                        .foregroundStyle(ODTheme.muted)
                }
                .frame(width: 56)
                .padding(.vertical, 8)
                .background(qualityColor(score).opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                // Three short lines rather than two crowded ones: AOS (minute precision,
                // the detail sheet has seconds) with the countdown, the other-zone
                // clock with the score, then duration and direction. Every token is
                // single-line so nothing truncates or breaks mid-word at phone width.
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(listClock(pass.aos))
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .layoutPriority(1)
                        if isBest {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(ODTheme.warning)
                        }
                        Spacer(minLength: 4)
                        Text(relativeAOS(pass.aos))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(ODTheme.muted)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    HStack(spacing: 6) {
                        Text(ODFormat.secondaryClock(pass.aos))
                            .font(.caption2.monospacedDigit())
                            .lineLimit(1).minimumScaleFactor(0.8)
                        Spacer(minLength: 4)
                        Text("Q\(score)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(qualityColor(score))
                            .fixedSize()
                    }
                    .foregroundStyle(ODTheme.muted)
                    HStack(spacing: 14) {
                        Label(ODFormat.duration(pass.duration), systemImage: "clock")
                            .lineLimit(1).fixedSize()
                        Label("\(ODFormat.compass(pass.aosAzimuth))→\(ODFormat.compass(pass.losAzimuth))", systemImage: "arrow.left.and.right")
                            .lineLimit(1).fixedSize()
                        Spacer(minLength: 0)
                    }
                    // Explicit: inside this borderless button row the automatic
                    // label style resolved to icon-only, hiding the duration and
                    // direction text (1.1).
                    .labelStyle(.titleAndIcon)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ODTheme.muted)
                }
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.primary)

            if pass.aos > Date(), let satellite = store.selectedSatellite {
                PassAlarmButton(satellite: satellite, pass: pass,
                                observer: store.preferences.observer,
                                leadMinutes: store.preferences.passAlarmLeadMinutes ?? 10)
            } else {
                PassAlarmUnavailable()   // keep rows aligned
            }
        }
        .swipeActions(edge: .trailing) {
            Button {
                Task { await scheduleAlarm(pass) }
            } label: {
                Label("Alarm", systemImage: "bell.badge")
            }
            .tint(ODTheme.accent)
        }
    }

    /// A Moon window, laid out like a pass row but with no score, alarm or swipe
    /// action: those are satellite-only.
    private func moonRow(_ window: MoonWindow) -> some View {
        let upNow = window.isUp(at: Date())
        return HStack(spacing: 8) {
            Button {
                detailMoon = window
            } label: {
                HStack(spacing: 12) {
                    VStack(spacing: 1) {
                        Image(systemName: "moon.fill")
                            .font(.caption)
                            .foregroundStyle(.cyan)
                        Text(ODFormat.angle(window.maxElevation, decimals: 0))
                            .font(.headline.monospacedDigit())
                        Text("MOON")
                            .font(.system(size: 8).weight(.semibold))
                            .foregroundStyle(ODTheme.muted)
                    }
                    .frame(width: 56)
                    .padding(.vertical, 6)
                    .background(Color.cyan.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("Moonrise \(listClock(window.rise))")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .lineLimit(1).minimumScaleFactor(0.8)
                                .layoutPriority(1)
                            Spacer(minLength: 4)
                            Text(upNow ? String(localized: "up now") : relativeAOS(window.rise))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(upNow ? ODTheme.good : ODTheme.muted)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        Text("Peak \(ODFormat.angle(window.maxElevation, decimals: 0)) at \(ODFormat.primaryClock(window.peak)) · sets \(listClock(window.set))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(ODTheme.muted)
                            .lineLimit(1).minimumScaleFactor(0.7)
                        HStack(spacing: 14) {
                            Label(Self.hoursMinutes(window.duration), systemImage: "clock")
                                .lineLimit(1).fixedSize()
                            Label("\(ODFormat.compass(window.riseAzimuth))→\(ODFormat.compass(window.setAzimuth))", systemImage: "arrow.left.and.right")
                                .lineLimit(1).fixedSize()
                            Spacer(minLength: 0)
                        }
                        .labelStyle(.titleAndIcon)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(ODTheme.muted)
                    }
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.primary)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Shows Moon details")

            // Same width as the alarm button so the columns line up; no reminder for the Moon.
            Color.clear.frame(width: 30, height: 30).accessibilityHidden(true)
        }
    }

    // MARK: - Derived values

    /// The span the list covers: through the last listed pass when the list is
    /// capped, otherwise the whole search horizon.
    private var listCutoff: Date {
        if passes.count >= Self.maxPasses, let last = passes.last { return last.aos }
        return Date().addingTimeInterval(Self.searchDays * 86400)
    }

    /// Moon windows that haven't set yet and rise within the listed span.
    private var visibleMoonWindows: [MoonWindow] {
        guard showMoon else { return [] }
        let now = Date(), cutoff = listCutoff
        return moonWindows.filter { $0.set > now && $0.rise <= cutoff }
    }

    private func listRows(bestIndex: Int?) -> [PassListRow] {
        var rows = passes.enumerated().map { PassListRow.satellite($0.element, isBest: $0.offset == bestIndex) }
        rows += visibleMoonWindows.map { PassListRow.moon($0) }
        return rows.sorted { $0.sortDate < $1.sortDate }
    }

    private var moonRequest: MoonRequest? {
        guard showMoon else { return nil }
        let o = store.preferences.observer
        return MoonRequest(latitude: o.latitude, longitude: o.longitude,
                           altitudeMeters: o.altitudeMeters, minElevation: Double(minEl))
    }

    /// "5h 12m": Moon windows run for hours, so seconds would be noise.
    static func hoursMinutes(_ seconds: TimeInterval) -> String {
        let m = max(0, Int((seconds / 60).rounded()))
        return m >= 60 ? String(localized: "\(m / 60) h \(m % 60) min") : String(localized: "\(m) min")
    }

    private var bestPassIndex: Int? {
        guard !passes.isEmpty else { return nil }
        return passes.indices.max(by: { quality(passes[$0]) < quality(passes[$1]) })
    }

    /// Simple 0–100 pass-quality score weighting peak elevation over duration.
    private func quality(_ pass: PredictedPass) -> Int {
        let elevationFactor = min(1.0, max(0, pass.maxElevation) / 90.0)
        let durationFactor = min(1.0, pass.duration / 900.0)
        return Int((0.7 * elevationFactor + 0.3 * durationFactor) * 100)
    }

    private func qualityColor(_ score: Int) -> Color {
        score >= 70 ? ODTheme.good : (score >= 40 ? ODTheme.accent : ODTheme.muted)
    }

    /// Coarser the further out: "in 2d 13h" past a day, "in 5h 12m" past an hour,
    /// and the full "in 12m 34s" only for the imminent passes.
    private func relativeAOS(_ date: Date) -> String {
        let seconds = date.timeIntervalSinceNow
        guard seconds > 0 else { return String(localized: "in progress") }
        let minutes = Int(seconds) / 60
        if minutes >= 24 * 60 {
            return String(format: String(localized: "in %lldd %lldh"), Int64(minutes / 1440), Int64(minutes % 1440 / 60))
        }
        if minutes >= 60 {
            return String(format: String(localized: "in %lldh %lldm"), Int64(minutes / 60), Int64(minutes % 60))
        }
        return String(format: String(localized: "in %@"), ODFormat.duration(seconds))
    }

    /// "Nov 16 22:38 UTC" (or the local equivalent): the day in the display zone
    /// plus the zone-labeled clock, compact enough for one line in the list.
    private func listClock(_ date: Date) -> String {
        "\(listDay(date)) \(ODFormat.primaryClock(date))"
    }

    private func listDay(_ date: Date) -> String {
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? Locale.current.identifier)
        style.timeZone = ODFormat.displayTimeZone
        return date.formatted(style)
    }

    /// The list is capped at `maxPasses`, which for a low-orbit bird runs out well
    /// before the 10-day search horizon, so say what span is actually covered.
    private var listHeader: String {
        guard let last = passes.last else {
            return visibleMoonWindows.isEmpty ? "" : String(localized: "Moon · next 10 days")
        }
        if passes.count >= Self.maxPasses {
            return String(format: String(localized: "Next %lld passes · through %@"), Int64(passes.count), listDay(last.aos))
        }
        if passes.count == 1 { return String(localized: "1 pass · next 10 days") }
        return String(format: String(localized: "%lld passes · next 10 days"), Int64(passes.count))
    }

    private var taskKey: String {
        let o = store.preferences.observer
        return "\(store.selectedSatellite?.id ?? 0)-\(o.latitude)-\(o.longitude)-\(minEl)"
    }

    @MainActor
    private func scheduleAlarm(_ pass: PredictedPass) async {
        guard let satellite = store.selectedSatellite else { return }
        let lead = store.preferences.passAlarmLeadMinutes ?? 10
        do {
            try await PassAlarmService.schedule(pass: pass, satellite: satellite,
                                                observer: store.preferences.observer,
                                                leadMinutes: lead)
            alarmMessage = String(localized: "Alarm scheduled \(lead) min before \(ODFormat.utcShort.string(from: pass.aos)).")
        } catch {
            alarmMessage = error.localizedDescription
        }
    }

    @MainActor
    private func load() async {
        passes = []
        errorMessage = nil
        guard let satellite = store.selectedSatellite else { return }
        isLoading = true
        defer { isLoading = false }

        let observer = store.preferences.observer
        let minimum = Double(minEl)   // local mask for this screen only
        let cap = Self.maxPasses
        do {
            passes = try await Task.detached(priority: .userInitiated) {
                try OrbitPredictor.predictPasses(
                    satellite,
                    observer: observer,
                    minElevation: minimum,
                    maxCount: cap
                )
            }.value
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Moon windows for the current observer and mask, computed off the main actor.
    /// `.task(id:)` cancels a superseded run (and `detachedCancellable` forwards
    /// that to the worker); the guard drops any result whose inputs changed anyway.
    @MainActor
    private func loadMoon() async {
        guard let request = moonRequest else {
            moonGuard.invalidate()
            moonWindows = []
            return
        }
        let token = moonGuard.begin(request)
        let site = ObserverSite(name: "", latitude: request.latitude, longitude: request.longitude,
                                altitudeMeters: request.altitudeMeters)
        let start = Date()
        let horizon = Self.searchDays * 86400
        let windows = await detachedCancellable {
            MoonWindowFinder.windows(site: site, minElevation: request.minElevation,
                                     from: start, horizon: horizon)
        }
        guard !Task.isCancelled, let current = moonRequest,
              moonGuard.accepts(token, current: current) else { return }
        moonWindows = windows
    }
}

/// Inputs of a Moon rise/set computation (the stale-result key).
private struct MoonRequest: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    let altitudeMeters: Double
    let minElevation: Double
}

/// A row of the passes list: a satellite pass or a Moon window, kept distinct so
/// satellite-only actions can't be offered for the Moon.
private enum PassListRow: Identifiable {
    case satellite(PredictedPass, isBest: Bool)
    case moon(MoonWindow)

    var id: String {
        switch self {
        case .satellite(let pass, _): "sat-\(pass.id.timeIntervalSince1970)"
        case .moon(let window): "moon-\(window.rise.timeIntervalSince1970)"
        }
    }

    var sortDate: Date {
        switch self {
        case .satellite(let pass, _): pass.aos
        case .moon(let window): window.rise
        }
    }
}

/// The Moon now and the tapped rise/set window, with its sky track.
private struct MoonWindowDetailSheet: View {
    let window: MoonWindow
    let upcoming: [MoonWindow]
    let observer: ObserverSite
    @Environment(\.dismiss) private var dismiss
    @State private var path: [SkyPoint] = []

    /// The first window after this one, for "next rise/set".
    private var following: MoonWindow? {
        upcoming.filter { $0.rise > window.rise }.min { $0.rise < $1.rise }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        let look = FeatureEngine.moonTopocentricLook(site: observer, at: context.date)
                        let sky = FeatureEngine.sunMoon(site: observer, at: context.date)
                        VStack(spacing: 14) {
                            PolarSkyPlot(points: path,
                                         currentPoint: look.el >= 0
                                            ? SkyPoint(id: context.date, date: context.date, azimuth: look.az, elevation: look.el)
                                            : nil,
                                         minimumElevation: window.minElevation)
                                .frame(maxHeight: 460)
                                .padding()
                                .accessibilityLabel("Moon sky track")

                            SectionCard("Moon now") {
                                MetricRow("Azimuth", "\(ODFormat.compass(look.az)) \(ODFormat.angle(look.az, decimals: 0))")
                                MetricRow("Elevation", String(format: "%+.1f°", look.el))
                                MetricRow("Phase", String(localized: "\(sky.moonPhaseName) · \(Int((sky.moonIllumination * 100).rounded()))% lit"))
                                MetricRow("Distance", ODFormat.distance(sky.moonDistanceKm))
                            }
                            .padding(.horizontal)
                        }
                    }

                    SectionCard("Moon window") {
                        PassTimeRow(window.inProgressAtSearchStart ? String(localized: "Moon already up") : String(localized: "Moonrise"), window.rise, valueColor: ODTheme.good)
                        PassTimeRow(String(localized: "Peak"), window.peak)
                        PassTimeRow(String(localized: "Moonset"), window.set, valueColor: ODTheme.warning)
                        MetricRow(String(localized: "Above \(ODFormat.angle(window.minElevation, decimals: 0))"), PassesView.hoursMinutes(window.duration))
                        MetricRow("Maximum elevation", ODFormat.angle(window.maxElevation))
                        MetricRow("Rise azimuth", "\(ODFormat.compass(window.riseAzimuth)) \(ODFormat.angle(window.riseAzimuth, decimals: 0))")
                        MetricRow("Set azimuth", "\(ODFormat.compass(window.setAzimuth)) \(ODFormat.angle(window.setAzimuth, decimals: 0))")
                        if let following {
                            PassTimeRow(String(localized: "Next moonrise"), following.rise)
                            PassTimeRow(String(localized: "Next moonset"), following.set)
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.bottom, 24)
            }
            .navigationTitle("Moon")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                let window = window, observer = observer
                path = await detachedCancellable {
                    stride(from: window.rise.timeIntervalSinceReferenceDate,
                           through: window.set.timeIntervalSinceReferenceDate, by: 300).map { t in
                        let date = Date(timeIntervalSinceReferenceDate: t)
                        let look = FeatureEngine.moonTopocentricLook(site: observer, at: date)
                        return SkyPoint(id: date, date: date, azimuth: look.az, elevation: look.el)
                    }
                }
            }
        }
    }
}

/// Preloaded detail for a specific pass tapped in the list: its sky-track arc
/// and the pass timings/geometry.
private struct PassDetailSheet: View {
    let satellite: SatelliteRecord
    let pass: PredictedPass
    let observer: ObserverSite
    @Environment(\.dismiss) private var dismiss
    @State private var path: [SkyPoint] = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    PolarSkyPlot(points: path, minimumElevation: 0)
                        .frame(maxHeight: 460)
                        .padding()

                    SatelliteNoticeBanner(satellite: satellite)
                        .padding(.horizontal)

                    SectionCard("Pass") {
                        MetricRow("Satellite", satellite.name)
                        PassTimeRow(String(localized: "AOS"), pass.aos, valueColor: ODTheme.good)
                        PassTimeRow(String(localized: "TCA"), pass.tca)
                        PassTimeRow(String(localized: "LOS"), pass.los, valueColor: ODTheme.warning)
                        MetricRow("Duration", ODFormat.duration(pass.duration))
                        MetricRow("Maximum elevation", ODFormat.angle(pass.maxElevation))
                        MetricRow("AOS azimuth", "\(ODFormat.compass(pass.aosAzimuth)) \(ODFormat.angle(pass.aosAzimuth, decimals: 0))")
                        MetricRow("LOS azimuth", "\(ODFormat.compass(pass.losAzimuth)) \(ODFormat.angle(pass.losAzimuth, decimals: 0))")
                    }
                    .padding(.horizontal)
                }
                .padding(.bottom, 24)
            }
            .navigationTitle("Pass Detail")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                path = (try? await Task.detached(priority: .userInitiated) {
                    try OrbitPredictor.skyPath(satellite, observer: observer, pass: pass)
                }.value) ?? []
            }
        }
    }
}

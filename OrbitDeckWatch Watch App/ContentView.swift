import SwiftUI

/// The pass list: the satellites the iPhone plans for (auto-switch priorities, else
/// favorites), earliest first, with a live countdown on each row.
///
/// Performance: nothing here redraws on a fixed clock. Countdowns are timer text
/// (the system ticks them), the list redraws only when a pass rises or sets, and
/// the detail screen redraws only its live sky section, once a second, during the
/// pass. 1.2 (1) rebuilt the whole detail screen every second (with new date
/// formatters each time) and the whole list every minute, which made the app
/// sluggish on a real watch and could drop the detail screen mid-tap. Timer text
/// must not sit in a `List` (see `PassList`).
struct ContentView: View {
    @EnvironmentObject private var store: WatchStore

    var body: some View {
        NavigationStack {
            Group {
                if let payload = store.payload {
                    PassList(payload: payload, isRequesting: store.isRequesting) {
                        store.requestRefresh(force: true)
                    }
                } else {
                    EmptyStateView(hasPayload: false, isRequesting: store.isRequesting) {
                        store.requestRefresh(force: true)
                    }
                }
            }
            .navigationTitle("OrbitDeck")
            // Declared once, outside anything that redraws, so a pushed pass stays
            // pushed when the list updates underneath it.
            .navigationDestination(for: OrbitDeckWatchPayload.Pass.self) { pass in
                PassDetailView(pass: pass, utc: store.payload?.utc ?? true)
            }
        }
    }
}

extension OrbitDeckWatchPayload.Pass: Hashable {
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Redraws when a pass rises (its row switches to the LOS countdown) or sets (it
/// drops off the list), and at no other time.
private struct PassList: View {
    let payload: OrbitDeckWatchPayload
    let isRequesting: Bool
    let refresh: () -> Void

    var body: some View {
        TimelineView(PassEventSchedule(passes: payload.passes)) { context in
            let passes = payload.upcoming(at: context.date)
            if passes.isEmpty {
                EmptyStateView(hasPayload: true, isRequesting: isRequesting, refresh: refresh)
            } else {
                // A ScrollView, not a List: on watchOS a List re-measures its rows on
                // every frame while any row holds timer text, which kept the main
                // thread ~90% busy the whole time the app was open (1.2 builds 1–3).
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(passes) { pass in
                            NavigationLink(value: pass) {
                                PassRow(pass: pass, utc: payload.utc, drawnAt: context.date)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(.quaternary, in: .rect(cornerRadius: 14))
                                    .contentShape(.rect(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                        }
                        UpdatedFooter(payload: payload, isRequesting: isRequesting)
                            .padding(.top, 4)
                    }
                }
            }
        }
    }
}

/// The list's redraw times: the start, then each AOS and LOS still ahead. Built
/// only from the payload, never from `Date.now` in a view body. A schedule that
/// changes on every body pass makes the TimelineView restart on every redraw,
/// which kept the watch's main thread busy the whole time the app was open.
private struct PassEventSchedule: TimelineSchedule {
    let events: [Date]

    init(passes: [OrbitDeckWatchPayload.Pass]) {
        events = passes.flatMap { [$0.aos, $0.los] }.sorted()
    }

    func entries(from start: Date, mode: TimelineScheduleMode) -> [Date] {
        [start] + events.filter { $0 > start }
    }
}

// MARK: - Rows

private struct PassRow: View {
    let pass: OrbitDeckWatchPayload.Pass
    let utc: Bool
    /// When the list was last drawn (the timer's start; it counts down to its end).
    let drawnAt: Date

    private var inPass: Bool { pass.aos <= drawnAt }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(WatchFormat.shortName(pass.satellite))
                .font(.headline)
                .lineLimit(1)
            // "↗ 14:05Z · 54°" (rises at) or "↘ 14:16Z · 54°" (sets at) while up.
            HStack(spacing: 4) {
                Image(systemName: inPass ? "arrow.down.right" : "arrow.up.right")
                    .font(.caption2.weight(.bold))
                Text(WatchFormat.clock(inPass ? pass.los : pass.aos, utc: utc))
                Text("· \(Int(pass.maxElevation.rounded()))°")
                    .foregroundStyle(.secondary)
            }
            .font(.footnote.monospacedDigit())
            .lineLimit(1)
            // Timer text: the system updates it every second without redrawing the row.
            Text(timerInterval: drawnAt...max(drawnAt, inPass ? pass.los : pass.aos), countsDown: true)
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(inPass ? .orange : .green)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WatchFormat.spokenSummary(pass, utc: utc, inPass: inPass))
    }
}

private struct UpdatedFooter: View {
    let payload: OrbitDeckWatchPayload
    let isRequesting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !payload.siteName.isEmpty {
                Label(payload.siteName, systemImage: "location")
                    .lineLimit(1)
            }
            HStack(spacing: 4) {
                Text("Updated \(WatchFormat.clock(payload.generatedAt, utc: payload.utc))")
                if isRequesting { ProgressView().controlSize(.mini) }
            }
            Text(payload.priorities ? String(localized: "Auto-switch priorities") : String(localized: "Favorites"))
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
    }
}

private struct EmptyStateView: View {
    let hasPayload: Bool
    let isRequesting: Bool
    let refresh: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.title2)
                    .foregroundStyle(.cyan)
                Text(hasPayload ? String(localized: "No more planned passes") : String(localized: "No passes yet"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("Open OrbitDeck on your iPhone and mark favorite satellites. Their passes appear here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if isRequesting {
                    ProgressView()
                } else {
                    Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                }
            }
            .padding(.horizontal, 4)
        }
    }
}

// MARK: - Detail

/// One pass: countdown, the AOS / max / LOS facts, and during the pass a sky
/// plot that follows the satellite (interpolated from the iPhone's track).
/// Only the live section redraws, and only during the pass.
private struct PassDetailView: View {
    let pass: OrbitDeckWatchPayload.Pass
    let utc: Bool

    var body: some View {
        // During the pass everything fits on one screen (no scrolling with the
        // watch raised toward the sky); before AOS and after LOS it's a short list.
        TimelineView(PassSchedule(aos: pass.aos, los: pass.los)) { context in
            let now = context.date
            if pass.aos <= now, now < pass.los, let look = pass.look(at: now) {
                InPassScreen(pass: pass, look: look, now: now, utc: utc)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        // The title shows the short name; spell out the full one only when it differs.
                        if WatchFormat.shortName(pass.satellite) != pass.satellite {
                            Text(pass.satellite)
                                .font(.headline)
                                .lineLimit(2)
                        }
                        LiveSection(pass: pass, now: now)
                        Divider()
                        FactRow(title: "AOS", value: "\(WatchFormat.clock(pass.aos, utc: utc)) \(WatchFormat.compass(pass.aosAzimuth))")
                        FactRow(title: "Max el", value: String(localized: "\(Int(pass.maxElevation.rounded()))° at \(WatchFormat.clock(pass.tca, utc: utc))"))
                        FactRow(title: "LOS", value: "\(WatchFormat.clock(pass.los, utc: utc)) \(WatchFormat.compass(pass.losAzimuth))")
                        FactRow(title: "Pass length", value: WatchFormat.duration(pass.duration))
                    }
                }
            }
        }
        .navigationTitle(WatchFormat.shortName(pass.satellite))
    }
}

/// One screen during the pass: the LOS countdown in the navigation bar, the sky plot,
/// and a row under it with the live azimuth/elevation and the max elevation.
private struct InPassScreen: View {
    let pass: OrbitDeckWatchPayload.Pass
    let look: (azimuth: Double, elevation: Double)
    let now: Date
    let utc: Bool

    var body: some View {
        VStack(spacing: 4) {
            SkyPlot(pass: pass, look: look, now: now)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Its own row under the plot: nothing is drawn over the plot.
            HStack(alignment: .top) {
                Fact(title: "AZ", value: "\(Int(look.azimuth.rounded()))° \(WatchFormat.compass(look.azimuth))")
                Spacer(minLength: 4)
                Fact(title: "EL", value: "\(Int(look.elevation.rounded()))°", alignment: .center)
                Spacer(minLength: 4)
                Fact(title: "Max el", value: "\(Int(pass.maxElevation.rounded()))°", alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        // The LOS countdown sits in the navigation bar, beside the back button,
        // so the plot gets the rest of the screen.
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Text(timerInterval: now...pass.los, countsDown: true)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .accessibilityLabel("Sets at \(WatchFormat.spokenClock(pass.los, utc: utc))")
            }
        }
    }
}

/// Redraws at the draw time, at AOS, once a second during the pass (once a minute
/// with the wrist down / Always On), and at LOS — never before AOS or after LOS,
/// where the countdown is timer text that ticks by itself.
private struct PassSchedule: TimelineSchedule {
    let aos: Date
    let los: Date

    func entries(from start: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        let step: TimeInterval = mode == .lowFrequency ? 60 : 1
        var last: Date?
        return AnyIterator {
            guard let previous = last else { last = start; return start }
            let next: Date
            if previous < aos {
                next = aos
            } else if previous.addingTimeInterval(step) < los {
                next = previous.addingTimeInterval(step)
            } else if previous < los {
                next = los
            } else {
                return nil
            }
            last = next
            return next
        }
    }
}

/// Before AOS: the countdown; after LOS: "Pass ended".
private struct LiveSection: View {
    let pass: OrbitDeckWatchPayload.Pass
    let now: Date

    var body: some View {
        if now < pass.aos {
            VStack(alignment: .leading, spacing: 0) {
                Text("AOS in")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(timerInterval: now...pass.aos, countsDown: true)
                    .font(.title2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.green)
                    .lineLimit(1)
            }
        } else {
            Text("Pass ended").foregroundStyle(.secondary)
        }
    }
}

private struct Fact: View {
    let title: String
    let value: String
    var alignment: HorizontalAlignment = .leading

    var body: some View {
        VStack(alignment: alignment, spacing: 0) {
            Text(LocalizedStringKey(title)).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.body.monospacedDigit().weight(.semibold)).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// "AOS  14:05Z NE": label and value on one line when they fit, stacked otherwise.
private struct FactRow: View {
    let title: String
    let value: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(LocalizedStringKey(title)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(value).monospacedDigit().lineLimit(1)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(LocalizedStringKey(title)).foregroundStyle(.secondary)
                Text(value).monospacedDigit().lineLimit(1)
            }
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }
}

/// The sky plot, drawn in one Canvas pass: north up, horizon at the rim, zenith in
/// the center. Elevation rings at 0/30/60°, cardinal points and 30° azimuth ticks;
/// the track already flown solid, the rest dashed; AOS (green), max (white) and LOS
/// (red) markers; the satellite as a haloed dot with a line from the center.
private struct SkyPlot: View {
    let pass: OrbitDeckWatchPayload.Pass
    let look: (azimuth: Double, elevation: Double)
    let now: Date

    var body: some View {
        Canvas { context, size in
            let radius = min(size.width, size.height) / 2 - 9
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            func at(_ az: Double, _ el: Double) -> CGPoint { Self.point(az: az, el: el, center: center, radius: radius) }
            func ring(_ el: Double) -> Path {
                let r = radius * CGFloat((90 - el) / 90)
                return Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            }

            // Grid: horizon, 30° and 60° rings, cross-hairs, 30° ticks.
            context.fill(ring(0), with: .color(.white.opacity(0.06)))
            context.stroke(ring(0), with: .color(.gray.opacity(0.7)), lineWidth: 1)
            for el in [30.0, 60.0] {
                context.stroke(ring(el), with: .color(.gray.opacity(0.35)), style: StrokeStyle(lineWidth: 0.75, dash: [2, 2]))
            }
            var cross = Path()
            cross.move(to: at(0, 0)); cross.addLine(to: at(180, 0))
            cross.move(to: at(90, 0)); cross.addLine(to: at(270, 0))
            context.stroke(cross, with: .color(.gray.opacity(0.25)), lineWidth: 0.5)
            var ticks = Path()
            for az in stride(from: 0.0, to: 360, by: 30) where az.truncatingRemainder(dividingBy: 90) != 0 {
                ticks.move(to: at(az, 0)); ticks.addLine(to: at(az, 8))
            }
            context.stroke(ticks, with: .color(.gray.opacity(0.6)), lineWidth: 1)
            // Ring labels go on whichever diagonal stays farthest from the track.
            let trackAz = (0..<min(pass.trackAzimuths.count, pass.trackElevations.count))
                .map { Double(pass.trackAzimuths[$0]) / 10 }
            let labelAz = [45.0, 135, 225, 315].max { a, b in
                func clearance(_ az: Double) -> Double {
                    trackAz.map { abs((($0 - az).truncatingRemainder(dividingBy: 360) + 540)
                        .truncatingRemainder(dividingBy: 360) - 180) }.min() ?? 180
                }
                return clearance(a) < clearance(b)
            } ?? 45
            for el in [30.0, 60.0] {
                context.draw(Text("\(Int(el))").font(.system(size: 7)).foregroundStyle(.gray), at: at(labelAz, el))
            }
            for (label, az) in [("N", 0.0), ("E", 90), ("S", 180), ("W", 270)] {
                let r = radius + 5
                let a = az * .pi / 180
                context.draw(Text(Bundle.main.localizedString(forKey: "compass." + label, value: label, table: nil)).font(.system(size: 8, weight: .bold))
                                .foregroundStyle(label == "N" ? Color.red : Color.gray),
                             at: CGPoint(x: center.x + r * CGFloat(sin(a)), y: center.y - r * CGFloat(cos(a))))
            }

            // Track: split at the satellite's position into flown (solid) and to come (dashed).
            let count = min(pass.trackOffsets.count, pass.trackAzimuths.count, pass.trackElevations.count)
            guard count > 0 else { return }
            let t = now.timeIntervalSince(pass.aos)
            let samples = (0..<count).map { i in
                (t: Double(pass.trackOffsets[i]),
                 p: at(Double(pass.trackAzimuths[i]) / 10, Double(pass.trackElevations[i]) / 10),
                 el: Double(pass.trackElevations[i]) / 10)
            }
            let dot = at(look.azimuth, look.elevation)
            var flown = Path(), ahead = Path()
            flown.move(to: samples[0].p)
            for s in samples where s.t < t { flown.addLine(to: s.p) }
            flown.addLine(to: dot)
            ahead.move(to: dot)
            for s in samples where s.t >= t { ahead.addLine(to: s.p) }
            context.stroke(ahead, with: .color(.cyan.opacity(0.45)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [3, 3]))
            context.stroke(flown, with: .color(.cyan), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))

            // AOS, max and LOS markers.
            func marker(_ p: CGPoint, _ color: Color, _ size: CGFloat) {
                context.fill(Path(ellipseIn: CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)),
                             with: .color(color))
            }
            marker(samples[0].p, .green, 6)
            marker(samples[count - 1].p, .red, 6)
            if let top = samples.max(by: { $0.el < $1.el }) {
                var diamond = Path()
                diamond.move(to: CGPoint(x: top.p.x, y: top.p.y - 3.5))
                diamond.addLine(to: CGPoint(x: top.p.x + 3.5, y: top.p.y))
                diamond.addLine(to: CGPoint(x: top.p.x, y: top.p.y + 3.5))
                diamond.addLine(to: CGPoint(x: top.p.x - 3.5, y: top.p.y))
                diamond.closeSubpath()
                context.fill(diamond, with: .color(.white.opacity(0.85)))
            }

            // Where to point: a line from the zenith and the satellite with a halo.
            var pointer = Path()
            pointer.move(to: center); pointer.addLine(to: dot)
            context.stroke(pointer, with: .color(.orange.opacity(0.5)), lineWidth: 1)
            marker(dot, .orange.opacity(0.3), 16)
            marker(dot, .orange, 9)
            context.stroke(Path(ellipseIn: CGRect(x: dot.x - 4.5, y: dot.y - 4.5, width: 9, height: 9)),
                           with: .color(.white), lineWidth: 1)
        }
        .accessibilityElement()
        .accessibilityLabel("Satellite at azimuth \(Int(look.azimuth.rounded())) degrees, \(WatchFormat.spokenCompass(look.azimuth)), elevation \(Int(look.elevation.rounded())) degrees")
    }

    static func point(az: Double, el: Double, center: CGPoint, radius: CGFloat) -> CGPoint {
        let r = radius * CGFloat(max(0, min(90, 90 - el)) / 90)
        let a = az * .pi / 180
        return CGPoint(x: center.x + r * CGFloat(sin(a)), y: center.y - r * CGFloat(cos(a)))
    }
}

// MARK: - Formatting

@MainActor
enum WatchFormat {
    /// "ISS (ZARYA)" → "ISS", "AO-7_[U/v]" → "AO-7".
    static func shortName(_ name: String) -> String {
        let cut = name.firstIndex { $0 == "(" || $0 == "[" || $0 == "_" } ?? name.endIndex
        let short = name[..<cut].trimmingCharacters(in: .whitespaces)
        return short.isEmpty ? name : short
    }

    /// Built once: creating a DateFormatter is expensive, and 1.2 (1) built one
    /// for every time shown, on every redraw.
    private static let utcClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    /// "14:05Z", or the local short time ("2:05 PM") following the watch's settings.
    static func clock(_ date: Date, utc: Bool) -> String {
        utc ? utcClock.string(from: date) + "Z" : date.formatted(date: .omitted, time: .shortened)
    }

    static func spokenClock(_ date: Date, utc: Bool) -> String {
        utc ? utcClock.string(from: date) + " UTC" : date.formatted(date: .omitted, time: .shortened)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600 ? String(localized: "\(total / 3600)h \((total % 3600) / 60)m") : String(localized: "\(total / 60)m \(total % 60)s")
    }

    private static let points = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE",
                                 "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
    private static let spokenPoints = ["north", "north-northeast", "northeast", "east-northeast", "east",
                                       "east-southeast", "southeast", "south-southeast", "south",
                                       "south-southwest", "southwest", "west-southwest", "west",
                                       "west-northwest", "northwest", "north-northwest"]

    private static func index(_ azimuth: Double) -> Int {
        let deg = (azimuth.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        return Int(deg / 22.5 + 0.5) % 16
    }

    static func compass(_ azimuth: Double) -> String { Bundle.main.localizedString(forKey: "compass." + points[index(azimuth)], value: points[index(azimuth)], table: nil) }
    static func spokenCompass(_ azimuth: Double) -> String { Bundle.main.localizedString(forKey: "compass.spoken." + points[index(azimuth)], value: spokenPoints[index(azimuth)], table: nil) }

    static func spokenSummary(_ pass: OrbitDeckWatchPayload.Pass, utc: Bool, inPass: Bool) -> String {
        let timing = inPass
            ? String(localized: "overhead, sets at \(spokenClock(pass.los, utc: utc))")
            : String(localized: "rises at \(spokenClock(pass.aos, utc: utc)) in the \(spokenCompass(pass.aosAzimuth))")
        return String(localized: "\(pass.satellite), \(timing), maximum elevation \(Int(pass.maxElevation.rounded())) degrees")
    }
}

#Preview("Passes") {
    ContentView().environmentObject(WatchStore())
}

#if DEBUG
#Preview("Sample passes") {
    ContentView().environmentObject(WatchStore(preview: WatchStore.samplePayload()))
}

#Preview("Sky plot") {
    let pass = WatchStore.samplePayload().passes[0]
    let now = Date.now
    SkyPlot(pass: pass, look: pass.look(at: now) ?? (0, 0), now: now)
        .aspectRatio(1, contentMode: .fit)
}

#Preview("Pass in progress") {
    NavigationStack { PassDetailView(pass: WatchStore.samplePayload().passes[0], utc: true) }
}
#endif

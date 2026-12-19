import SwiftUI

/// The pass list: the satellites the iPhone plans for (auto-switch priorities, else
/// favorites), earliest first, with a live countdown on each row.
struct ContentView: View {
    @EnvironmentObject private var store: WatchStore

    var body: some View {
        NavigationStack {
            // Redraw each minute so passes drop off the list as they set (the
            // countdowns themselves are timer text and tick on their own).
            TimelineView(.everyMinute) { context in
                content(at: context.date)
            }
            .navigationTitle("OrbitDeck")
        }
    }

    @ViewBuilder
    private func content(at now: Date) -> some View {
        if let payload = store.payload, !payload.upcoming(at: now).isEmpty {
            List {
                ForEach(payload.upcoming(at: now)) { pass in
                    NavigationLink(value: pass) {
                        PassRow(pass: pass, utc: payload.utc, now: now)
                    }
                }
                Section {
                    UpdatedFooter(payload: payload, isRequesting: store.isRequesting)
                }
            }
            .navigationDestination(for: OrbitDeckWatchPayload.Pass.self) { pass in
                PassDetailView(pass: pass, utc: payload.utc)
            }
        } else {
            EmptyStateView(hasPayload: store.payload != nil, isRequesting: store.isRequesting) {
                store.requestRefresh()
            }
        }
    }
}

extension OrbitDeckWatchPayload.Pass: Hashable {
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

// MARK: - Rows

private struct PassRow: View {
    let pass: OrbitDeckWatchPayload.Pass
    let utc: Bool
    let now: Date

    private var inPass: Bool { pass.aos <= now }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(WatchFormat.shortName(pass.satellite))
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            // "↑ 14:05Z · 54°" (rising at) or "↓ 14:16Z" while up.
            HStack(spacing: 4) {
                Image(systemName: inPass ? "arrow.down.right" : "arrow.up.right")
                    .font(.caption2.weight(.bold))
                Text(WatchFormat.clock(inPass ? pass.los : pass.aos, utc: utc))
                Text("· \(Int(pass.maxElevation.rounded()))°")
                    .foregroundStyle(.secondary)
            }
            .font(.footnote.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            Text(timerInterval: now...max(now, inPass ? pass.los : pass.aos), countsDown: true)
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(inPass ? .orange : .green)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WatchFormat.spokenSummary(pass, utc: utc, now: now))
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
            Text(payload.priorities ? "Auto-switch priorities" : "Favorites")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .listRowBackground(Color.clear)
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
                Text(hasPayload ? "No more planned passes" : "No passes yet")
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
/// pointer that follows the satellite (interpolated from the iPhone's track).
private struct PassDetailView: View {
    let pass: OrbitDeckWatchPayload.Pass
    let utc: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = context.date
            let inPass = pass.aos <= now && now < pass.los
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    // The title shows the short name; spell out the full one only when it differs.
                    if WatchFormat.shortName(pass.satellite) != pass.satellite {
                        Text(pass.satellite)
                            .font(.headline)
                            .lineLimit(2)
                    }
                    if now < pass.los {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(inPass ? "LOS in" : "AOS in")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(timerInterval: now...(inPass ? pass.los : pass.aos), countsDown: true)
                                .font(.title2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(inPass ? .orange : .green)
                                .lineLimit(1)
                        }
                    } else {
                        Text("Pass ended").foregroundStyle(.secondary)
                    }
                    if inPass, let look = pass.look(at: now) {
                        SkyPointer(pass: pass, look: look)
                            .frame(maxWidth: .infinity)
                            .frame(height: 110)
                        HStack {
                            Fact(title: "AZ", value: "\(Int(look.azimuth.rounded()))° \(WatchFormat.compass(look.azimuth))")
                            Spacer(minLength: 4)
                            Fact(title: "EL", value: "\(Int(look.elevation.rounded()))°", alignment: .trailing)
                        }
                    }
                    Divider()
                    FactRow(title: "AOS", value: "\(WatchFormat.clock(pass.aos, utc: utc)) \(WatchFormat.compass(pass.aosAzimuth))")
                    FactRow(title: "Max", value: "\(Int(pass.maxElevation.rounded()))° at \(WatchFormat.clock(pass.tca, utc: utc))")
                    FactRow(title: "LOS", value: "\(WatchFormat.clock(pass.los, utc: utc)) \(WatchFormat.compass(pass.losAzimuth))")
                    FactRow(title: "Length", value: WatchFormat.duration(pass.duration))
                }
            }
        }
        .navigationTitle(WatchFormat.shortName(pass.satellite))
    }
}

private struct Fact: View {
    let title: String
    let value: String
    var alignment: HorizontalAlignment = .leading

    var body: some View {
        VStack(alignment: alignment, spacing: 0) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.body.monospacedDigit().weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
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
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(value).monospacedDigit().lineLimit(1)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(title).foregroundStyle(.secondary)
                Text(value).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            }
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }
}

/// A small sky plot: north up, horizon at the rim, zenith in the center; the pass
/// track and a dot where the satellite is now.
private struct SkyPointer: View {
    let pass: OrbitDeckWatchPayload.Pass
    let look: (azimuth: Double, elevation: Double)

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let radius = size / 2 - 6
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                Circle().stroke(.secondary.opacity(0.5), lineWidth: 1)
                    .frame(width: radius * 2, height: radius * 2)
                Circle().stroke(.secondary.opacity(0.25), lineWidth: 1)
                    .frame(width: radius, height: radius)
                Text("N").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                    .position(x: center.x, y: center.y - radius - 1)
                Path { path in
                    let count = min(pass.trackOffsets.count, pass.trackAzimuths.count, pass.trackElevations.count)
                    for i in 0..<count {
                        let p = Self.point(az: Double(pass.trackAzimuths[i]) / 10,
                                           el: Double(pass.trackElevations[i]) / 10,
                                           center: center, radius: radius)
                        if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                    }
                }
                .stroke(.cyan.opacity(0.6), lineWidth: 2)
                Circle()
                    .fill(.orange)
                    .frame(width: 10, height: 10)
                    .position(Self.point(az: look.azimuth, el: look.elevation, center: center, radius: radius))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Satellite at azimuth \(Int(look.azimuth.rounded())) degrees, \(WatchFormat.spokenCompass(look.azimuth)), elevation \(Int(look.elevation.rounded())) degrees")
    }

    static func point(az: Double, el: Double, center: CGPoint, radius: CGFloat) -> CGPoint {
        let r = radius * CGFloat(max(0, min(90, 90 - el)) / 90)
        let a = az * .pi / 180
        return CGPoint(x: center.x + r * CGFloat(sin(a)), y: center.y - r * CGFloat(cos(a)))
    }
}

// MARK: - Formatting

enum WatchFormat {
    /// "ISS (ZARYA)" → "ISS", "AO-7_[U/v]" → "AO-7".
    static func shortName(_ name: String) -> String {
        let cut = name.firstIndex { $0 == "(" || $0 == "[" || $0 == "_" } ?? name.endIndex
        let short = name[..<cut].trimmingCharacters(in: .whitespaces)
        return short.isEmpty ? name : short
    }

    static func clock(_ date: Date, utc: Bool) -> String {
        let formatter = DateFormatter()
        if utc {
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "HH:mm'Z'"
        } else {
            formatter.timeStyle = .short
        }
        return formatter.string(from: date)
    }

    static func spokenClock(_ date: Date, utc: Bool) -> String {
        guard utc else { return clock(date, utc: false) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date) + " UTC"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600 ? "\(total / 3600)h \((total % 3600) / 60)m" : "\(total / 60)m \(total % 60)s"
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

    static func compass(_ azimuth: Double) -> String { points[index(azimuth)] }
    static func spokenCompass(_ azimuth: Double) -> String { spokenPoints[index(azimuth)] }

    static func spokenSummary(_ pass: OrbitDeckWatchPayload.Pass, utc: Bool, now: Date) -> String {
        let timing = pass.aos <= now
            ? "overhead, sets at \(spokenClock(pass.los, utc: utc))"
            : "rises at \(spokenClock(pass.aos, utc: utc)) in the \(spokenCompass(pass.aosAzimuth))"
        return "\(pass.satellite), \(timing), maximum elevation \(Int(pass.maxElevation.rounded())) degrees"
    }
}

#Preview("Passes") {
    ContentView().environmentObject(WatchStore())
}

#if DEBUG
/// Sample passes for previews: one in progress (sky plot live) and three upcoming.
private enum PreviewData {
    static func pass(_ name: String, norad: UInt, aosIn minutes: Double, length: Double,
                     maxEl: Double, from az0: Double, to az1: Double) -> OrbitDeckWatchPayload.Pass {
        let aos = Date().addingTimeInterval(minutes * 60)
        let steps = 20
        let offsets = (0...steps).map { Int(length * 60 * Double($0) / Double(steps)) }
        let az = (0...steps).map { Int(((az0 + (az1 - az0) * Double($0) / Double(steps)) * 10).rounded()) }
        let el = (0...steps).map { Int((sin(Double.pi * Double($0) / Double(steps)) * maxEl * 10).rounded()) }
        return OrbitDeckWatchPayload.Pass(
            satellite: name, norad: norad, aos: aos, tca: aos.addingTimeInterval(length * 30),
            los: aos.addingTimeInterval(length * 60), maxElevation: maxEl, aosAzimuth: az0, losAzimuth: az1,
            trackOffsets: offsets, trackAzimuths: az, trackElevations: el)
    }

    static let payload = OrbitDeckWatchPayload(
        generatedAt: Date(), siteName: "Home", utc: true, priorities: false,
        passes: [
            pass("SO-50", norad: 27607, aosIn: -4, length: 12, maxEl: 48, from: 200, to: 30),
            pass("ISS (ZARYA)", norad: 25544, aosIn: 23, length: 10, maxEl: 72, from: 300, to: 120),
            pass("TEVEL2-9 (RADFXSAT-2)", norad: 99001, aosIn: 61, length: 13, maxEl: 18, from: 10, to: 160),
            pass("AO-91", norad: 43017, aosIn: 140, length: 14, maxEl: 35, from: 160, to: 340),
        ])
}

#Preview("Sample passes") {
    ContentView().environmentObject(WatchStore(preview: PreviewData.payload))
}

#Preview("Pass in progress") {
    NavigationStack { PassDetailView(pass: PreviewData.payload.passes[0], utc: true) }
}
#endif

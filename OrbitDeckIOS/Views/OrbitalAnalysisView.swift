import SwiftUI

struct OrbitalAnalysisView: View {
    @EnvironmentObject private var store: OrbitStore
    @State private var tab: AnalysisTab = .live
    @State private var crossings: [(Date, Double)] = []
    @State private var crossingsLoading = false
    @State private var selectedTransponderID: String?

    private enum AnalysisTab: String, CaseIterable, Identifiable {
        case live = "Live", elements = "Elements", nodal = "Nodal", doppler = "Doppler"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            SelectedSatelliteHeader()
            if let satellite = store.selectedSatellite {
                Picker("Page", selection: $tab) {
                    ForEach(AnalysisTab.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                // Geometry and Doppler change continuously, so refresh them every
                // second to match the other live screens; the static Elements/Nodal
                // pages only need the slower cadence.
                TimelineView(.periodic(from: .now, by: (tab == .live || tab == .doppler) ? 1 : 5)) { context in
                    ScrollView {
                        VStack(spacing: 14) {
                            page(satellite: satellite, at: context.date)
                        }
                        // The app's standard card inset from the screen edges.
                        .padding(.horizontal)
                        .padding(.vertical, 14)
                    }
                }
            } else {
                LoadingOrError(isLoading: store.isRefreshingGP, error: store.lastError, emptyText: String(localized: "No satellite selected"))
            }
        }
        .task { if tab == .nodal { await loadCrossings() } }
        // `.task(id:)` does not reliably re-fire when `tab` (local Picker state)
        // changes in this view, so trigger the nodal load from an explicit onChange.
        .onChange(of: tab) { _, _ in if tab == .nodal { Task { await loadCrossings() } } }
        .onChange(of: store.preferences.selectedNorad) { _, _ in
            selectedTransponderID = nil
            if tab == .nodal { Task { await loadCrossings() } }
        }
    }

    private func selectedTransponder(_ satellite: SatelliteRecord) -> TransponderRecord? {
        satellite.transponders.first { $0.id == selectedTransponderID } ?? satellite.transponders.first
    }

    private var nodalKey: String {
        "\(tab.rawValue)-\(store.selectedSatellite?.id ?? 0)-\(store.preferences.observer.latitude)"
    }

    @ViewBuilder
    private func page(satellite: SatelliteRecord, at date: Date) -> some View {
        let look = try? OrbitPredictor.look(satellite, observer: store.preferences.observer, at: date)
        switch tab {
        case .live:
            SectionCard("Current geometry") {
                if let look {
                    MetricRow("Azimuth", "\(ODFormat.angle(look.azimuth))  \(ODFormat.compass(look.azimuth))")
                    MetricRow("Elevation", ODFormat.angle(look.elevation), valueColor: look.elevation >= 0 ? ODTheme.good : ODTheme.muted)
                    MetricRow("Range", ODFormat.distance(look.rangeKm))
                    MetricRow("Range rate", ODFormat.velocity(look.rangeRateKmS))
                    MetricRow("Sub-satellite latitude", String(format: "%+.4f°", look.subLatitude))
                    MetricRow("Sub-satellite longitude", String(format: "%+.4f°", look.subLongitude))
                    MetricRow("Altitude", ODFormat.units(String(format: "%.1f km", look.altitudeKm)))
                    MetricRow("Footprint diameter", ODFormat.units(String(format: "%.0f km", look.footprintRadiusKm * 2)))
                    MetricRow("Beta angle", String(format: "%+.2f°", look.betaAngleDeg))
                    MetricRow("Illumination", look.sunlit ? String(localized: "Sunlit") : String(localized: "Eclipsed"), valueColor: look.sunlit ? ODTheme.warning : ODTheme.muted)
                    let eclFrac = LearnMath.eclipseFraction(altitudeKm: look.altitudeKm, betaDeg: look.betaAngleDeg)
                    MetricRow("Eclipse per orbit", eclFrac <= 0 ? String(localized: "0% — continuous sun") : String(format: String(localized: "%.1f%% of orbit"), eclFrac * 100),
                              valueColor: eclFrac <= 0 ? ODTheme.good : ODTheme.muted)
                } else {
                    Text("Propagation unavailable for the selected element set.").foregroundStyle(ODTheme.warning)
                }
            }
        case .elements:
            let j2 = LearnMath.j2Rates(meanMotionRevDay: satellite.meanMotionRevPerDay,
                                       inclinationDeg: satellite.inclinationDeg,
                                       eccentricity: satellite.eccentricity)
            let decay = LearnMath.decayEstimate(meanMotion: satellite.meanMotionRevPerDay,
                                                eccentricity: satellite.eccentricity,
                                                bstar: satellite.bstar)
            SectionCard("Mean elements") {
                MetricRow("Epoch", ODFormat.utc.string(from: satellite.epoch))
                MetricRow("Element age", String(format: String(localized: "%.2f days"), satellite.elementAgeDays))
                MetricRow("Inclination", ODFormat.angle(satellite.inclinationDeg, decimals: 4))
                MetricRow("RAAN", ODFormat.angle(satellite.raanDeg, decimals: 4))
                MetricRow("Eccentricity", String(format: "%.7f", satellite.eccentricity))
                MetricRow("Argument of perigee", ODFormat.angle(satellite.argumentOfPerigeeDeg, decimals: 4))
                MetricRow("Mean anomaly", ODFormat.angle(satellite.meanAnomalyDeg, decimals: 4))
                MetricRow("Mean motion", String(format: String(localized: "%.8f rev/day"), satellite.meanMotionRevPerDay))
                MetricRow("Period", String(format: String(localized: "%.3f min"), satellite.periodMinutes))
            }
            SectionCard("Element set & launch") {
                let trust = FeatureEngine.elementTrust(satellite)
                MetricRow("Element set #", satellite.elements.tleNumber > 0 ? "\(satellite.elements.tleNumber)" : "—")
                MetricRow("Rev at epoch", satellite.elements.revNumber > 0 ? "\(satellite.elements.revNumber)" : "—")
                MetricRow("Epoch age", ageLabel(satellite.elementAgeDays) + " · " + trust.level,
                          valueColor: trust.ageDays <= 3 ? ODTheme.good : (trust.ageDays <= 7 ? .primary : ODTheme.warning))
                Text(trust.note).font(.caption).foregroundStyle(ODTheme.muted)
                MetricRow("International designator", satellite.internationalDesignator.isEmpty ? "—" : satellite.internationalDesignator)
                if let prefix = Self.launchPrefix(satellite.internationalDesignator) {
                    let siblings = store.satellites
                        .filter { $0.id != satellite.id && Self.launchPrefix($0.internationalDesignator) == prefix }
                        .sorted { $0.internationalDesignator < $1.internationalDesignator }
                    MetricRow("Launch siblings", String(localized: "\(siblings.count) in catalog"))
                    ForEach(siblings.prefix(40)) { sib in
                        HStack {
                            Text(sib.name).lineLimit(1)
                            Spacer()
                            Text(verbatim: "\(sib.internationalDesignator) · \(sib.id)")
                                .font(.caption.monospaced()).foregroundStyle(ODTheme.muted)
                        }
                        .font(.callout)
                    }
                    if siblings.count > 40 { Text("…and \(siblings.count - 40) more").font(.caption).foregroundStyle(ODTheme.muted) }
                    Text("Objects sharing launch \(prefix) in the loaded catalog only. A broad source (e.g. CelesTrak Active Satellites or Last 30 Days' Launches) lists more of the same launch.")
                        .font(.caption).foregroundStyle(ODTheme.muted)
                }
            }
            SectionCard("Derived orbit") {
                MetricRow("Semi-major axis", ODFormat.units(String(format: "%.1f km", satellite.semiMajorAxisKm)))
                MetricRow("Perigee", ODFormat.units(String(format: "%.1f km", satellite.perigeeKm)))
                MetricRow("Apogee", ODFormat.units(String(format: "%.1f km", satellite.apogeeKm)))
                MetricRow("J2 node regression", String(format: String(localized: "%+.4f°/day"), j2.nodeDegDay))
                MetricRow("J2 perigee precession", String(format: String(localized: "%+.4f°/day"), j2.perigeeDegDay))
                MetricRow("B* drag term", String(format: "%.4e (1/R⊕)", satellite.bstar))
                // Sun-synchronous orbits precess ~+0.9856°/day to track the Sun.
                let sunSync = abs(j2.nodeDegDay - 0.98565) < 0.10
                MetricRow("Sun-synchronous", sunSync ? String(localized: "Yes") : String(localized: "No"),
                          valueColor: sunSync ? ODTheme.good : ODTheme.muted)
                if sunSync {
                    let ltan = FeatureEngine.localTimeOfAscendingNode(raanDeg: satellite.raanDeg, at: satellite.epoch)
                    let hh = Int(ltan), mm = Int((ltan - Double(Int(ltan))) * 60)
                    MetricRow("LTAN", String(format: String(localized: "%02d:%02d local"), hh, mm))
                }
                if decay.days >= 0 {
                    MetricRow("B* lifetime estimate", decayLabel(decay.days))
                    MetricRow("Decay anchor", decay.source)
                } else {
                    MetricRow("B* lifetime estimate", String(localized: "No usable drag estimate"))
                }
            }
        case .nodal:
            // Northern QTHs use the ascending node; southern QTHs the descending node.
            let ascendingNodes = store.preferences.observer.latitude >= 0
            SectionCard(ascendingNodes ? String(localized: "Ascending equator crossings") : String(localized: "Descending equator crossings")) {
                if crossingsLoading {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if crossings.isEmpty {
                    Text("No equator crossings found in the next ~12 orbits.").font(.caption).foregroundStyle(ODTheme.muted)
                } else {
                    // Column headings carry "longitude", so each row is just the
                    // stamp and the angle and fits on one line.
                    HStack {
                        Text("Time")
                        Spacer()
                        Text("Longitude")
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(ODTheme.muted)
                    ForEach(Array(crossings.prefix(16).enumerated()), id: \.offset) { _, crossing in
                        HStack(alignment: .firstTextBaseline) {
                            Text(ODFormat.utc.string(from: crossing.0))
                                .font(.callout.monospacedDigit())
                                .lineLimit(1).minimumScaleFactor(0.7)
                            Spacer(minLength: 8)
                            Text(String(format: "%+.2f°", crossing.1))
                                .font(.system(.body, design: .monospaced))
                                .lineLimit(1).fixedSize()
                        }
                    }
                }
            }
        case .doppler:
            SectionCard("Live Doppler") {
                if let transponder = selectedTransponder(satellite), let look {
                    if satellite.transponders.count > 1 {
                        // Labeled like a MetricRow so the menu sits on the value
                        // column instead of floating indented under the title.
                        AdaptiveMenuRow {
                            Text("Transponder").foregroundStyle(ODTheme.muted)
                        } control: {
                            TransponderPicker(transponders: satellite.transponders, selection: $selectedTransponderID)
                                .equatable()
                                .labelsHidden()
                        }
                    }
                    let cal = store.downlinkCalibrationHz(for: satellite.id, transponder: transponder.id, invert: transponder.invert)
                    // Calibrated dials for the tune readouts; the uncalibrated pair
                    // gives the true Doppler shift shown on the Doppler (DN/UP) rows.
                    let corrected = OrbitPredictor.dopplerFrequencies(downlinkHz: transponder.downlinkCenter, uplinkHz: transponder.uplinkCenter, rangeRateKmS: look.rangeRateKmS,
                                                                      downlinkCalibrationHz: cal, uplinkCalibrationHz: 0)
                    let trueShift = OrbitPredictor.dopplerFrequencies(downlinkHz: transponder.downlinkCenter, uplinkHz: transponder.uplinkCenter, rangeRateKmS: look.rangeRateKmS)
                    MetricRow("Downlink", ODFormat.frequency(transponder.downlinkCenter))
                    MetricRow("RX (tune)", ODFormat.frequency(corrected.rx), valueColor: ODTheme.good)
                    MetricRow("Doppler (DN)", String(format: "%+lld Hz", trueShift.rx - transponder.downlinkCenter))
                    if transponder.uplinkCenter > 0 {
                        MetricRow("Uplink", ODFormat.frequency(transponder.uplinkCenter))
                        MetricRow("TX (tune)", ODFormat.frequency(corrected.tx), valueColor: ODTheme.warning)
                        MetricRow("Doppler (UP)", String(format: "%+lld Hz", trueShift.tx - transponder.uplinkCenter))
                    }
                    if cal != 0 {
                        Label("Includes your calibration for this satellite.", systemImage: "tuningfork")
                            .font(.caption2).foregroundStyle(ODTheme.muted)
                    }
                } else {
                    Text(satellite.transponders.isEmpty
                         ? String(localized: "No transponder data for this satellite. Cache the SatNOGS database from Home or Satellites, or add a manual transponder.")
                         : String(localized: "Propagation unavailable."))
                        .foregroundStyle(ODTheme.muted)
                }
            }
        }
    }

    @MainActor
    private func loadCrossings() async {
        guard let satellite = store.selectedSatellite else { crossings = []; return }
        crossingsLoading = crossings.isEmpty
        let start = Date()
        let end = start.addingTimeInterval(max(90, satellite.periodMinutes) * 60 * 12)
        // Southern-hemisphere stations reference the descending node.
        let ascending = store.preferences.observer.latitude >= 0
        do {
            crossings = try await Task.detached(priority: .userInitiated) {
                try OrbitPredictor.equatorCrossings(satellite, from: start, to: end, ascending: ascending)
            }.value
        } catch {
            crossings = []
        }
        crossingsLoading = false
    }

    /// Launch part of an international designator: "2024-123A" → "2024-123";
    /// TLE-style "24123A" → "2024-123". Nil when unrecognizable.
    static func launchPrefix(_ designator: String) -> String? {
        let d = designator.trimmingCharacters(in: .whitespaces).uppercased()
        let chars = Array(d)
        if chars.count >= 8, chars[4] == "-", chars[0..<4].allSatisfy(\.isNumber), chars[5..<8].allSatisfy(\.isNumber) {
            return String(chars[0..<8])
        }
        if chars.count >= 5, chars[0..<5].allSatisfy(\.isNumber), let yy = Int(String(chars[0..<2])) {
            return String(format: "%04d-%@", yy < 57 ? 2000 + yy : 1900 + yy, String(chars[2..<5]))
        }
        return nil
    }

    private func ageLabel(_ days: Double) -> String {
        days < 1 ? String(format: String(localized: "%.1f h"), days * 24) : String(format: String(localized: "%.2f days"), days)
    }

    private func decayLabel(_ days: Double) -> String {
        if days.isInfinite { return String(localized: "Effectively stable") }
        if days < 1 { return String(localized: "< 1 day") }
        if days < 365.25 { return String(format: String(localized: "%.0f days"), days) }
        return String(format: String(localized: "%.1f years"), days / 365.25)
    }
}

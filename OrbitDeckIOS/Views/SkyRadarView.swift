import SwiftUI

private struct RadarBlip: Identifiable, Sendable {
    let id: UInt
    let name: String
    let azimuth: Double
    let elevation: Double
}

/// Live all-sky radar: every catalog satellite currently above the horizon,
/// plotted on an azimuth/elevation polar chart and listed below.
struct SkyRadarView: View {
    @EnvironmentObject private var store: OrbitStore

    var body: some View {
        // Recompute every second on the TimelineView tick (the reliable live-update
        // path on-device); the all-satellite look-angle scan is cheap enough to run
        // synchronously here.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let blips = computeBlips(at: context.date)
            let palette = store.satellitePalette
            // The navigation bar already titles the screen; the shared header shows
            // the active satellite instead, so tapping a row visibly switches it.
            VStack(spacing: 0) {
                SelectedSatelliteHeader()
                GeometryReader { geo in
                    // Size the radar to the space actually available: full width in
                    // portrait, and beside the list in landscape, where a width-sized
                    // square would run far off the bottom of the screen.
                    if geo.size.width > geo.size.height {
                        let side = max(120, min(geo.size.height - 32, geo.size.width * 0.55))
                        HStack(alignment: .top, spacing: 0) {
                            radar(blips, palette: palette)
                                .frame(width: side, height: side)
                                .padding()
                            ScrollView {
                                blipList(blips, palette: palette)
                                    .padding(.vertical)
                            }
                        }
                    } else {
                        let side = max(120, min(geo.size.width - 32, geo.size.height - 32))
                        ScrollView {
                            VStack(spacing: 14) {
                                radar(blips, palette: palette)
                                    .frame(width: side, height: side)
                                    .padding(.top)
                                blipList(blips, palette: palette)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 24)
                        }
                    }
                }
            }
        }
    }

    /// The above-horizon satellites; tapping one makes it the active satellite,
    /// which is marked here (scope icon, accent, bold) as well as in the header.
    @ViewBuilder
    private func blipList(_ blips: [RadarBlip], palette: SatellitePalette) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(blips.count) above horizon")
                .font(.caption.monospacedDigit())
                .foregroundStyle(ODTheme.muted)
                .padding(.bottom, 6)
            if blips.isEmpty {
                Text("No catalog satellites are above the horizon right now.")
                    .font(.caption).foregroundStyle(ODTheme.muted)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(blips) { blip in
                        let selected = blip.id == store.selectedSatellite?.id
                        Button { store.select(blip.id) } label: {
                            HStack {
                                Circle()
                                    .fill(palette.color(blip.id))
                                    .frame(width: 8, height: 8)
                                    .overlay { if selected { Circle().stroke(.white, lineWidth: 1.5).padding(-2) } }
                                Text(blip.name)
                                    .fontWeight(selected ? .bold : .regular)
                                    .foregroundStyle(selected ? ODTheme.accent : .primary)
                                    .lineLimit(1)
                                if selected {
                                    Image(systemName: "scope")
                                        .font(.caption)
                                        .foregroundStyle(ODTheme.accent)
                                }
                                Spacer()
                                Text("el \(ODFormat.angle(blip.elevation)) · \(ODFormat.compass(blip.azimuth)) \(ODFormat.angle(blip.azimuth, decimals: 0))")
                                    .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.muted)
                                    .lineLimit(1).fixedSize()
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        Divider()
                    }
                }
            }
        }
        .padding(.horizontal)
    }

    private func computeBlips(at date: Date) -> [RadarBlip] {
        let observer = store.preferences.observer
        var output: [RadarBlip] = []
        for satellite in store.satellites {
            if let look = try? OrbitPredictor.look(satellite, observer: observer, at: date), look.elevation >= 0 {
                output.append(RadarBlip(id: satellite.id, name: satellite.name, azimuth: look.azimuth, elevation: look.elevation))
            }
        }
        return output.sorted { $0.elevation > $1.elevation }
    }

    private func radar(_ blips: [RadarBlip], palette: SatellitePalette) -> some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            // Leave room for the compass letters inside the panel edge.
            let outer = max(1, side / 2 - 30)

            for elevation in stride(from: 0.0, through: 90.0, by: 30.0) {
                let r = outer * (90 - elevation) / 90
                context.stroke(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)),
                               with: .color(ODTheme.grid), lineWidth: elevation == 0 ? 1.5 : 0.8)
            }
            var cross = Path()
            cross.move(to: CGPoint(x: center.x, y: center.y - outer)); cross.addLine(to: CGPoint(x: center.x, y: center.y + outer))
            cross.move(to: CGPoint(x: center.x - outer, y: center.y)); cross.addLine(to: CGPoint(x: center.x + outer, y: center.y))
            context.stroke(cross, with: .color(ODTheme.grid.opacity(0.8)), lineWidth: 0.7)

            // Track occupied label rectangles so crowded blips don't stack names.
            var placedLabels: [CGRect] = []
            func placeLabel(_ resolved: GraphicsContext.ResolvedText, near anchorPoint: CGPoint) -> CGPoint {
                let size = resolved.measure(in: CGSize(width: 240, height: 40))
                let candidates: [CGPoint] = [
                    anchorPoint,
                    CGPoint(x: anchorPoint.x, y: anchorPoint.y - 10),
                    CGPoint(x: anchorPoint.x, y: anchorPoint.y + 10),
                    CGPoint(x: anchorPoint.x, y: anchorPoint.y - 20),
                    CGPoint(x: anchorPoint.x, y: anchorPoint.y + 20)
                ]
                for candidate in candidates {
                    let rect = CGRect(x: candidate.x - size.width / 2, y: candidate.y - size.height / 2,
                                      width: size.width, height: size.height)
                    if !placedLabels.contains(where: { $0.intersects(rect) }) {
                        placedLabels.append(rect)
                        return candidate
                    }
                }
                let fallback = candidates[0]
                placedLabels.append(CGRect(x: fallback.x - size.width / 2, y: fallback.y - size.height / 2,
                                           width: size.width, height: size.height))
                return fallback
            }

            for (label, azimuth) in [("N", 0.0), ("E", 90.0), ("S", 180.0), ("W", 270.0)] {
                let a = azimuth * .pi / 180
                let p = CGPoint(x: center.x + (outer + 15) * sin(a), y: center.y - (outer + 15) * cos(a))
                let resolved = context.resolve(Text(ODFormat.compassLabel(label)).font(.caption.bold()).foregroundStyle(ODTheme.muted))
                let size = resolved.measure(in: CGSize(width: 40, height: 40))
                placedLabels.append(CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2,
                                           width: size.width, height: size.height))
                context.draw(resolved, at: p)
            }

            // The selected satellite is drawn last (on top), larger and ringed in
            // white; every satellite keeps its own palette color.
            let selectedID = store.selectedSatellite?.id
            for blip in blips.sorted(by: { ($0.id == selectedID ? 1 : 0) < ($1.id == selectedID ? 1 : 0) }) {
                let r = outer * (90 - max(0, min(90, blip.elevation))) / 90
                let a = blip.azimuth * .pi / 180
                let p = CGPoint(x: center.x + r * sin(a), y: center.y - r * cos(a))
                let color = palette.color(blip.id)
                let selected = blip.id == selectedID
                let dot: CGFloat = selected ? 6 : 4
                context.fill(Path(ellipseIn: CGRect(x: p.x - dot, y: p.y - dot, width: 2 * dot, height: 2 * dot)), with: .color(color))
                if selected {
                    context.stroke(Path(ellipseIn: CGRect(x: p.x - 8.5, y: p.y - 8.5, width: 17, height: 17)),
                                   with: .color(.white.opacity(0.85)), lineWidth: 1.2)
                }
                let resolved = context.resolve(Text(blip.name).font(.system(size: selected ? 10 : 8, weight: selected ? .bold : .semibold)).foregroundStyle(color))
                let lift: CGFloat = selected ? 15 : 11
                let labelPos = placeLabel(resolved, near: CGPoint(x: p.x, y: p.y - lift))
                if abs(labelPos.y - (p.y - lift)) > 6 {
                    var leader = Path()
                    leader.move(to: CGPoint(x: p.x, y: p.y))
                    leader.addLine(to: labelPos)
                    context.stroke(leader, with: .color(color.opacity(0.35)), lineWidth: 0.6)
                }
                context.draw(resolved, at: labelPos)
            }
        }
        .background(ODTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityLabel("All-sky radar")
    }
}

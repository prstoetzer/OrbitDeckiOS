import Testing
import Foundation
@testable import OrbitDeck

// MARK: - Apple Watch payload (1.2)
//
// The iPhone sends the watch its upcoming passes with a coarse sky track; the watch
// interpolates the satellite's position from it. The payload has to round-trip,
// interpolate sensibly (including azimuth wrapping through north) and stay small
// enough for the WatchConnectivity application context.

struct WatchPayloadTests {
    private let aos = Date(timeIntervalSince1970: 1_800_000_000)

    private func pass(offsets: [Int], az: [Double], el: [Double]) -> OrbitDeckWatchPayload.Pass {
        OrbitDeckWatchPayload.Pass(
            satellite: "TEST", norad: 99_999, aos: aos, tca: aos.addingTimeInterval(300),
            los: aos.addingTimeInterval(Double(offsets.last ?? 0)), maxElevation: el.max() ?? 0,
            aosAzimuth: az.first ?? 0, losAzimuth: az.last ?? 0,
            trackOffsets: offsets, trackAzimuths: az.map { Int(($0 * 10).rounded()) },
            trackElevations: el.map { Int(($0 * 10).rounded()) })
    }

    @Test func interpolatesBetweenSamples() throws {
        let p = pass(offsets: [0, 100, 200], az: [10, 20, 30], el: [0, 40, 0])
        let mid = try #require(p.look(at: aos.addingTimeInterval(50)))
        #expect(abs(mid.azimuth - 15) < 0.01)
        #expect(abs(mid.elevation - 20) < 0.01)
        let top = try #require(p.look(at: aos.addingTimeInterval(100)))
        #expect(abs(top.elevation - 40) < 0.01)
    }

    @Test func azimuthTakesTheShortWayThroughNorth() throws {
        let p = pass(offsets: [0, 100], az: [350, 10], el: [5, 5])
        let mid = try #require(p.look(at: aos.addingTimeInterval(50)))
        // Halfway from 350° to 10° is 0° (north), not 180°.
        #expect(mid.azimuth < 0.01 || mid.azimuth > 359.99)
        let quarter = try #require(p.look(at: aos.addingTimeInterval(25)))
        #expect(abs(quarter.azimuth - 355) < 0.01)
    }

    @Test func noLookOutsideThePass() {
        let p = pass(offsets: [0, 100], az: [0, 90], el: [0, 0])
        #expect(p.look(at: aos.addingTimeInterval(-1)) == nil)
        #expect(p.look(at: aos.addingTimeInterval(101)) == nil)
        let empty = pass(offsets: [], az: [], el: [])
        #expect(empty.look(at: aos) == nil)
    }

    @Test func roundTripsThroughJSON() throws {
        let payload = OrbitDeckWatchPayload(generatedAt: aos, siteName: "Home", utc: true, priorities: false,
                                            passes: [pass(offsets: [0, 60], az: [100, 120], el: [0, 12.3])])
        let decoded = try OrbitDeckWatchPayload.decode(payload.encoded())
        #expect(decoded == payload)
    }

    @Test func upcomingDropsEndedPassesAndSorts() {
        var early = pass(offsets: [0, 60], az: [0, 0], el: [0, 0])
        early.satellite = "EARLY"
        var later = early
        later.satellite = "LATER"
        later.aos = aos.addingTimeInterval(3600)
        later.los = aos.addingTimeInterval(3660)
        let payload = OrbitDeckWatchPayload(generatedAt: aos, siteName: "", utc: true, priorities: false,
                                            passes: [later, early])
        #expect(payload.upcoming(at: aos).map(\.satellite) == ["EARLY", "LATER"])
        #expect(payload.upcoming(at: aos.addingTimeInterval(120)).map(\.satellite) == ["LATER"])
    }

    /// A real plan (SGP4 on LEO orbits) stays well under the ~65 KB
    /// application-context budget and keeps its tracks within the sample cap.
    @Test func plannedPayloadIsCompact() throws {
        let now = Date()
        let iss = GPService.makeManualRecord(ManualSatelliteDefinition(
            name: "ISS (ZARYA)", norad: 25544, epoch: now, inclinationDeg: 51.64, raanDeg: 120,
            eccentricity: 0.0005, argumentOfPerigeeDeg: 90, meanAnomalyDeg: 0, meanMotionRevPerDay: 15.5))
        let so50 = GPService.makeManualRecord(ManualSatelliteDefinition(
            name: "SO-50", norad: 27607, epoch: now, inclinationDeg: 64.5, raanDeg: 200,
            eccentricity: 0.005, argumentOfPerigeeDeg: 120, meanAnomalyDeg: 40, meanMotionRevPerDay: 14.8))
        let inputs = LiveActivityController.Inputs(
            records: [iss, so50], usePriorities: false, observer: ObserverSite(), minElevation: 0,
            preemption: .atRise, preemptElevation: 0, selected: nil, utc: true)
        let payload = WatchSyncService.plan(inputs, siteName: "Home", now: now)
        #expect(!payload.passes.isEmpty)
        #expect(payload.passes.count <= WatchSyncService.passCount)
        #expect(payload.passes == payload.passes.sorted { $0.aos < $1.aos })
        for p in payload.passes {
            #expect(p.trackOffsets.count <= OrbitDeckWatchPayload.maxTrackSamples + 1)
            #expect(p.trackOffsets.count == p.trackAzimuths.count)
            // The interpolated look at TCA is above the horizon.
            if let look = p.look(at: p.tca) { #expect(look.elevation > -1) }
        }
        #expect(try payload.encoded().count < 40_000)
    }
}

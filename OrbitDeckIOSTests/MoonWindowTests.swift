import Testing
import Foundation
@testable import OrbitDeck

// MARK: - Moon rise/set windows, sub-lunar point and the stale-result guard
//
// The real-Moon cases use the app's own deterministic Moon model
// (`FeatureEngine.moonTopocentricLook`) at a fixed date and site and check the
// finder for self-consistency; the short-window cases feed synthetic curves.

struct MoonWindowFinderTests {

    private let site = ObserverSite(name: "Test", latitude: 39.93, longitude: -74.89, altitudeMeters: 20)
    private let start = Date(timeIntervalSince1970: 1_767_225_600)   // 2026-01-01 00:00 UTC
    private let mask = 5.0

    private func el(_ date: Date) -> Double { FeatureEngine.moonTopocentricLook(site: site, at: date).el }

    @Test func riseSetAndPeakAreConsistentWithTheMoonModel() throws {
        let windows = MoonWindowFinder.windows(site: site, minElevation: mask, from: start, horizon: 3 * 86400)
        #expect(windows.count >= 2)
        for w in windows {
            #expect(abs(el(w.rise) - mask) < 0.05)
            #expect(abs(el(w.set) - mask) < 0.05)
            // Rising through the mask at the rise, sinking through it at the set.
            #expect(el(w.rise.addingTimeInterval(-120)) < mask)
            #expect(el(w.rise.addingTimeInterval(120)) > mask)
            #expect(el(w.set.addingTimeInterval(-120)) > mask)
            #expect(el(w.set.addingTimeInterval(120)) < mask)
            #expect(w.rise < w.peak && w.peak < w.set)
            #expect(abs(el(w.peak) - w.maxElevation) < 1e-6)
            // The refined peak is at least as high as every minute sample.
            var t = w.rise
            while t <= w.set {
                #expect(el(t) <= w.maxElevation + 1e-6)
                t = t.addingTimeInterval(60)
            }
            #expect((0..<360).contains(w.riseAzimuth) && (0..<360).contains(w.setAzimuth))
        }
        // Consecutive Moonrises are roughly a lunar day (~24h50m) apart.
        for (a, b) in zip(windows, windows.dropFirst()) {
            let gap = b.rise.timeIntervalSince(a.rise) / 3600
            #expect(gap > 23.5 && gap < 26.5)
        }
    }

    @Test func alreadyUpAtStartFindsTheRiseInThePast() throws {
        let first = try #require(MoonWindowFinder.windows(site: site, minElevation: mask, from: start,
                                                          horizon: 3 * 86400).first)
        // Start the search while the Moon is up, between rise and peak.
        let midway = first.rise.addingTimeInterval(first.peak.timeIntervalSince(first.rise) / 2)
        #expect(el(midway) > mask)
        let windows = MoonWindowFinder.windows(site: site, minElevation: mask, from: midway, horizon: 86400)
        let w = try #require(windows.first)
        #expect(w.inProgressAtSearchStart)
        #expect(w.rise < midway)
        #expect(abs(w.rise.timeIntervalSince(first.rise)) < 3)
        #expect(abs(w.set.timeIntervalSince(first.set)) < 3)
        #expect(abs(w.peak.timeIntervalSince(first.peak)) < 30)
        #expect(windows.dropFirst().allSatisfy { !$0.inProgressAtSearchStart })
    }

    @Test func windowStillUpAtTheEndGetsItsRealSet() throws {
        let first = try #require(MoonWindowFinder.windows(site: site, minElevation: mask, from: start,
                                                          horizon: 3 * 86400).first)
        // End the search just after the rise: the set must still be found.
        let windows = MoonWindowFinder.windows(look: { FeatureEngine.moonTopocentricLook(site: site, at: $0) },
                                               minElevation: mask, from: first.rise.addingTimeInterval(-3600),
                                               through: first.rise.addingTimeInterval(60))
        let w = try #require(windows.last)
        #expect(abs(w.set.timeIntervalSince(first.set)) < 3)
    }

    // MARK: Short windows

    /// A parabolic bump peaking at `peak` (degrees) at `t0`, above `mask` for `width` seconds.
    private func bump(t0: Date, peak: Double, mask: Double, width: Double) -> MoonWindowFinder.Look {
        let half = width / 2
        let k = (peak - mask) / (half * half)
        return { t in
            let dt = t.timeIntervalSince(t0)
            return (az: 180, el: peak - k * dt * dt)
        }
    }

    @Test func windowShorterThanTheStepIsCaught() throws {
        let t0 = start.addingTimeInterval(3 * 3600 + 917)   // between samples
        let look = bump(t0: t0, peak: 5.2, mask: 5, width: 300)
        let windows = MoonWindowFinder.windows(look: look, minElevation: 5, from: start,
                                               through: start.addingTimeInterval(86400), step: 600)
        #expect(windows.count == 1)
        let w = try #require(windows.first)
        #expect(abs(w.rise.timeIntervalSince(t0) + 150) < 2)
        #expect(abs(w.set.timeIntervalSince(t0) - 150) < 2)
        #expect(abs(w.peak.timeIntervalSince(t0)) < 2)
        #expect(abs(w.maxElevation - 5.2) < 1e-3)
        #expect(!w.inProgressAtSearchStart)
    }

    @Test func shortWindowInTheLastStepIsCaught() throws {
        let end = start.addingTimeInterval(86400)
        let t0 = end.addingTimeInterval(-200)
        let look = bump(t0: t0, peak: 5.1, mask: 5, width: 120)
        let windows = MoonWindowFinder.windows(look: look, minElevation: 5, from: start, through: end, step: 600)
        #expect(windows.count == 1)
    }

    @Test func bumpBelowTheMaskIsNotAWindow() {
        let t0 = start.addingTimeInterval(5000)
        // A 300 s bump above 4.7° that tops out at 4.9°: never reaches the 5° mask.
        let look = bump(t0: t0, peak: 4.9, mask: 4.7, width: 300)
        let windows = MoonWindowFinder.windows(look: look, minElevation: 5, from: start,
                                               through: start.addingTimeInterval(86400), step: 600)
        #expect(windows.isEmpty)
    }

    @Test func canceledTaskReturnsNoWindows() async {
        let site = site, start = start
        let windows = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return MoonWindowFinder.windows(site: site, minElevation: 0, from: start)
        }.value
        #expect(windows.isEmpty)
    }

    // MARK: Map

    @Test func moonIsOverheadAtTheSubLunarPoint() {
        for hours in stride(from: 0.0, to: 72, by: 7) {
            let date = start.addingTimeInterval(hours * 3600)
            let sub = FeatureEngine.subLunarPoint(at: date)
            #expect((-180...180).contains(sub.longitude))
            #expect(abs(sub.latitude) < 30)
            let overhead = ObserverSite(name: "", latitude: sub.latitude, longitude: sub.longitude, altitudeMeters: 0)
            #expect(FeatureEngine.sunMoon(site: overhead, at: date).moonElevation > 89.9)
            #expect(sub.distanceKm > 350_000 && sub.distanceKm < 410_000)
        }
    }
}

struct StaleResultGuardTests {

    @Test func onlyTheLatestRequestWithUnchangedInputsIsAccepted() {
        var guardian = StaleResultGuard<String>()
        let first = guardian.begin("A")
        let second = guardian.begin("B")
        #expect(!guardian.accepts(first, current: "B"))     // superseded
        #expect(guardian.accepts(second, current: "B"))
        #expect(!guardian.accepts(second, current: "C"))    // inputs changed while computing
    }

    @Test func invalidateDropsInFlightResults() {
        var guardian = StaleResultGuard<Int>()
        let token = guardian.begin(1)
        guardian.invalidate()
        #expect(!guardian.accepts(token, current: 1))
    }
}

import Testing
import Foundation
@testable import OrbitDeck

/// Tuning the passband on the radio's dial must never be fought by the Doppler loop.
struct DialFollowGuardTests {
    private let tol = DialFollowGuard.toleranceHz(fm: false, handheld: false)

    @Test func dialWhereWeLeftItKeepsTracking() {
        #expect(DialFollowGuard.classify(observed: 435_650_000, lastSent: 435_650_000, previousSent: 435_650_040,
                                         sinceWrite: 0.5, tolerance: tol) == .still)
        // 10 Hz read-back rounding (Yaesu/Kenwood) is not a dial move.
        #expect(DialFollowGuard.classify(observed: 435_650_120, lastSent: 435_650_123, previousSent: 0,
                                         sinceWrite: 0.5, tolerance: tol) == .still)
    }

    @Test func evenASlowTurnIsTheOperators() {
        // Two 10 Hz clicks: 20 Hz is folded in, not overwritten by the next Doppler write.
        #expect(DialFollowGuard.classify(observed: 435_650_020, lastSent: 435_650_000, previousSent: 0,
                                         sinceWrite: 0.5, tolerance: tol) == .moved(20))
        #expect(DialFollowGuard.classify(observed: 435_640_000, lastSent: 435_650_000, previousSent: 0,
                                         sinceWrite: 3, tolerance: tol) == .moved(-10_000))
    }

    @Test func readRightAfterOurWriteIsNotTrusted() {
        // The radio may still report the old frequency: hold, don't fold.
        #expect(DialFollowGuard.classify(observed: 435_650_060, lastSent: 435_650_000, previousSent: 435_650_060,
                                         sinceWrite: 0.2, tolerance: tol) == .ignore)
    }

    @Test func lateEchoOfThePreWriteFrequencyIsIgnored() {
        // We moved the dial 60 Hz for Doppler; a late reply still shows the old value.
        #expect(DialFollowGuard.classify(observed: 435_650_060, lastSent: 435_650_000, previousSent: 435_650_060,
                                         sinceWrite: 0.6, tolerance: tol) == .ignore)
        // After the echo window the same reading is a real move (the operator tuned back).
        #expect(DialFollowGuard.classify(observed: 435_650_060, lastSent: 435_650_000, previousSent: 435_650_060,
                                         sinceWrite: 1.5, tolerance: tol) == .moved(60))
    }

    @Test func nothingSentYetIsIgnored() {
        #expect(DialFollowGuard.classify(observed: 435_650_000, lastSent: 0, previousSent: 0,
                                         sinceWrite: 5, tolerance: tol) == .ignore)
    }

    @Test func tolerances() {
        #expect(DialFollowGuard.toleranceHz(fm: false, handheld: false) == 15)
        #expect(DialFollowGuard.toleranceHz(fm: true, handheld: false) == 250)
        // TH-D7x rounds FM to 5 kHz channels: half a step is rounding, not tuning.
        #expect(DialFollowGuard.toleranceHz(fm: true, handheld: true) > 2_500)
    }

    @Test func followIsOnByDefaultAndMigratesOldConfigsOnce() throws {
        #expect(CATTuning().followRadio)
        // A config saved before 1.2 (followRadio false, no marker) is switched on.
        let old = #"{"followRadio": false}"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode(CATTuning.self, from: old).followRadio)
        // An explicit "off" saved by 1.2 or later is kept.
        var off = CATTuning()
        off.followRadio = false
        let saved = try JSONEncoder().encode(off)
        #expect(try JSONDecoder().decode(CATTuning.self, from: saved).followRadio == false)
    }
}

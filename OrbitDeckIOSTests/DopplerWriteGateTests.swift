import Testing
@testable import OrbitDeck

/// Doppler write thresholds: adaptive deadband from the faster driven leg, and the
/// companion-leg rule (OscarWatch-Tracker parity).
struct DopplerWriteGateTests {
    @Test func slewUsesTheFasterDrivenLeg() {
        // U/v bird near TCA: the 435 MHz uplink slews ~3× the 145 MHz downlink.
        #expect(DopplerWriteGate.slew(rxHzPerSec: 12, txHzPerSec: 36, mode: .full, hasUplink: true) == 36)
        #expect(DopplerWriteGate.slew(rxHzPerSec: 12, txHzPerSec: 36, mode: .downlinkOnly, hasUplink: true) == 12)
        #expect(DopplerWriteGate.slew(rxHzPerSec: 12, txHzPerSec: 36, mode: .uplinkOnly, hasUplink: true) == 36)
        #expect(DopplerWriteGate.slew(rxHzPerSec: 12, txHzPerSec: 36, mode: .full, hasUplink: false) == 12)
        #expect(DopplerWriteGate.slew(rxHzPerSec: 12, txHzPerSec: 36, mode: .hold, hasUplink: true) == 0)
    }

    @Test func adaptiveDeadbandRamp() {
        #expect(DopplerWriteGate.adaptiveDeadband(base: 300, slewHzPerSec: 10) == 300)
        #expect(DopplerWriteGate.adaptiveDeadband(base: 300, slewHzPerSec: 25) == 225)
        #expect(DopplerWriteGate.adaptiveDeadband(base: 300, slewHzPerSec: 50) == 150)
        // The tight linear deadband is never widened.
        #expect(DopplerWriteGate.adaptiveDeadband(base: 20, slewHzPerSec: 50) == 20)
    }

    @Test func companionLegFollowsADueLeg() {
        // Downlink due (400 Hz ≥ 300): the uplink goes out too once it moved ≥ 10 Hz.
        let a = DopplerWriteGate.thresholds(deadband: 300, rxDeltaHz: 400, txDeltaHz: 50,
                                            drivesDownlink: true, drivesUplink: true, uplinkDeferred: false)
        #expect(a.rx == 300 && a.tx == 10)
        // Uplink due: the downlink becomes the companion.
        let b = DopplerWriteGate.thresholds(deadband: 300, rxDeltaHz: 50, txDeltaHz: -350,
                                            drivesDownlink: true, drivesUplink: true, uplinkDeferred: false)
        #expect(b.rx == 10 && b.tx == 300)
        // Neither due: both keep the deadband.
        let c = DopplerWriteGate.thresholds(deadband: 300, rxDeltaHz: 50, txDeltaHz: 50,
                                            drivesDownlink: true, drivesUplink: true, uplinkDeferred: false)
        #expect(c.rx == 300 && c.tx == 300)
        // A deferred uplink write (one tick after a downlink move) keeps the companion rule.
        let d = DopplerWriteGate.thresholds(deadband: 300, rxDeltaHz: 0, txDeltaHz: 40,
                                            drivesDownlink: true, drivesUplink: true, uplinkDeferred: true)
        #expect(d.tx == 10)
    }

    @Test func undrivenOrUnwritableUplinkNeverDrivesTheDownlink() {
        // Downlink only: an uplink drift doesn't make the downlink a companion.
        let a = DopplerWriteGate.thresholds(deadband: 300, rxDeltaHz: 50, txDeltaHz: 5000,
                                            drivesDownlink: true, drivesUplink: false, uplinkDeferred: false)
        #expect(a.rx == 300)
        // VFO-swap split: the uplink only counts as due past its wider deadband.
        let b = DopplerWriteGate.thresholds(deadband: 300, uplinkDeadband: 1000, rxDeltaHz: 50, txDeltaHz: 500,
                                            drivesDownlink: true, drivesUplink: true, uplinkDeferred: false)
        #expect(b.rx == 300)
        // Linear deadband below the companion step: the companion never loosens it.
        let c = DopplerWriteGate.thresholds(deadband: 8, rxDeltaHz: 9, txDeltaHz: 3,
                                            drivesDownlink: true, drivesUplink: true, uplinkDeferred: false)
        #expect(c.tx == 8)
    }
}

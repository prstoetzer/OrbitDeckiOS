import Testing
import Foundation
@testable import OrbitDeck

// MARK: - RX isofrequency Doppler

struct IsoDopplerTests {
    private static let c = OrbitPredictor.speedOfLightMS

    /// RS-44-like inverting V/U transponder (LSB up, USB down).
    static let inverting = TransponderRecord(
        id: "rs44", description: "Mode V/U linear inverting", downlinkLow: 435_610_000, downlinkHigh: 435_670_000,
        uplinkLow: 145_935_000, uplinkHigh: 145_995_000, mode: "USB", invert: true, type: "Transponder",
        baud: 0, service: "Amateur", uplinkMode: "LSB")
    /// A non-inverting U/V transponder (USB both legs).
    static let nonInverting = TransponderRecord(
        id: "uv", description: "Mode U/V linear", downlinkLow: 145_900_000, downlinkHigh: 145_950_000,
        uplinkLow: 435_100_000, uplinkHigh: 435_150_000, mode: "USB", invert: false, type: "Transponder",
        baud: 0, service: "Amateur")

    static let rates: [Double] = [-7, -4.3, -1.1, 0, 0.6, 3.2, 7]

    private func beta(_ rr: Double) -> Double { rr * 1000 / Self.c }

    /// The physical round trip: the uplink dial is heard at the satellite at the TX
    /// instant's range rate, goes through the transponder, and comes back down at the
    /// same instant's range rate.
    private func returned(txDial: Int64, _ tp: TransponderRecord, rangeRateKmS rr: Double) -> Double {
        let heardUp = Double(txDial) * (1 - beta(rr))
        let d = heardUp - Double(tp.uplinkCenter)
        let dlSat = Double(tp.downlinkCenter) + (tp.invert ? -d : d)
        return dlSat * (1 - beta(rr))
    }

    /// A parked RX dial somewhere in the passband (offset from center), as Full mode
    /// would have left it at the RX range rate.
    private func parked(_ tp: TransponderRecord, offset: Double, rxRate: Double) -> Int64 {
        Int64(((Double(tp.downlinkCenter) + offset) * (1 - beta(rxRate))).rounded())
    }

    @Test(arguments: [Self.inverting, Self.nonInverting])
    func roundTripLandsOnTheParkedRX(_ tp: TransponderRecord) {
        for txRate in Self.rates {
            for rxRate in Self.rates {
                for offset in [-18_000.0, 0, 7_250] {
                    let rx = parked(tp, offset: offset, rxRate: rxRate)
                    let tx = IsoDoppler.uplinkDialHz(parkedRxHz: rx, tp, txRangeRateKmS: txRate)
                    let back = returned(txDial: tx, tp, rangeRateKmS: txRate)
                    #expect(abs(back - Double(rx)) <= 3, "tx rate \(txRate) rx rate \(rxRate) offset \(offset): \(back - Double(rx)) Hz")
                }
            }
        }
    }

    @Test func roundTripThroughThePlannerWithUnequalRates() {
        for tp in [Self.inverting, Self.nonInverting] {
            for (dl, ul) in [(RigMode.usb, RigMode.lsb), (.lsb, .usb), (.cw, .cw), (.usb, .usb)] {
                var tuning = CATTuning()
                tuning.isoDoppler = true
                tuning.tuneMode = .isoRX
                tuning.passbandOffsetHz = 4_000      // ignored in ISO: the parked dial rules
                let rx = parked(tp, offset: -9_000, rxRate: -5.5)
                let t = DopplerPlanner.targets(tuning: tuning, tp: tp, downlinkMode: dl, uplinkMode: ul, digital: false,
                                               txRangeRateKmS: 6.1, rxRangeRateKmS: -2.4, parkedRxHz: rx,
                                               downlinkCalibrationHz: 0, uplinkCalibrationHz: 0)
                #expect(t.iso && t.mode == .isoRX)
                #expect(t.rx == rx)
                #expect(abs(returned(txDial: t.tx, tp, rangeRateKmS: 6.1) - Double(rx)) <= 3)
                // The TX doesn't depend on the RX rate: that's only the passband indicator.
                let other = DopplerPlanner.targets(tuning: tuning, tp: tp, downlinkMode: dl, uplinkMode: ul, digital: false,
                                                   txRangeRateKmS: 6.1, rxRangeRateKmS: 3.3, parkedRxHz: rx,
                                                   downlinkCalibrationHz: 0, uplinkCalibrationHz: 0)
                #expect(other.tx == t.tx)
            }
        }
    }

    @Test func heardFrequencyFollowsTheRXRate() {
        var tuning = CATTuning()
        tuning.isoDoppler = true
        tuning.tuneMode = .isoRX
        let tp = Self.inverting
        let rx = parked(tp, offset: 5_000, rxRate: -3)
        for rxRate in Self.rates {
            let t = DopplerPlanner.targets(tuning: tuning, tp: tp, downlinkMode: .usb, uplinkMode: .lsb, digital: false,
                                           txRangeRateKmS: 1.0, rxRangeRateKmS: rxRate, parkedRxHz: rx,
                                           downlinkCalibrationHz: 0, uplinkCalibrationHz: 0)
            let expected = Double(rx) / (1 - beta(rxRate)) - Double(tp.downlinkCenter)
            #expect(abs((t.heardOffsetHz ?? .nan) - expected) < 0.01)
        }
        // At the rate it was parked with, it hears the offset it was parked on.
        let t = DopplerPlanner.targets(tuning: tuning, tp: tp, downlinkMode: .usb, uplinkMode: .lsb, digital: false,
                                       txRangeRateKmS: 1.0, rxRangeRateKmS: -3, parkedRxHz: rx,
                                       downlinkCalibrationHz: 0, uplinkCalibrationHz: 0)
        #expect(abs((t.heardOffsetHz ?? .nan) - 5_000) < 1)
    }

    @Test func cwUplinkPitchComesBackAsTheTone() {
        // CW uplink with an SSB downlink: the carrier returns the pitch away from the
        // parked dial (above it on a USB downlink), on both transponder senses.
        var tuning = CATTuning()
        tuning.cwUplink = true
        tuning.cwPitchHz = 700
        for tp in [Self.inverting, Self.nonInverting] {
            let extra = tuning.cwUplinkOffsetHz(downlink: .usb, invert: tp.invert)
            for rate in Self.rates {
                let rx = parked(tp, offset: 1_000, rxRate: rate)
                let tx = IsoDoppler.uplinkDialHz(parkedRxHz: rx, tp, txRangeRateKmS: rate, uplinkExtraHz: extra)
                #expect(abs(returned(txDial: tx, tp, rangeRateKmS: rate) - Double(rx) - 700) <= 3)
            }
        }
    }

    @Test func calibrationIsConsistentWithFullMode() {
        // With oscillator trims, ISO's uplink for the dial Full mode would command equals
        // Full mode's own uplink (the same transponder mapping and corrections).
        var full = CATTuning()
        full.passbandOffsetHz = -6_000
        let tp = Self.inverting
        let normal = DopplerPlanner.targets(tuning: full, tp: tp, downlinkMode: .usb, uplinkMode: .lsb, digital: false,
                                            txRangeRateKmS: -4.2, rxRangeRateKmS: -4.2, parkedRxHz: nil,
                                            downlinkCalibrationHz: 340, uplinkCalibrationHz: -120)
        var iso = full
        iso.isoDoppler = true
        iso.tuneMode = .isoRX
        let t = DopplerPlanner.targets(tuning: iso, tp: tp, downlinkMode: .usb, uplinkMode: .lsb, digital: false,
                                       txRangeRateKmS: -4.2, rxRangeRateKmS: -4.2, parkedRxHz: normal.rx,
                                       downlinkCalibrationHz: 340, uplinkCalibrationHz: -120)
        #expect(abs(t.tx - normal.tx) <= 2)
    }

    // MARK: Eligibility and fallback

    static let ineligible: [(TransponderRecord, RigMode, RigMode, Bool)] = [
        // FM repeater.
        (TransponderRecord(id: "fm", description: "FM voice", downlinkLow: 436_795_000, downlinkHigh: 436_795_000,
                           uplinkLow: 145_850_000, uplinkHigh: 145_850_000, mode: "FM", invert: false,
                           type: "Transceiver", baud: 0, service: "Amateur"), .fm, .fm, false),
        // FT4 segment the database lists as USB.
        (TransponderRecord(id: "ft4", description: "FT4 segment", downlinkLow: 435_610_000, downlinkHigh: 435_670_000,
                           uplinkLow: 145_935_000, uplinkHigh: 145_995_000, mode: "USB", invert: true,
                           type: "Transponder", baud: 0, service: "Amateur"), .usb, .lsb, false),
        (TransponderRecord(id: "ft8", description: "Linear", downlinkLow: 435_610_000, downlinkHigh: 435_670_000,
                           uplinkLow: 145_935_000, uplinkHigh: 145_995_000, mode: "FT8", invert: true,
                           type: "Transponder", baud: 0, service: "Amateur"), .usb, .lsb, false),
        // A digital client holds the DATA sub-mode on an otherwise eligible row.
        (Self.inverting, .usb, .lsb, true),
        // Beacon (no uplink).
        (TransponderRecord(id: "bcn", description: "CW beacon", downlinkLow: 435_600_000, downlinkHigh: 435_600_000,
                           uplinkLow: 0, uplinkHigh: 0, mode: "CW", invert: false, type: "Transmitter",
                           baud: 0, service: "Amateur"), .cw, .cw, false),
        // Same-frequency digipeater.
        (TransponderRecord(id: "digi", description: "APRS digipeater", downlinkLow: 145_825_000, downlinkHigh: 145_825_000,
                           uplinkLow: 145_825_000, uplinkHigh: 145_825_000, mode: "AFSK", invert: false,
                           type: "Transceiver", baud: 1200, service: "Amateur"), .fm, .fm, false),
        // A wide same-frequency passband (linear by width), USB both ways.
        (TransponderRecord(id: "same", description: "Linear", downlinkLow: 145_900_000, downlinkHigh: 145_950_000,
                           uplinkLow: 145_900_000, uplinkHigh: 145_950_000, mode: "USB", invert: false,
                           type: "Transponder", baud: 0, service: "Amateur"), .usb, .usb, false),
        // Linear row in a data mode.
        (TransponderRecord(id: "bpsk", description: "Linear", downlinkLow: 435_610_000, downlinkHigh: 435_670_000,
                           uplinkLow: 145_935_000, uplinkHigh: 145_995_000, mode: "USB", invert: true,
                           type: "Transponder", baud: 0, service: "Amateur"), .data, .lsb, false),
    ]

    @Test func ineligibleRowsGiveTheFixedDownlinkResultExactly() {
        var iso = CATTuning()
        iso.isoDoppler = true
        iso.tuneMode = .isoRX
        iso.passbandOffsetHz = 2_500
        var fixed = iso
        fixed.tuneMode = .uplinkOnly
        for (tp, dl, ul, digital) in Self.ineligible {
            #expect(!IsoDoppler.eligible(tp, downlink: dl, uplink: ul, digital: digital), "\(tp.id) should be ineligible")
            for rate in Self.rates {
                let a = DopplerPlanner.targets(tuning: iso, tp: tp, downlinkMode: dl, uplinkMode: ul, digital: digital,
                                               txRangeRateKmS: rate, rxRangeRateKmS: -rate, parkedRxHz: 435_640_123,
                                               downlinkCalibrationHz: 150, uplinkCalibrationHz: -40)
                let b = DopplerPlanner.targets(tuning: fixed, tp: tp, downlinkMode: dl, uplinkMode: ul, digital: digital,
                                               txRangeRateKmS: rate, rxRangeRateKmS: -rate, parkedRxHz: 435_640_123,
                                               downlinkCalibrationHz: 150, uplinkCalibrationHz: -40)
                #expect(a == b)
                #expect(a.mode == .uplinkOnly && !a.iso)
                #expect(!a.mode.drivesDownlink && a.mode.drivesUplink)
            }
        }
        #expect(IsoDoppler.eligible(Self.inverting, downlink: .usb, uplink: .lsb, digital: false))
        #expect(IsoDoppler.eligible(Self.nonInverting, downlink: .cw, uplink: .cw, digital: false))
    }

    @Test func optionOffRunsAsFixedDownlinkButKeepsTheSavedChoice() throws {
        var tuning = CATTuning()
        tuning.isoDoppler = true
        tuning.tuneMode = .isoRX
        tuning.isoDoppler = false
        #expect(tuning.tuneMode == .isoRX)
        #expect(tuning.effectiveTuneMode == .uplinkOnly)
        var fixed = tuning
        fixed.tuneMode = .uplinkOnly
        let a = DopplerPlanner.targets(tuning: tuning, tp: Self.inverting, downlinkMode: .usb, uplinkMode: .lsb,
                                       digital: false, txRangeRateKmS: 3, rxRangeRateKmS: 3, parkedRxHz: 435_650_000,
                                       downlinkCalibrationHz: 0, uplinkCalibrationHz: 0)
        let b = DopplerPlanner.targets(tuning: fixed, tp: Self.inverting, downlinkMode: .usb, uplinkMode: .lsb,
                                       digital: false, txRangeRateKmS: 3, rxRangeRateKmS: 3, parkedRxHz: 435_650_000,
                                       downlinkCalibrationHz: 0, uplinkCalibrationHz: 0)
        #expect(a == b && !a.iso)
        // Saved and restored as ISO; back on, it runs as ISO again.
        let data = try JSONEncoder().encode(tuning)
        var decoded = try JSONDecoder().decode(CATTuning.self, from: data)
        #expect(decoded.tuneMode == .isoRX)
        #expect(!decoded.isoDoppler)
        decoded.isoDoppler = true
        #expect(decoded.effectiveTuneMode == .isoRX)
        // A config saved before the option existed decodes with it off.
        let legacy = try JSONDecoder().decode(CATTuning.self, from: Data(#"{"tuneMode":"full"}"#.utf8))
        #expect(!legacy.isoDoppler && legacy.tuneMode == .full)
    }

    @Test func isoLabels() {
        #expect(CATTuneMode.isoRX.label == String(localized: "RX isofrequency"))
        #expect(CATTuneMode.isoRX.shortLabel == "ISO")
        #expect(!CATTuneMode.isoRX.drivesDownlink && CATTuneMode.isoRX.drivesUplink)
        #expect(!CATTuning().isoDoppler)
    }
}

// MARK: - Moon (EME) radio Doppler

@MainActor
struct MoonEMEDopplerTests {
    static let site = ObserverSite(name: "Test", latitude: 40, longitude: -75, altitudeMeters: 0)
    static let start = Date(timeIntervalSince1970: 1_798_675_200)   // 2027-01-01 00:00 UTC

    @Test func echoFormulaSignAndMagnitude() {
        // Approaching (rising Moon) → echo above the sent frequency; receding → below.
        #expect(MoonEME.echoDopplerHz(frequencyHz: 144_120_000, rangeRateKmS: -0.4) > 0)
        #expect(MoonEME.echoDopplerHz(frequencyHz: 144_120_000, rangeRateKmS: 0.4) < 0)
        // f_rx = f_tx (1 − 2ṙ/c): 0.4 km/s at 144.12 MHz ≈ 384.6 Hz.
        let shift = MoonEME.echoDopplerHz(frequencyHz: 144_120_000, rangeRateKmS: -0.4)
        #expect(abs(shift - 2 * 400 / OrbitPredictor.speedOfLightMS * 144_120_000) < 0.01)
        #expect(abs(shift - 384.6) < 1)
    }

    @Test func dialsForBothStrategies() {
        let f: Int64 = 432_050_000
        let rr = -0.31
        let own = MoonEME.dials(frequencyHz: f, rangeRateKmS: rr, mode: .ownEcho)
        #expect(own.tx == f)
        #expect(abs(Double(own.rx) - MoonEME.echoHz(txHz: Double(f), rangeRateKmS: rr)) <= 0.5)
        #expect(own.rx > f)                        // approaching: echo comes back high
        let fixed = MoonEME.dials(frequencyHz: f, rangeRateKmS: rr, mode: .fixedRX)
        #expect(fixed.rx == f)
        #expect(abs(MoonEME.echoHz(txHz: Double(fixed.tx), rangeRateKmS: rr) - Double(f)) <= 1)
        #expect(fixed.tx < f)                      // pre-corrected low so the echo lands on f
    }

    /// Samples one day every 10 minutes: (date, elevation, range rate).
    private func day() -> [(Date, Double, Double)] {
        stride(from: 0.0, to: 86_400, by: 600).map { s in
            let d = Self.start.addingTimeInterval(s)
            return (d, RotatorController.bodyLook(sun: false, site: Self.site, at: d).el,
                    MoonEME.rangeRateKmS(site: Self.site, at: d))
        }
    }

    @Test func risingMoonShiftsUpAndSettingMoonShiftsDown() {
        var rising = 0, setting = 0
        for (date, el, rr) in day() where el > 0 && el < 25 {
            let later = RotatorController.bodyLook(sun: false, site: Self.site, at: date.addingTimeInterval(300)).el
            let doppler = MoonEME.echoDopplerHz(frequencyHz: 144_120_000, rangeRateKmS: rr)
            if later > el { #expect(doppler > 0); rising += 1 } else { #expect(doppler < 0); setting += 1 }
        }
        #expect(rising > 0 && setting > 0)
    }

    @Test func typicalMagnitudesPerBand() {
        let peak = day().map { abs($0.2) }.max() ?? 0
        let at = { (mhz: Double) in MoonEME.echoDopplerHz(frequencyHz: mhz * 1e6, rangeRateKmS: -peak) }
        // Order of magnitude: ~±400 Hz on 2 m, ~±1.2 kHz on 70 cm, ~±3.5 kHz on 23 cm.
        #expect((250...550).contains(at(144.12)))
        #expect((750...1_650).contains(at(432.05)))
        #expect((2_200...5_000).contains(at(1296.05)))
    }

    @Test func finiteDifferenceMatchesTheGeometry() {
        // The 1 s central difference agrees with a much wider one (smooth range).
        for (date, _, rr) in day().prefix(24) {
            let wide = MoonEME.rangeRateKmS(site: Self.site, at: date, span: 120)
            #expect(abs(rr - wide) < 0.001)
        }
        // At upper transit the observer moves across the line of sight, so the
        // topocentric range rate reduces to the geocentric one (Moon's orbital motion).
        let samples = stride(from: 0.0, to: 86_400, by: 60).map { s -> (Date, Double) in
            let d = Self.start.addingTimeInterval(s)
            return (d, RotatorController.bodyLook(sun: false, site: Self.site, at: d).el)
        }
        guard let transit = samples.max(by: { $0.1 < $1.1 })?.0 else { Issue.record("no transit"); return }
        let topo = MoonEME.rangeRateKmS(site: Self.site, at: transit)
        let jd = transit.timeIntervalSince1970 / 86_400 + 2_440_587.5
        let jd0 = jd - 30.0 / 86_400, jd1 = jd + 30.0 / 86_400
        let geo = (FeatureEngine.moonSolution(jd1).distanceKm - FeatureEngine.moonSolution(jd0).distanceKm) / 60
        #expect(abs(topo - geo) < 0.015, "topo \(topo) geo \(geo)")
        // Away from transit Earth's rotation dominates (up to ω·R·cos φ ≈ 0.36 km/s).
        let peak = day().map { abs($0.2 - geo) }.max() ?? 0
        #expect(peak > 0.2 && peak < 0.45)
    }

    @Test func emeSettingsDefaultAndPersist() throws {
        let t = CATTuning()
        #expect(t.emeFrequencyHz == 144_120_000 && t.emeDoppler == .ownEcho && t.emeMode == .cw)
        var changed = t
        changed.emeFrequencyHz = 1_296_050_000
        changed.emeDoppler = .fixedRX
        changed.emeMode = .usb
        let back = try JSONDecoder().decode(CATTuning.self, from: JSONEncoder().encode(changed))
        #expect(back.emeFrequencyHz == 1_296_050_000 && back.emeDoppler == .fixedRX && back.emeMode == .usb)
        let tp = MoonEME.transponder(frequencyHz: 432_050_000, mode: .cw)
        #expect(tp.uplinkCenter == tp.downlinkCenter && !tp.isLinear)
    }
}

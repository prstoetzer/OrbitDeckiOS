import Testing
import Foundation
@testable import OrbitDeck

// MARK: - 1.2 log/FT4 extras: SAT_MODE, award references, LoTW names, worked-before, call alert

struct LogFT4ExtrasTests {

    private func qso(_ call: String = "W1AW", sat: String = "AO-91", ul: Int64 = 0, dl: Int64 = 0) -> QSORecord {
        var q = QSORecord(utc: Date(timeIntervalSince1970: 1_700_000_000))
        q.call = call; q.sat = sat; q.ulHz = ul; q.dlHz = dl
        return q
    }

    // MARK: SAT_MODE

    @Test func satModeFromBands() {
        #expect(ADIF.satMode(ulHz: 145_850_000, dlHz: 435_250_000) == "V/U")
        #expect(ADIF.satMode(ulHz: 435_640_000, dlHz: 145_960_000) == "U/V")
        #expect(ADIF.satMode(ulHz: 1_268_500_000, dlHz: 2_401_000_000) == "L/S")
        #expect(ADIF.satMode(ulHz: 2_400_100_000, dlHz: 10_489_600_000) == "S/X")
        #expect(ADIF.satMode(ulHz: 145_900_000, dlHz: 29_450_000) == "V/A")
        #expect(ADIF.satMode(ulHz: 21_260_000, dlHz: 29_400_000) == "H/A")
        #expect(ADIF.satMode(ulHz: 5_668_000_000, dlHz: 24_048_000_000) == "C/K")
        // Missing or out-of-band frequencies give nothing.
        #expect(ADIF.satMode(ulHz: 0, dlHz: 435_250_000) == "")
        #expect(ADIF.satMode(ulHz: 145_850_000, dlHz: 0) == "")
        #expect(ADIF.satMode(ulHz: 50_100_000, dlHz: 435_250_000) == "")
    }

    @Test func satModeExportDerivedOrStored() {
        let derived = ADIF.export([qso(ul: 145_850_000, dl: 435_250_000)])
        #expect(derived.contains("<SAT_MODE:3>V/U "))
        var stored = qso(ul: 145_850_000, dl: 435_250_000); stored.satMode = "B"
        let text = ADIF.export([stored])
        #expect(text.contains("<SAT_MODE:1>B "))
        #expect(!text.contains("V/U"))
        #expect(!ADIF.export([qso()]).contains("SAT_MODE"))
    }

    @Test func satModeImport() {
        // An explicit mode that differs from the bands is kept; a matching one stays derived.
        let header = "x <EOH>\n"
        let kept = ADIF.parse(header + "<CALL:4>W1AW <QSO_DATE:8>20240101 <TIME_ON:4>1200 <MODE:2>FM <SAT_MODE:2>VU <FREQ:7>145.850 <FREQ_RX:7>435.250 <EOR>").first
        #expect(kept?.satMode == "VU")
        let same = ADIF.parse(header + "<CALL:4>W1AW <QSO_DATE:8>20240101 <TIME_ON:4>1200 <MODE:2>FM <SAT_MODE:3>v/u <FREQ:7>145.850 <FREQ_RX:7>435.250 <EOR>").first
        #expect(same?.satMode == "")
        #expect(same?.effectiveSatMode == "V/U")
        let none = ADIF.parse(header + "<CALL:4>W1AW <QSO_DATE:8>20240101 <TIME_ON:4>1200 <MODE:2>FM <EOR>").first
        #expect(none?.satMode == "" && none?.call == "W1AW")
    }

    // MARK: Award references

    @Test func awardRefRoundTrip() {
        var q = qso()
        q.myPotaRef = "US-1234,US-5678"; q.mySotaRef = "W4C/CM-001"; q.myWwffRef = "KFF-1234"
        q.potaRef = "K-0059"; q.sotaRef = "G/LD-001"; q.wwffRef = "DLFF-0001"
        let text = ADIF.export([q])
        #expect(text.contains("<MY_POTA_REF:15>US-1234,US-5678 "))
        #expect(text.contains("<MY_SOTA_REF:10>W4C/CM-001 "))
        #expect(text.contains("<MY_WWFF_REF:8>KFF-1234 "))
        #expect(text.contains("<POTA_REF:6>K-0059 "))
        #expect(text.contains("<SOTA_REF:8>G/LD-001 "))
        #expect(text.contains("<WWFF_REF:9>DLFF-0001 "))
        let back = ADIF.parse(text).first
        #expect(back?.myPotaRef == q.myPotaRef && back?.mySotaRef == q.mySotaRef && back?.myWwffRef == q.myWwffRef)
        #expect(back?.potaRef == q.potaRef && back?.sotaRef == q.sotaRef && back?.wwffRef == q.wwffRef)
        // No references, no fields.
        #expect(!ADIF.export([qso()]).contains("_REF"))
    }

    @Test func awardRefImportNormalizes() {
        let text = "x <EOH>\n<CALL:4>W1AW <QSO_DATE:8>20240101 <TIME_ON:4>1200 <MODE:2>FM <POTA_REF:17>us-1234 , us-5678 <EOR>"
        #expect(ADIF.parse(text).first?.potaRef == "US-1234,US-5678")
    }

    @Test func awardRefValidation() {
        #expect(AwardRef.isPlausible("US-1234", .pota))
        #expect(AwardRef.isPlausible("K-1234", .pota))
        #expect(AwardRef.isPlausible("US-12345", .pota))
        #expect(AwardRef.isPlausible("K-0059@US-ME", .pota))
        #expect(AwardRef.isPlausible("US-1234,US-5678", .pota))
        #expect(!AwardRef.isPlausible("US1234", .pota))
        #expect(!AwardRef.isPlausible("US-1234,", .pota))
        #expect(AwardRef.isPlausible("W4C/CM-001", .sota))
        #expect(AwardRef.isPlausible("g/ld-001", .sota))
        #expect(!AwardRef.isPlausible("W4C-CM-001", .sota))
        #expect(AwardRef.isPlausible("KFF-1234", .wwff))
        #expect(AwardRef.isPlausible("DLFF-0001", .wwff))
        #expect(!AwardRef.isPlausible("KFF1234", .wwff))
        #expect(AwardRef.isPlausible("", .wwff))
        #expect(AwardRef.warning("KFF-1234", .wwff) == nil)
        #expect(AwardRef.warning("nonsense", .sota) != nil)
    }

    @Test func defaultRefsFillOnlyEmpty() {
        var config = LoggingConfig()
        config.myPotaRef = " us-1234 "; config.mySotaRef = "W4C/CM-001"
        var q = qso(); q.mySotaRef = "W4C/WM-001"
        config.applyDefaultRefs(to: &q)
        #expect(q.myPotaRef == "US-1234")
        #expect(q.mySotaRef == "W4C/WM-001")
        #expect(q.myWwffRef == "")
    }

    @Test func refEditsInvalidateCloudlogOnly() {
        let old = qso()
        var new = old; new.potaRef = "US-1234"
        #expect(new.uploadFlagsInvalidated(from: old) == [.cloudlog])
        var mode = old; mode.satMode = "B"
        #expect(mode.uploadFlagsInvalidated(from: old) == [.cloudlog])
    }

    // MARK: Back-compat decoding

    @Test func oldLogDecodesWithoutNewFields() throws {
        let json = #"[{"utc":700000000,"call":"W1AW","sat":"AO-91","mode":"FM","dlHz":145960000,"ulHz":435250000}]"#
        let list = try JSONDecoder().decode([QSORecord].self, from: Data(json.utf8))
        let q = try #require(list.first)
        #expect(q.call == "W1AW")
        #expect(q.satMode == "" && q.myPotaRef == "" && q.potaRef == "" && q.sotaRef == "" && q.wwffRef == "")
        #expect(q.effectiveSatMode == "U/V")
        var r = q; r.myPotaRef = "US-1234"; r.satMode = "B"
        #expect(try JSONDecoder().decode(QSORecord.self, from: JSONEncoder().encode(r)) == r)
    }

    @Test func oldConfigDecodesWithoutNewFields() throws {
        let json = #"{"enabled":true,"myCall":"W1AW"}"#
        let c = try JSONDecoder().decode(LoggingConfig.self, from: Data(json.utf8))
        #expect(c.enabled && c.myCall == "W1AW")
        #expect(!c.showAwardRefs && c.myPotaRef == "" && c.mySotaRef == "" && c.myWwffRef == "")
    }

    // MARK: LoTW SAT_NAME

    @Test func lotwNames() {
        let cases: [(String, String)] = [
            ("AO-07", "AO-7"), ("AO-7 (OSCAR 7)", "AO-7"), ("AO-7", "AO-7"),
            ("ISS", "ARISS"), ("ISS (ZARYA)", "ARISS"),
            ("LILACSAT-2", "CAS-3H"), ("CAS-3H", "CAS-3H"),
            ("QMR-KWT-2", "RS95S"), ("QMR-KWT 2 (RS95S)", "RS95S"),
            ("RS-44", "RS-44"), ("DOSAAF-85 (RS-44)", "RS-44"), ("RS-44 (DOSAAF-85)", "RS-44"),
            ("SO-50", "SO-50"), ("SAUDISAT 1C (SO-50)", "SO-50"),
            ("AO-91", "AO-91"), ("FOX-1B (AO-91)", "AO-91"), ("RADFXSAT (FOX-1B)", "AO-91"),
            ("IO-117", "IO-117"), ("GREENCUBE (IO-117)", "IO-117"), ("GREENCUBE", "IO-117"),
            ("HADES-D", "SO-121"), ("HADES-R", "SO-124"), ("HADES-ICM", "SO-125"),
            ("SO-124", "SO-124"), ("SO-125", "SO-125"),
            ("PO-101", "PO-101"), ("QO-100", "QO-100"), ("ES'HAIL-2", "QO-100"),
            ("TEVEL2-3", "TEV2-3"), ("TEVEL-1", "TEVEL1"), ("SONATE-2", "SONATE"),
            ("MESAT1 (MO-122)", "MO-122"), ("HO-113", "HO-113"),
        ]
        for (name, want) in cases {
            #expect(LoTWSatName.resolve(name) == want, "\(name)")
        }
        // Unknown names: never longer than 6 and never with a trailing space.
        let unknown = LoTWSatName.resolve("NEWBIRD (SOMETHINGLONG)")
        #expect(unknown == "NEWBIR")
        #expect(LoTWSatName.resolve("AB CDEFG").count <= 6)
        #expect(!LoTWSatName.resolve("AB CDEFG").hasSuffix(" "))
    }

    // MARK: Worked before

    @Test func workedIndexLookup() {
        let log = [qso("W1AW", sat: "FOX-1B (AO-91)", ul: 0, dl: 0),
                   qso("VE3/K1ABC", sat: "SO-50"),
                   qso("N0CALL/P", sat: "RS-44"),
                   qso("", sat: "AO-91")]
        let w = WorkedIndex(log)
        #expect(w.isWorked("W1AW"))
        #expect(w.isWorked("w1aw", satellite: "AO-91"))
        #expect(!w.isWorked("W1AW", satellite: "SO-50"))
        #expect(w.isWorked("K1ABC"))
        #expect(w.isWorked("K1ABC/P", satellite: "SAUDISAT 1C (SO-50)"))
        #expect(w.isWorked("N0CALL", satellite: "RS-44"))
        #expect(!w.isWorked("K9XYZ"))
        #expect(w.calls(in: .off, satellite: "AO-91").isEmpty)
        #expect(w.calls(in: .anySatellite, satellite: "").contains("W1AW"))
        #expect(!WorkedIndex.contains(w.calls(in: .thisSatellite, satellite: "RS-44"), call: "W1AW"))
    }

    @MainActor @Test func storeWorkedIndexFollowsLog() {
        let store = QSOStore()
        #expect(!store.workedIndex.isWorked("W1AW"))
        store.qsos = [qso("W1AW")]
        #expect(store.workedIndex.isWorked("W1AW"))
        store.qsos[0].call = "K1ABC"
        #expect(!store.workedIndex.isWorked("W1AW"))
        #expect(store.workedIndex.isWorked("K1ABC"))
    }

    // MARK: Call alert rate limit

    @Test func callAlertLimiter() {
        var l = FT4CallAlertLimiter()
        let t0 = Date(timeIntervalSince1970: 1_000)
        do { let ok = l.shouldAlert(callers: ["W1AW"], slot: 10, now: t0); #expect(ok) }
        // Same slot again (subtraction pass): no.
        do { let ok = l.shouldAlert(callers: ["K1ABC"], slot: 10, now: t0); #expect(!ok) }
        // Same caller next slot (their report): no.
        do { let ok = l.shouldAlert(callers: ["W1AW"], slot: 11, now: t0.addingTimeInterval(7.5)); #expect(!ok) }
        // A new caller: yes.
        do { let ok = l.shouldAlert(callers: ["W1AW", "K1ABC"], slot: 12, now: t0.addingTimeInterval(15)); #expect(ok) }
        // After the cooldown the first caller alerts again.
        do { let ok = l.shouldAlert(callers: ["W1AW"], slot: 30, now: t0.addingTimeInterval(130)); #expect(ok) }
        do { let ok = l.shouldAlert(callers: [], slot: 31, now: t0.addingTimeInterval(140)); #expect(!ok) }
    }
}

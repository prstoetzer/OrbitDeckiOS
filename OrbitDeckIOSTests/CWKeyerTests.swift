import Testing
import Foundation
@testable import OrbitDeck

// MARK: - CW keyer: CAT frames, macros, timing and the transmitter claim

struct CWKeyerCodecTests {

    // MARK: Icom CI-V 17

    @Test func civSendCWFrameLayout() {
        let frames = CATCodec.civSendCW(addr: 0xA2, text: "cq de w1aw")
        #expect(frames.count == 1)
        #expect(frames[0] == [0xFE, 0xFE, 0xA2, 0xE0, 0x17] + Array("CQ DE W1AW".utf8) + [0xFD])
    }

    @Test func civSendCWChunksAtThirtyCharacters() {
        let text = String(repeating: "ABCDEFGHIJ", count: 7)       // 70 characters
        let frames = CATCodec.civSendCW(addr: 0x7C, text: text)
        #expect(frames.count == 3)
        // FE FE addr E0 17 … FD: payload = frame minus 6 framing bytes.
        #expect(frames.map { $0.count - 6 } == [30, 30, 10])
        let joined = frames.flatMap { $0.dropFirst(5).dropLast() }
        #expect(String(decoding: joined, as: UTF8.self) == text)
    }

    @Test func civCharacterSetKeepsPunctuationAndDropsTheRest() {
        #expect(CATCodec.cwSendable("w1aw/p qrz? 5nn.", dialect: .civ) == "W1AW/P QRZ? 5NN.")
        #expect(CATCodec.cwSendable("tu✓ 7~3#*^!é", dialect: .civ) == "TU 73")
        #expect(CATCodec.cwSendable("a=b+c", dialect: .civ) == "A=B+C")
        #expect(CATCodec.cwSendable("line1\nline2\tx", dialect: .civ) == "LINE1 LINE2 X")
        // Dropped characters never reach the frame.
        let f = CATCodec.civSendCW(addr: 0xA4, text: "#*~")
        #expect(f.isEmpty)
    }

    @Test func civStopFrame() {
        #expect(CATCodec.civStopCW(addr: 0xA2) == [0xFE, 0xFE, 0xA2, 0xE0, 0x17, 0xFF, 0xFD])
    }

    @Test func icomKeyerLevelMapsSixToFortyEightWPM() {
        #expect(CATCodec.civKeyerLevel(wpm: 6) == 0)
        #expect(CATCodec.civKeyerLevel(wpm: 48) == 255)
        #expect(CATCodec.civKeyerLevel(wpm: 27) == 128)          // (21 × 255 / 42).rounded()
        #expect(CATCodec.civKeyerLevel(wpm: 20) == 85)
        #expect(CATCodec.civKeyerLevel(wpm: 2) == 0)              // clamped
        #expect(CATCodec.civKeyerLevel(wpm: 60) == 255)
        // Monotonic over the range.
        let levels = (6...48).map { CATCodec.civKeyerLevel(wpm: $0) }
        #expect(levels == levels.sorted())
    }

    @Test func icomKeyerSpeedIsTwoBCDBytes() {
        #expect(CATCodec.civSetKeyerSpeed(addr: 0xA2, wpm: 48) == [0xFE, 0xFE, 0xA2, 0xE0, 0x14, 0x0C, 0x02, 0x55, 0xFD])
        #expect(CATCodec.civSetKeyerSpeed(addr: 0xA2, wpm: 20) == [0xFE, 0xFE, 0xA2, 0xE0, 0x14, 0x0C, 0x00, 0x85, 0xFD])
        #expect(CATCodec.civSetKeyerSpeed(addr: 0xA2, wpm: 27) == [0xFE, 0xFE, 0xA2, 0xE0, 0x14, 0x0C, 0x01, 0x28, 0xFD])
        #expect(CATCodec.civSetKeyerSpeed(addr: 0xA2, wpm: 6) == [0xFE, 0xFE, 0xA2, 0xE0, 0x14, 0x0C, 0x00, 0x00, 0xFD])
    }

    // MARK: Kenwood KY / KS

    @Test func kenwoodKYPadsToTwentyFourCharacters() {
        let frames = CATCodec.kwSendCW(text: "cq sat")
        #expect(frames.count == 1)
        let s = String(decoding: frames[0], as: UTF8.self)
        #expect(s == "KY CQ SAT" + String(repeating: " ", count: 18) + ";")
        #expect(s.count == 3 + 24 + 1)
    }

    @Test func kenwoodKYChunksAtTwentyFour() {
        let text = String(repeating: "W1AW ", count: 10)            // 50 characters
        let frames = CATCodec.kwSendCW(text: text).map { String(decoding: $0, as: UTF8.self) }
        #expect(frames.count == 3)
        #expect(frames.allSatisfy { $0.hasPrefix("KY ") && $0.hasSuffix(";") && $0.count == 28 })
        let body = frames.map { String($0.dropFirst(3).dropLast()) }.joined()
        #expect(body.hasPrefix(text))
        #expect(body.dropFirst(text.count).allSatisfy { $0 == " " })   // only padding after the text
    }

    @Test func kenwoodCharacterSetIsTheCommonSubset() {
        #expect(CATCodec.cwSendable("k1abc/m?", dialect: .kenwood) == "K1ABC/M?")
        #expect(CATCodec.cwSendable("a@b:c'd\"", dialect: .kenwood) == "ABCD")
    }

    @Test func kenwoodBufferStatusParse() {
        #expect(CATCodec.kwParseCWBufferFull(Array("KY0;".utf8)) == false)
        #expect(CATCodec.kwParseCWBufferFull(Array("KY1;".utf8)) == true)
        #expect(CATCodec.kwParseCWBufferFull(Array("FA00145900000;KY1;".utf8)) == true)
        #expect(CATCodec.kwParseCWBufferFull(Array("?;".utf8)) == nil)
        #expect(CATCodec.kwParseCWBufferFull([]) == nil)
        #expect(CATCodec.kwReadCWBuffer == Array("KY;".utf8))
        #expect(CATCodec.kwStopCW == Array("KY0;".utf8))
    }

    @Test func kenwoodKSIsThreeDigitsClamped() {
        #expect(String(decoding: CATCodec.kwSetKeyerSpeed(wpm: 20), as: UTF8.self) == "KS020;")
        #expect(String(decoding: CATCodec.kwSetKeyerSpeed(wpm: 5), as: UTF8.self) == "KS005;")
        #expect(String(decoding: CATCodec.kwSetKeyerSpeed(wpm: 99), as: UTF8.self) == "KS060;")
        #expect(String(decoding: CATCodec.kwSetKeyerSpeed(wpm: 5, range: 10...60), as: UTF8.self) == "KS010;")
        #expect(RadioCatalog.spec(id: "TS-2000")?.kenwoodKeyerWPMRange == 10...60)
    }

    // MARK: Which radios have a CAT keyer

    @Test func keyerDialectPerRadio() {
        #expect(RadioCatalog.spec(id: "IC-9700")?.cwKeyer == .civ)
        #expect(RadioCatalog.spec(id: "IC-705")?.cwKeyer == .civ)
        #expect(RadioCatalog.spec(id: "TS-2000")?.cwKeyer == .kenwood)
        #expect(RadioCatalog.spec(id: "TS-590SG")?.cwKeyer == .kenwood)
        #expect(RadioCatalog.spec(id: "FT-817")?.cwKeyer == nil)
        #expect(RadioCatalog.spec(id: "TS-790")?.cwKeyer == nil)
        #expect(RadioCatalog.spec(id: "IC-R8600")?.cwKeyer == nil)
        #expect(RadioCatalog.rigctld.cwKeyer == nil)
        #expect(RadioCatalog.spec(id: "FT-817")?.cwKeyerUnavailableReason != nil)
        #expect(RadioCatalog.spec(id: "IC-9700")?.cwKeyerUnavailableReason == nil)
    }
}

struct CWMacroTests {
    private let ctx = CWMacroContext(myCall: "w1aw", call: "k1abc", myGrid: "FN31", rst: "5nn", satellite: "RS-44")

    @Test func substitutesEveryToken() {
        let r = CWMacroExpander.expand("{CALL} DE {MYCALL} {RST} {GRID} {MYGRID} {SAT}", ctx)
        #expect(r.text == "K1ABC DE W1AW 5NN FN31 FN31 RS-44")
        #expect(!r.saveQSO)
    }

    @Test func tokensAreCaseInsensitive() {
        #expect(CWMacroExpander.expand("{mycall} {Call}", ctx).text == "W1AW K1ABC")
    }

    @Test func saveQSOIsDetectedAndNotSent() {
        let r = CWMacroExpander.expand("{CALL} TU 73 {SAVEQSO}", ctx)
        #expect(r.text == "K1ABC TU 73")
        #expect(r.saveQSO)
        #expect(CWMacroExpander.expand("{saveqso}", ctx) == .init(text: "", saveQSO: true))
        #expect(CWMacroExpander.savesQSO("TU {SaveQSO}"))
        #expect(!CWMacroExpander.savesQSO("TU 73"))
    }

    @Test func emptyAndUnknownTokensLeaveNoGaps() {
        var c = ctx
        c.call = ""
        #expect(CWMacroExpander.expand("{CALL} {RST} {MYGRID}", c).text == "5NN FN31")
        #expect(CWMacroExpander.expand("CQ {BOGUS} SAT", ctx).text == "CQ SAT")
        // An unclosed brace is just text (the keyer's character filter drops the brace).
        #expect(CWMacroExpander.expand("CQ {MYCALL", ctx).text == "CQ {MYCALL")
    }

    @Test func defaultsAreTwelveAndIncludeSaveQSO() {
        #expect(CWMacro.defaults.count == 12)
        #expect(CWMacro.defaults.contains { CWMacroExpander.savesQSO($0.text) })
        #expect(CWMacro.defaults.first?.text.contains("CQ") == true)
    }

    @Test func settingsKeepTwelveSlotsAndRoundTrip() throws {
        var s = CWSettings()
        s.macros = Array(CWMacro.defaults.prefix(3))
        s.keyerWPM = 99
        let n = s.normalized
        #expect(n.macros.count == 12)
        #expect(n.keyerWPM == 60)
        let data = try JSONEncoder().encode(n)
        let back = try JSONDecoder().decode(CWSettings.self, from: data)
        #expect(back.macros == n.macros && back.keyerWPM == 60)
        // A blob saved before the keyer existed decodes with its defaults.
        let old = try JSONDecoder().decode(CWSettings.self, from: Data(#"{"afc":false}"#.utf8))
        #expect(!old.keyerEnabled && old.macros == CWMacro.defaults && !old.afc && old.keyerMethod == .auto)
    }

    @Test func cutNumbersBecomeDigitsInTheLog() {
        #expect(CWKeyer.logRST("5NN") == "599")
        #expect(CWKeyer.logRST("5nn") == "599")
        #expect(CWKeyer.logRST("599") == "599")
        #expect(CWKeyer.logRST("4T9") == "409")
    }
}

struct CWTimingAndMCWTests {
    @Test func parisIsFiftyUnits() {
        // "PARIS " is the standard word: 50 units, so 20 WPM = 3 s per word (unit = 60 ms).
        let units = "PARIS ".reduce(0) { $0 + CWTiming.units($1) }
        #expect(units == 50)
        #expect(abs(CWTiming.seconds("PARIS ", wpm: 20) - 3.0) < 1e-9)
        #expect(CWTiming.units("#") == 0)
    }

    @Test func mcwAudioLastsAsLongAsTheTiming() {
        var phase = 0.0
        let rate = 8000.0
        let samples = CWAudio.synthesize("PARIS ", wpm: 20, toneHz: 700, rate: rate, amplitude: 0.5, phase: &phase)
        #expect(abs(Double(samples.count) / rate - CWTiming.seconds("PARIS ", wpm: 20)) < 0.01)
        #expect(samples.map { abs($0) }.max() ?? 0 <= 0.5 + 1e-6)
        // Elements start and end at zero (shaped edges, no clicks).
        #expect(samples.first == 0)
        let unit = Int(1.2 / 20 * rate)
        // "E" = one dit then the character gap: the gap is silent.
        var p = 0.0
        let e = CWAudio.synthesize("E", wpm: 20, toneHz: 700, rate: rate, amplitude: 1, phase: &p)
        #expect(e.count == 4 * unit)
        #expect(e[unit...].allSatisfy { $0 == 0 })
        #expect(e[..<unit].contains { abs($0) > 0.9 })
    }

    @Test func mcwCharacterSetFollowsTheMorseTable() {
        #expect(CWAudio.sendable("cq de w1aw/p ✓") == "CQ DE W1AW/P ")
        #expect(CWKeyer.sendable("a@b", method: .mcw(catPTT: false)) == "A@B")
        #expect(CWKeyer.sendable("a@b", method: .radioKeyer(.kenwood)) == "AB")
    }
}

struct CWUplinkTuningTests {
    @Test func cwUplinkOffsetPutsTheCarrierAtThePitch() {
        var t = CATTuning()
        t.cwUplink = true
        t.cwPitchHz = 600
        // Non-inverting, USB downlink: the uplink carrier goes 600 Hz up.
        #expect(t.cwUplinkOffsetHz(downlink: .usb, invert: false) == 600)
        // Inverting transponder (RS-44 style, LSB up / USB down): the uplink goes down.
        #expect(t.cwUplinkOffsetHz(downlink: .usb, invert: true) == -600)
        #expect(t.cwUplinkOffsetHz(downlink: .lsb, invert: false) == -600)
        // Both legs in CW: the CW receiver supplies the pitch.
        t.linearCW = true
        #expect(t.cwUplinkOffsetHz(downlink: .usb, invert: false) == 0)
        t.linearCW = false
        t.cwUplink = false
        #expect(t.cwUplinkOffsetHz(downlink: .usb, invert: false) == 0)
    }

    @Test func cwOnUplinkOnlyOnLinearTransponders() {
        var t = CATTuning()
        #expect(!t.cwOnUplink(linear: true, digital: false))
        t.cwUplink = true
        #expect(t.cwOnUplink(linear: true, digital: false))
        #expect(!t.cwOnUplink(linear: false, digital: false))
        #expect(!t.cwOnUplink(linear: true, digital: true))      // FT4 keeps SSB
    }

    @Test func cwUplinkSettingRoundTrips() throws {
        var c = CATConfig()
        c.tuning.cwUplink = true
        c.tuning.cwPitchHz = 650
        let back = try JSONDecoder().decode(CATConfig.self, from: JSONEncoder().encode(c))
        #expect(back.tuning.cwUplink && back.tuning.cwPitchHz == 650)
    }
}

// MARK: - The CW keyer's claim on the transmitter

@MainActor
struct CWTransmitterClaimTests {
    private final class Radio {
        var frames: [String] = []
        func port() -> PTTAuthority.Port {
            PTTAuthority.Port(
                key: { _ in self.frames.append("key"); return .keyed },
                unkey: { self.frames.append("unkey"); return true },
                sleep: { _ in try? await Task.sleep(nanoseconds: 1_000_000) },
                schedule: { _, _ in })
        }
    }

    @Test func claimBlocksOtherOwnersWithoutAPTTFrame() async {
        let radio = Radio()
        let ptt = PTTAuthority(port: radio.port())
        let lease = ptt.claim(.cw)
        #expect(lease?.owner == .cw)
        #expect(ptt.holder == .cw && ptt.isKeyed)
        #expect(await ptt.acquire(.ft4) == nil)              // refused while CW sends
        #expect(ptt.claim(.cw) == nil)
        let op = ptt.release(lease)
        #expect(op == nil)                                   // nothing to unkey
        #expect(ptt.holder == nil)
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(radio.frames.isEmpty)
        // FT4 can key again afterwards.
        let ft4 = await ptt.acquire(.ft4)
        #expect(ft4 != nil && radio.frames == ["key"])
    }

    @Test func forcedReleaseOfAClaimTellsTheKeyer() {
        let radio = Radio()
        let ptt = PTTAuthority(port: radio.port())
        var forced: PTTLease?
        ptt.onForcedRelease = { lease, _ in forced = lease }
        let lease = ptt.claim(.cw)
        ptt.releaseAll(reason: "Stop all")
        #expect(forced == lease && ptt.holder == nil)
    }

    @Test func cwOwnerLimits() {
        #expect(PTTOwner.cw.maxKeySeconds <= PTTAuthority.globalMaxKeySeconds)
        #expect(!PTTOwner.cw.continuesInBackground)
    }
}

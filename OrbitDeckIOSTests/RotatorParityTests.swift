import Testing
import Foundation
@testable import OrbitDeck

// MARK: - Rotator parity: end-stop guard, GS-232 command gap, DCU-1/RT-21, AntRunner, SPID over TCP

struct RotatorAzGuardTests {
    private func r(_ az: Double, _ prev: Double?, _ range: RotAzRange = .az360, h: Double = 5) -> Double {
        RotatorAzGuard.resolve(az, previous: prev, range: range, hysteresis: h)
    }

    @Test func az360StaysInsideTheStops() {
        // 350° -> 10°: the absolute command is 10, so the rotator turns the long way
        // through 180°; nothing outside 0…360 is ever produced.
        #expect(r(10, 350) == 10)
        #expect(r(-5, nil) == 355)
        #expect(r(370, nil) == 10)
        for az in stride(from: -720.0, through: 720, by: 7.5) {
            for prev in [nil, 0, 90, 180, 270, 360] as [Double?] {
                let v = r(az, prev)
                #expect(v >= 0 && v <= 360)
            }
        }
    }

    @Test func az360HoldsOnItsSideNearNorth() {
        // Coming from the west side (high), a target just past North holds at 360.
        #expect(r(2, 358) == 360)
        #expect(r(0.5, 360) == 360)
        // Clearly past: commit (long way round).
        #expect(r(6, 360) == 6)
        // Coming from the east side (low), a target just west of North holds at 0.
        #expect(r(358, 3) == 0)
        #expect(r(354, 0) == 354)
    }

    @Test func az360HoverNearNorthDoesNotOscillate() {
        // Azimuth wobbling 359 ↔ 1 ↔ 3 ↔ 357: the commands stay on one side.
        var prev: Double? = 355
        var commands: [Double] = []
        for t in [357.0, 359, 1, 359, 2, 358, 1, 3, 359, 4] {
            let v = r(t, prev)
            commands.append(v)
            prev = v
        }
        #expect(commands.allSatisfy { $0 > 180 })
        // Once clearly past and committed to the low side, it stays low.
        prev = r(8, 360)
        #expect(prev == 8)
        for t in [4.0, 1, 359, 357, 2] {
            let v = r(t, prev)
            #expect(v < 180)
            prev = v
        }
    }

    @Test func parkNearNorthIsNotRepeated() {
        // Parked at 0 after a pass that ended on the high side: the guard holds at 360
        // every tick, and the send gate sends it once.
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var gate = RotatorSendGate()
        var prev: Double? = 358
        var sends = 0
        for i in 0..<20 {
            let az = r(0, prev)
            let now = t0.addingTimeInterval(Double(i))
            if gate.shouldSend(az: az, el: 0, deadband: 3, azimuthOnly: false, keepaliveSec: nil, now: now) {
                sends += 1
                gate.recordSuccess(az: az, el: 0, now: now)
                prev = az
            }
        }
        #expect(sends == 1)
        #expect(prev == 360)
    }

    @Test func noHysteresisForExplicitBearings() {
        #expect(r(2, 358, h: 0) == 2)
        #expect(r(358, 2, h: 0) == 358)
    }

    @Test func az180SeamIsSouth() {
        #expect(r(0, nil, .az180) == 0)
        #expect(r(190, nil, .az180) == -170)
        #expect(r(180, nil, .az180) == 180)
        // Hovering about South: hold on the current side.
        #expect(r(182, 178, .az180) == 180)          // -178 from the east side holds at +180
        #expect(r(178, -178, .az180) == -180)
        #expect(r(190, 180, .az180) == -170)         // clearly past
        // North is mid-range: no hold at all.
        #expect(r(359, 1, .az180) == -1)
        #expect(r(1, -1, .az180) == 1)
    }

    @Test func az450UsesTheOverlap() {
        // NW -> NE across North: stays on the upper turn, no full rotation.
        #expect(r(2, 355, .az450) == 362)
        #expect(r(60, 400, .az450) == 420)
        // Lower turn stays low.
        #expect(r(30, 10, .az450) == 30)
        // Pre-committed input (≥ 360) is honored.
        #expect(r(390, 20, .az450) == 390)
        // At the 450 stop, a target just past 90 holds at 450 until clearly past.
        #expect(r(92, 448, .az450) == 450)
        #expect(r(100, 450, .az450) == 100)
        // Lower stop: a target just west of North from the lower turn holds at 0.
        #expect(r(358, 2, .az450) == 0)
        for az in stride(from: -400.0, through: 800, by: 11) {
            let v = r(az, 200, .az450)
            #expect(v >= 0 && v <= 450)
        }
    }
}

struct RotatorCommandPacerTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 5_000)

    @Test func gapIsEnforced() {
        var p = RotatorCommandPacer()
        #expect(p.delay(gapSec: 0.15, now: t0) == 0)        // nothing sent yet
        p.didSend(at: t0)
        #expect(abs(p.delay(gapSec: 0.15, now: t0.addingTimeInterval(0.05)) - 0.10) < 1e-9)
        #expect(p.delay(gapSec: 0.15, now: t0.addingTimeInterval(0.2)) == 0)
        #expect(p.delay(gapSec: 0, now: t0) == 0)           // gap off
        p.reset()
        #expect(p.delay(gapSec: 1, now: t0) == 0)
    }

    @Test func onlyTheLatestQueuedPointIsSent() {
        var p = RotatorCommandPacer()
        let a = p.enqueue(), b = p.enqueue(), c = p.enqueue()
        #expect(!p.isLatest(a) && !p.isLatest(b) && p.isLatest(c))
        // Simulate: three targets queued during one gap; after it, only c goes out.
        let targets = [a: 100.0, b: 101.0, c: 102.0]
        let sent = targets.filter { p.isLatest($0.key) }.map(\.value)
        #expect(sent == [102])
    }

    @Test func configRangeAndDefault() {
        let c = RotatorConfig()
        #expect(c.gs232GapMs >= 100 && c.gs232GapMs <= 200)
        #expect(RotatorConfig.gs232GapRange == 0...1000)
    }
}

struct RotatorDCU1Tests {
    private func s(_ b: [UInt8]) -> String { String(decoding: b, as: UTF8.self) }

    @Test func dcu1Frames() {
        #expect(s(RotatorCodec.point(.dcu1, az: 123.4, el: 30)) == "AP1123;AM1;")
        #expect(s(RotatorCodec.point(.dcu1, az: 5, el: 0)) == "AP1005;AM1;")
        #expect(s(RotatorCodec.point(.dcu1, az: 360, el: 0)) == "AP1000;AM1;")
        #expect(s(RotatorCodec.point(.dcu1, az: -10, el: 0)) == "AP1350;AM1;")
        #expect(s(RotatorCodec.positionQuery(.dcu1)!) == "AI1;")
        #expect(s(RotatorCodec.stop(.dcu1)) == ";")
    }

    @Test func rt21Frames() {
        #expect(s(RotatorCodec.point(.rt21, az: 123.44, el: 30)) == "AP1123.4\r;")
        #expect(s(RotatorCodec.point(.rt21, az: 7, el: 0)) == "AP1007.0\r;")
        #expect(s(RotatorCodec.point(.rt21, az: 359.96, el: 0)) == "AP1000.0\r;")
        #expect(s(RotatorCodec.positionQuery(.rt21)!) == "BI1;")
        #expect(s(RotatorCodec.stop(.rt21)) == ";")
    }

    @Test func parsesHeadingReplies() {
        #expect(RotatorCodec.completePosition(.dcu1, Array("123;".utf8))?.az == 123)
        #expect(RotatorCodec.completePosition(.rt21, [0x01] + Array("045.6;".utf8))?.az == 45.6)
        #expect(RotatorCodec.completePosition(.dcu1, Array("12".utf8)) == nil)      // split, not yet terminated
        #expect(RotatorCodec.completePosition(.dcu1, Array("123;".utf8))?.el == 0)
    }

    @Test func protocolTraits() {
        #expect(RotatorProtocolKind.dcu1.defaultBaud == 4800)
        #expect(RotatorProtocolKind.rt21.defaultBaud == 4800)
        #expect(RotatorProtocolKind.rt21.isSerial && RotatorProtocolKind.rt21.supportsReadBack)
        var c = RotatorConfig(); c.proto = .rt21
        #expect(c.azimuthOnly && !c.flipEnabled)
    }
}

struct RotatorAntRunnerTests {
    private func s(_ b: [UInt8]) -> String { String(decoding: b, as: UTF8.self) }

    @Test func moveCommand() {
        #expect(s(RotatorCodec.point(.antRunner, az: 123.46, el: 45, feed: 1500)) == "G90 G1 X123.5 Y45.0 F1500\n")
        #expect(s(RotatorCodec.point(.antRunner, az: -90, el: -5)) == "G90 G1 X-90.0 Y0.0 F2000\n")
        #expect(s(RotatorCodec.positionQuery(.antRunner)!) == "?")
        #expect(s(RotatorCodec.stop(.antRunner)) == "!")
        #expect(RotatorProtocolKind.antRunner.isSerial && RotatorProtocolKind.antRunner.defaultBaud == 115200)
    }

    @Test func statusParsing() {
        let v11 = Array("<Idle|MPos:123.000,45.500,0.000|FS:0,0>\r\n".utf8)
        let p = RotatorCodec.completePosition(.antRunner, v11)
        #expect(p?.az == 123 && p?.el == 45.5)
        let v09 = Array("<Run,MPos:-10.000,5.000,0.000,WPos:0.000,0.000,0.000>".utf8)
        #expect(RotatorCodec.completePosition(.antRunner, v09)?.az == -10)
        let wpos = Array("<Jog|WPos:200.0,30.0,0.0|FS:100,0>".utf8)
        #expect(RotatorCodec.completePosition(.antRunner, wpos)?.el == 30)
        #expect(RotatorCodec.completePosition(.antRunner, Array("<Idle|MPos:12".utf8)) == nil)
        // A stray "ok" before the report doesn't confuse the parser.
        #expect(RotatorCodec.completePosition(.antRunner, Array("ok\r\n<Idle|MPos:1.0,2.0,0.0>".utf8))?.az == 1)
    }

    @Test func lineReplies() {
        #expect(RotatorCodec.grblReply(Array("ok\r\n".utf8)) == .ok)
        #expect(RotatorCodec.grblReply(Array("error:9\r\n".utf8)) == .rejected("error:9"))
        #expect(RotatorCodec.grblReply(Array("ALARM:1\r\n".utf8)) == .rejected("ALARM:1"))
        #expect(RotatorCodec.grblReply(Array("err".utf8)) == nil)                     // split mid-line
        #expect(RotatorCodec.grblReply(Array("Grbl 1.1h ['$' for help]\r\n".utf8)) == nil)
        #expect(RotatorCodec.grblReply(Array("[MSG:Reset to continue]\r\nerror:9\r\n".utf8)) == .rejected("error:9"))
        // One error reply is one rejection: a single line, never two.
        #expect(RotatorCodec.grblReply(Array("error:20\r\nok\r\n".utf8)) == .rejected("error:20"))
    }
}

struct RotatorSPIDNetTests {
    @Test func tcpReusesTheRot2ProgCodec() {
        #expect(RotatorCodec.point(.spidNet, az: 123, el: 45) == RotatorCodec.point(.spid, az: 123, el: 45))
        #expect(RotatorCodec.stop(.spidNet) == RotatorCodec.stop(.spid))
        #expect(RotatorCodec.positionQuery(.spidNet) == RotatorCodec.spidStatus)
        let reply: [UInt8] = [0x57, 0, 4, 8, 3, 1, 0, 4, 0, 5, 1, 0x20]   // az 123, el 45
        let p = RotatorCodec.completePosition(.spidNet, reply)
        #expect(p?.az == 123 && p?.el == 45)
        let k = RotatorProtocolKind.spidNet
        #expect(k.isNetwork && k.usesTCP && k.defaultPort == 23 && k.isSPID && k.supportsReadBack)
    }

    @Test func belowHorizonParkIsOptIn() {
        // Default: clamped at 0.
        #expect(RotatorCodec.point(.spid, az: 0, el: -10) == RotatorCodec.point(.spid, az: 0, el: 0))
        // Allowed: -10° encodes as 350 (el + 360), floored at the SPID minimum.
        let f = RotatorCodec.point(.spidNet, az: 0, el: -10, negativeEl: true)
        #expect(Array(f[6...9]) == [0, 3, 5, 0])
        let floor = RotatorCodec.point(.spid, az: 0, el: -90, negativeEl: true)
        #expect(floor == RotatorCodec.point(.spid, az: 0, el: Double(RotatorConfig.spidMinElevation), negativeEl: true))

        var c = RotatorConfig(); c.proto = .spidNet; c.parkEl = -10
        #expect(c.minCommandEl == 0)
        c.spidNegativeEl = true
        #expect(c.minCommandEl == -10)
        c.proto = .gs232
        #expect(c.minCommandEl == 0)
    }

    @Test func newConfigFieldsRoundTrip() throws {
        var c = RotatorConfig()
        c.gs232GapMs = 400; c.spidNegativeEl = true; c.grblFeed = 900
        let d = try JSONDecoder().decode(RotatorConfig.self, from: JSONEncoder().encode(c))
        #expect(d == c)
        // An old saved config without the new keys decodes with the defaults.
        let old = try JSONDecoder().decode(RotatorConfig.self, from: Data(#"{"enabled":true,"proto":"spid"}"#.utf8))
        #expect(old.gs232GapMs == 150 && !old.spidNegativeEl && old.grblFeed == 2000)
    }
}

import Testing
import Foundation
@testable import OrbitDeck

// G3RUH 9600 modem: NRZI and scrambler properties, and loopback through a noisy,
// band-limited channel (white Gaussian noise at a given Eb/N0, a soft top end, an
// AC-coupled input), polarity inversion, back-to-back frames and pure noise.

struct G3RUHRobustnessTests {
    /// Deterministic Gaussian noise (64-bit LCG + Box–Muller).
    private struct Gauss {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func next() -> Double { (-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform()) }
    }

    private func frame(_ i: Int) -> AX25Frame {
        AX25Frame(destination: AX25Address(call: "APZODK"), source: AX25Address(call: "N8HM", ssid: 7),
                  digipeaters: [AX25Address(call: "ARISS")],
                  info: Array("Frame \(i) at 9600 baud: =3854.00N/07702.00W-test".utf8))
    }

    private func onePoleLowPass(_ x: [Float], hz: Double, fs: Double) -> [Float] {
        let a = 1 - exp(-2 * Double.pi * hz / fs)
        var y = 0.0
        return x.map { y += (Double($0) - y) * a; return Float(y) }
    }

    private func onePoleHighPass(_ x: [Float], hz: Double, fs: Double) -> [Float] {
        let a = 1 - exp(-2 * Double.pi * hz / fs)
        var y = 0.0
        return x.map { y += (Double($0) - y) * a; return $0 - Float(y) }
    }

    /// Fraction of `trials` frames decoded after `channel` and white noise at `ebN0` dB
    /// (Eb from the channel output's mean power × samples per bit, N0 = 2σ²).
    private func decodeRate(fs: Double, ebN0: Double, trials: Int, invert: Bool = false,
                            equalizers: [G3RUHDemodulator.Equalizer] = G3RUHDemodulator.defaultEqualizers,
                            channel: ([Float]) -> [Float] = { $0 }) -> Double {
        var g = Gauss(state: UInt64(ebN0 * 1000) + UInt64(fs))
        var decoded = 0
        for i in 0..<trials {
            let f = frame(i)
            let clean = channel(G3RUHModulator.transmission(f, sampleRate: fs, txDelayMs: 50, amplitude: 0.3))
            let power = clean.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(clean.count)
            let sigma = (power * (fs / G3RUHModulator.baud) / (2 * pow(10, ebN0 / 10))).squareRoot()
            let pad = [Float](repeating: 0, count: Int(fs / 50))
            let audio = (pad + clean + pad).map { Float(Double(invert ? -$0 : $0) + sigma * g.next()) }
            if G3RUHDemodulator(sampleRate: fs, equalizers: equalizers).process(audio).contains(f) { decoded += 1 }
        }
        return Double(decoded) / Double(trials)
    }

    // MARK: Line coding

    @Test func nrziMarksZerosWithATransition() {
        // HDLC.encode returns NRZI line levels: a 0 toggles, a 1 holds. The opening
        // flag 0x7E (sent LSB first: 0 1 1 1 1 1 1 0) from an idle-high line:
        let levels = HDLC.encode(Array("x".utf8), preambleFlags: 1, postambleFlags: 1)
        #expect(Array(levels.prefix(8)) == [false, false, false, false, false, false, false, true])
        // Decoding only looks at transitions, so an inverted line decodes the same.
        let body = frame(1).encoded()
        let line = HDLC.encode(body, preambleFlags: 2)
        for inverted in [false, true] {
            var rx = HDLC.Decoder()
            let out = line.compactMap { rx.push(level: inverted ? !$0 : $0) }
            #expect(out == [body])
        }
    }

    @Test func descramblerRecoversFromALineBitError() {
        var s = UInt32(5)
        let bits = (0..<600).map { _ -> Bool in s = s &* 1_664_525 &+ 1_013_904_223; return s >> 31 == 1 }
        var tx = G3RUHScrambler()
        var line = bits.map { tx.scramble($0) }
        line[300].toggle()
        var rx = G3RUHScrambler()
        let out = line.map { rx.descramble($0) }
        // One channel error becomes exactly three output errors (taps 0, 12, 17), then
        // the descrambler is back in sync with no reset.
        #expect(out.indices.filter { out[$0] != bits[$0] } == [300, 312, 317])
    }

    // MARK: Loopback

    @Test(arguments: [48_000.0, 44_100.0])
    func cleanLoopbackBothPolarities(fs: Double) {
        #expect(decodeRate(fs: fs, ebN0: 60, trials: 5) == 1)
        #expect(decodeRate(fs: fs, ebN0: 60, trials: 5, invert: true) == 1)
    }

    @Test(arguments: [48_000.0, 44_100.0])
    func decodesInWhiteNoise(fs: Double) {
        // Measured: 12 dB → 100%, 10 dB → ~97%, 8 dB → ~50–70% (frames of ~70 bytes).
        let at12 = decodeRate(fs: fs, ebN0: 12, trials: 20)
        let at10 = decodeRate(fs: fs, ebN0: 10, trials: 20)
        let at10Inverted = decodeRate(fs: fs, ebN0: 10, trials: 20, invert: true)
        print("G3RUH \(Int(fs)) Hz: Eb/N0 12 dB \(at12), 10 dB \(at10), 10 dB inverted \(at10Inverted)")
        #expect(at12 >= 0.95)
        #expect(at10 >= 0.8)
        #expect(at10Inverted >= 0.8)
    }

    @Test(arguments: [48_000.0, 44_100.0])
    func equalizersHandleSoftTopEndAndACCoupling(fs: Double) {
        // A data port that rolls off from 2 kHz, and a 200 Hz AC-coupled input: the
        // flat branch alone loses frames to the closed eye; the lift/restore branches
        // decode them all.
        let lowPass: ([Float]) -> [Float] = { onePoleLowPass($0, hz: 2000, fs: fs) }
        let highPass: ([Float]) -> [Float] = { onePoleHighPass($0, hz: 200, fs: fs) }
        let tilt = decodeRate(fs: fs, ebN0: 30, trials: 12, channel: lowPass)
        let ac = decodeRate(fs: fs, ebN0: 30, trials: 12, channel: highPass)
        let flatTilt = decodeRate(fs: fs, ebN0: 30, trials: 12, equalizers: [.flat], channel: lowPass)
        let mild = decodeRate(fs: fs, ebN0: 14, trials: 12) { onePoleLowPass($0, hz: 3000, fs: fs) }
        print("G3RUH \(Int(fs)) Hz: 2 kHz low-pass \(tilt) (flat only \(flatTilt)), 200 Hz high-pass \(ac), 3 kHz low-pass at 14 dB \(mild)")
        #expect(tilt == 1)
        #expect(ac == 1)
        #expect(mild >= 0.9)
        #expect(flatTilt < tilt)
    }

    @Test func backToBackFramesAt44100() {
        let fs = 44_100.0
        let frames = (0..<3).map(frame)
        // Minimum TX delay (16 flags) between frames, as a digipeater burst.
        let audio = frames.flatMap { G3RUHModulator.transmission($0, sampleRate: fs, txDelayMs: 0) }
        let demod = G3RUHDemodulator(sampleRate: fs)
        var out: [AX25Frame] = []
        var i = 0
        while i < audio.count {
            out += demod.process(Array(audio[i..<min(audio.count, i + 441)]))
            i += 441
        }
        #expect(out == frames)
    }

    @Test(arguments: [48_000.0, 44_100.0])
    func pureNoiseYieldsNothing(fs: Double) {
        var g = Gauss(state: 4242)
        let noise = (0..<Int(fs * 5)).map { _ in Float(0.2 * g.next()) }
        let demod = G3RUHDemodulator(sampleRate: fs)
        #expect(demod.process(noise).isEmpty)
    }

    // MARK: Transponder classification

    private func tp(_ mode: String, _ description: String, baud: Double) -> TransponderRecord {
        TransponderRecord(id: "t", description: description, downlinkLow: 435_000_000, downlinkHigh: 435_000_000,
                          uplinkLow: 0, uplinkHigh: 0, mode: mode, invert: false, type: "Transmitter",
                          baud: baud, service: "Amateur")
    }

    @Test func picksG3RUHForNineSixHundredTransponders() {
        #expect(PacketEngine.is9600(tp("FSK", "G3RUH AX.25 digipeater", baud: 0)))
        #expect(PacketEngine.is9600(tp("GMSK", "AX.25 9k6", baud: 0)))
        #expect(PacketEngine.is9600(tp("FSK", "AX.25 telemetry", baud: 9600)))
        #expect(!PacketEngine.is9600(tp("AFSK", "APRS digipeater", baud: 1200)))
        #expect(!PacketEngine.is9600(tp("GMSK", "AX.25 telemetry", baud: 19_200)))
        #expect(!PacketEngine.is9600(tp("GMSK", "AX.25", baud: 4800)))
        #expect(PacketEngine.g3ruhUncertain(tp("GMSK", "AX.25", baud: 9600)))
        #expect(!PacketEngine.g3ruhUncertain(tp("GMSK", "AX.25 G3RUH", baud: 9600)))
        #expect(!PacketEngine.g3ruhUncertain(tp("FSK", "AX.25", baud: 9600)))
    }
}

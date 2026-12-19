import Testing
import Foundation
import AVFoundation
@testable import OrbitDeck

// MARK: - Audio Explorer: envelope, cache, sidecar, time mapping and viewport math

struct AudioEnvelopeBuilderTests {

    @Test func minMaxPerBucket() {
        var b = AudioEnvelopeBuilder(bucketFrames: 4)
        b.consume([0, 1, -1, 0.5,   2, -3, 0, 0,   0.25])
        let r = b.finish()
        #expect(r.mins == [-1, -3, 0.25])
        #expect(r.maxs == [1, 2, 0.25])
        #expect(b.framesConsumed == 9)
    }

    @Test func chunkBoundariesDoNotChangeTheResult() {
        let samples: [Float] = (0..<1000).map { Float(sin(Double($0) * 0.37)) * Float($0 % 7) / 7 }
        var whole = AudioEnvelopeBuilder(bucketFrames: 33)
        whole.consume(samples)
        let expected = whole.finish()
        for chunk in [1, 7, 32, 33, 34, 100, 999] {
            var b = AudioEnvelopeBuilder(bucketFrames: 33)
            var i = 0
            while i < samples.count {
                b.consume(Array(samples[i..<min(samples.count, i + chunk)]))
                i += chunk
            }
            let r = b.finish()
            #expect(r.mins == expected.mins, "chunk \(chunk)")
            #expect(r.maxs == expected.maxs, "chunk \(chunk)")
        }
        #expect(expected.mins.count == 31)   // 30 full buckets + a partial one
    }

    @Test func bucketSizeIsTenMillisecondsUntilCapped() {
        #expect(AudioEnvelope.bucketFrames(totalFrames: 48_000 * 600, sampleRate: 48_000) == 480)
        #expect(AudioEnvelope.bucketFrames(totalFrames: 16_000 * 60, sampleRate: 16_000) == 160)
        // Three hours at 48 kHz would be > 400 k buckets at 10 ms: coarsened.
        let frames: Int64 = 48_000 * 3 * 3600
        let b = AudioEnvelope.bucketFrames(totalFrames: frames, sampleRate: 48_000)
        #expect(b > 480)
        #expect(Int((Double(frames) / Double(b)).rounded(.up)) <= 400_000)
    }

    @Test func extentCoversTheRequestedRange() {
        let env = AudioEnvelope(sampleRate: 100, totalFrames: 400, bucketFrames: 100,
                                mins: [-0.1, -0.5, -0.2, -0.9], maxs: [0.1, 0.4, 0.8, 0.2])
        #expect(env.duration == 4)
        let a = env.extent(from: 0, to: 1)
        #expect(a?.min == -0.1 && a?.max == 0.1)
        let b = env.extent(from: 1.5, to: 3.5)
        #expect(b?.min == -0.9 && b?.max == 0.8)
        // A slice narrower than a bucket still returns that bucket.
        let c = env.extent(from: 2.1, to: 2.2)
        #expect(c?.min == -0.2 && c?.max == 0.8)
        #expect(env.extent(from: 10, to: 11) == nil)
    }
}

struct AudioEnvelopeCacheTests {

    private func sample() -> AudioEnvelope {
        AudioEnvelope(sampleRate: 16_000, totalFrames: 3200, bucketFrames: 160,
                      mins: (0..<20).map { -Float($0) / 20 }, maxs: (0..<20).map { Float($0) / 19 },
                      spectrogram: AudioSpectrogram(columns: 3, rows: 2, hopFrames: 1600, maxHz: 4000,
                                                    data: [0, 10, 20, 30, 40, 255]))
    }

    @Test func binaryRoundTrip() {
        let e = sample()
        let d = AudioEnvelopeCache.encode(e, sourceSize: 1234)
        #expect(AudioEnvelopeCache.decode(d, sourceSize: 1234) == e)
        var noSpec = e; noSpec.spectrogram = nil
        #expect(AudioEnvelopeCache.decode(AudioEnvelopeCache.encode(noSpec, sourceSize: 1), sourceSize: 1) == noSpec)
    }

    @Test func staleOrMalformedCacheIsRejected() {
        let d = AudioEnvelopeCache.encode(sample(), sourceSize: 1234)
        #expect(AudioEnvelopeCache.decode(d, sourceSize: 999) == nil)          // audio file changed
        #expect(AudioEnvelopeCache.decode(d.prefix(d.count - 1), sourceSize: 1234) == nil)
        #expect(AudioEnvelopeCache.decode(d.prefix(30), sourceSize: 1234) == nil)
        #expect(AudioEnvelopeCache.decode(Data("nope".utf8), sourceSize: nil) == nil)
        #expect(AudioEnvelopeCache.decode(Data(), sourceSize: nil) == nil)
    }

    @Test func computeFromAFileInSmallChunksMatchesTheSamples() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("clip.caf")
        let rate = 8000.0
        let samples: [Float] = (0..<20_000).map { Float(sin(2 * Double.pi * 440 * Double($0) / rate)) * (Float($0) / 20_000) }
        do {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let f = try AVAudioFile(forWriting: url, settings: fmt.settings)
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count))!
            buf.frameLength = buf.frameCapacity
            samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            try f.write(from: buf)
        }
        // A chunk size that doesn't divide the bucket size exercises the chunk boundaries.
        let env = try AudioEnvelopeCache.compute(url, chunkFrames: 1000)
        let bucket = AudioEnvelope.bucketFrames(totalFrames: Int64(samples.count), sampleRate: rate)
        var ref = AudioEnvelopeBuilder(bucketFrames: bucket)
        ref.consume(samples)
        let r = ref.finish()
        #expect(env.totalFrames == Int64(samples.count))
        #expect(env.bucketFrames == bucket)
        #expect(env.mins == r.mins)
        #expect(env.maxs == r.maxs)
        #expect((env.spectrogram?.columns ?? 0) > 0)
        #expect(abs(env.duration - 2.5) < 1e-9)
    }
}

struct RecordingSidecarTests {

    @Test func codableRoundTrip() throws {
        let s = RecordingSidecar(passMarkers: [RecordingMarker(offset: 12, label: "AOS", kind: .aos)],
                                 passLookupDone: true,
                                 userMarkers: [RecordingMarker(offset: 60.5, label: "W1AW")])
        let data = try JSONEncoder().encode(s)
        #expect(try JSONDecoder().decode(RecordingSidecar.self, from: data) == s)
    }

    @Test func missingAndUnknownKeysStillDecode() throws {
        let empty = try JSONDecoder().decode(RecordingSidecar.self, from: Data("{}".utf8))
        #expect(empty == RecordingSidecar())
        // A newer file: extra keys and an unknown marker kind; a marker without id/kind.
        let json = """
        {"version": 7, "futureField": [1,2], "userMarkers": [
          {"offset": 3, "label": "A", "kind": "somethingNew", "color": "red"},
          {"offset": 4, "label": "B"}
        ]}
        """
        let s = try JSONDecoder().decode(RecordingSidecar.self, from: Data(json.utf8))
        #expect(s.version == 7)
        #expect(s.userMarkers.map(\.label) == ["A", "B"])
        #expect(s.userMarkers.allSatisfy { $0.kind == .user })
        #expect(s.passMarkers.isEmpty && !s.passLookupDone)
    }

    @Test func fileRoundTripAndCompanionURLs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("AO-91_20261219-120000Z.m4a")
        #expect(RecordingSidecar.load(for: audio) == RecordingSidecar())   // missing file
        let s = RecordingSidecar(userMarkers: [RecordingMarker(offset: 1, label: "x")])
        s.save(for: audio)
        #expect(RecordingSidecar.load(for: audio) == s)
        #expect(RecordingSidecar.url(for: audio).lastPathComponent == "AO-91_20261219-120000Z.m4a.markers.json")
        #expect(AudioEnvelopeCache.companionURLs(for: audio).map(\.lastPathComponent)
                == ["AO-91_20261219-120000Z.m4a.envelope", "AO-91_20261219-120000Z.m4a.markers.json"])
        try Data("garbage".utf8).write(to: RecordingSidecar.url(for: audio))
        #expect(RecordingSidecar.load(for: audio) == RecordingSidecar())   // unreadable → empty
    }

    @Test func passMarkersKeepOnlyEventsInsideTheRecording() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let m = RecordingSidecar.passMarkers(aos: start.addingTimeInterval(-30), tca: start.addingTimeInterval(240),
                                             los: start.addingTimeInterval(500), maxElevation: 47.4,
                                             recordingStart: start, duration: 600)
        #expect(m.map(\.kind) == [.tca, .los])
        #expect(m.map(\.offset) == [240, 500])
        #expect(m.first?.label == "TCA 47°")
    }

    @Test func allMarkersAreInTimelineOrder() {
        let s = RecordingSidecar(passMarkers: [RecordingMarker(offset: 50, label: "LOS", kind: .los),
                                               RecordingMarker(offset: 5, label: "AOS", kind: .aos)],
                                 userMarkers: [RecordingMarker(offset: 20, label: "u")])
        #expect(s.allMarkers.map(\.label) == ["AOS", "u", "LOS"])
    }
}

struct RecordingClockTests {

    @Test func offsetAndUTCMapBothWays() {
        // 2026-12-23 14:32:05 UTC
        let start = Date(timeIntervalSince1970: 1_798_036_325)
        let c = RecordingClock(start: start, duration: 900)
        #expect(c.date(at: 75.5) == start.addingTimeInterval(75.5))
        #expect(c.offset(at: start.addingTimeInterval(75.5)) == 75.5)
        #expect(c.offset(at: start.addingTimeInterval(-10)) == 0)
        #expect(c.offset(at: start.addingTimeInterval(5000)) == 900)
        #expect(c.utcString(at: 0) == "14:32:05.0 UTC")
        #expect(c.utcString(at: 75.5) == "14:33:20.5 UTC")
        // Crossing midnight.
        #expect(c.utcString(at: 9.5 * 3600 + 3 * 60) == "00:05:05.0 UTC")
    }

    @Test func elapsedFormatting() {
        #expect(RecordingClock.elapsedString(0) == "0:00.0")
        #expect(RecordingClock.elapsedString(65.27) == "1:05.2")
        #expect(RecordingClock.elapsedString(3725.9) == "1:02:05.9")
        #expect(RecordingClock.elapsedString(-3) == "0:00.0")
    }
}

struct TimelineViewportTests {

    @Test func startsShowingEverything() {
        let v = TimelineViewport(duration: 600)
        #expect(v.start == 0 && v.visibleDuration == 600 && v.zoom == 1)
        #expect(!v.isZoomed && v.canZoomIn && !v.canZoomOut)
    }

    @Test func zoomKeepsTheAnchorInPlace() {
        var v = TimelineViewport(duration: 600)
        let anchor = 150.0
        let xBefore = v.x(for: anchor, width: 300)
        v.zoom(by: 4, anchor: anchor)
        #expect(v.visibleDuration == 150)
        #expect(abs(v.x(for: anchor, width: 300) - xBefore) < 1e-9)
        #expect(v.zoom == 4 && v.isZoomed)
    }

    @Test func zoomIsClampedAtBothEnds() {
        var v = TimelineViewport(duration: 600)
        v.zoom(by: 10_000, anchor: 300)
        #expect(v.visibleDuration == TimelineViewport.minimumVisible)
        #expect(!v.canZoomIn)
        v.zoom(by: 0.000_1, anchor: 300)
        #expect(v.visibleDuration == 600 && v.start == 0)
        // A clip shorter than the minimum window can't zoom in at all.
        let short = TimelineViewport(duration: 1)
        #expect(!short.canZoomIn)
    }

    @Test func panAndRevealStayInsideTheRecording() {
        var v = TimelineViewport(duration: 600)
        v.zoom(by: 6, anchor: 0)                 // 100 s window
        v.pan(by: -50)
        #expect(v.start == 0)
        v.pan(by: 10_000)
        #expect(v.start == 500 && v.end == 600)
        v.center(on: 200)
        #expect(v.start == 150)
        v.reveal(220)                            // already visible: no move
        #expect(v.start == 150)
        v.reveal(400)                            // pages so 400 is 10 % in
        #expect(v.start == 390)
    }

    @Test func screenMapping() {
        var v = TimelineViewport(duration: 600)
        v.zoom(by: 6, anchor: 0)
        v.pan(by: 100)                           // 100…200 s
        #expect(v.offset(atX: 150, width: 300) == 150)
        #expect(v.x(for: 175, width: 300) == 225)
        #expect(v.seconds(forWidth: 30, width: 300) == 10)
        #expect(v.offset(atX: -1000, width: 300) == 0)
        #expect(v.offset(atX: 1e9, width: 300) == 600)
    }
}

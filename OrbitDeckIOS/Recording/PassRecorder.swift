import Foundation
import AVFoundation
import Combine

// ===========================================================================
//  PassRecorder.swift — record received pass audio to a compressed file
//
//  Consumes an `AudioSource` (USB or, later, Icom network audio) and streams the
//  mono Float blocks to a compressed AAC .m4a via AVAudioFile on a background queue
//  — no whole-clip RAM buffer. AAC is ~1/15 the size of 16-bit PCM WAV (a 10-min
//  pass is a few MB instead of ~60 MB) and plays everywhere. Each clip is tagged
//  with the satellite + UTC start and registered with the QSOStore for the Log.
//
//  A second instance (`PassRecorder.memo`) records short voice memos the same way:
//  the shared AudioHub capture with built-in-mic fallback, capped at `memoCap`, and on
//  stop it saves the clip and logs a QSO stub (prefilled by the caller) linked to it.
// ===========================================================================

@MainActor
final class PassRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    /// Whole seconds recorded (published once a second — the card shows seconds).
    @Published private(set) var elapsed: TimeInterval = 0
    /// The 0…1 peak meter, on its own object so its 10 Hz updates only redraw the meter.
    let meters = LiveMeters()
    /// Recording input gain (linear); scales the captured audio into the file. Persisted.
    @Published var inputGain: Float {
        didSet { source?.inputGain = inputGain; AudioGainStore.save(gainKey, inputGain) }
    }
    @Published var errorText = ""
    /// Length of the clip the last Stop saved to the Log (nil once a new one starts, or
    /// when nothing was saved) — the card's brief confirmation.
    @Published private(set) var lastSavedDuration: TimeInterval?

    /// The voice-memo recorder (separate from pass recording, so both can run at once).
    static let memo = PassRecorder(memo: true)
    /// Longest voice memo; recording stops on its own at this length.
    static let memoCap: TimeInterval = 120

    let isMemo: Bool
    private let gainKey: String
    private var memoStub: QSORecord?

    init(memo: Bool = false) {
        isMemo = memo
        gainKey = memo ? "orbitdeck.memo.inputGain" : "orbitdeck.recorder.inputGain"
        inputGain = AudioGainStore.load(gainKey)
    }

    private weak var qso: QSOStore?
    private var source: AudioSource?
    private var file: AVAudioFile?
    private var processingFormat: AVAudioFormat?
    // The AAC file is created lazily on the first captured frame (see write): creating it
    // in start() runs before the AudioSource has activated a recording-capable audio
    // session, so on a cold launch the encoder fails with '!dat' (OSStatus 560226676).
    private var recordURL: URL?
    private var recordRate: Double = 48_000
    private var fileCreateTried = false
    private let writeQueue = DispatchQueue(label: "org.orbitdeck.recorder.write")
    private var startDate: Date?
    private var sat = ""
    private var filename = ""
    private var meterTimer: DispatchSourceTimer?

    /// Set synchronously by stop() and cleared once the clip is finalized. `isRecording`
    /// is cleared asynchronously (after the write queue drains), so without this a second
    /// tap, an error or the memo cap racing a tap would run stop() twice.
    private var stopping = false
    /// Whether this session holds an `AudioActivity` reference; begin/end are balanced
    /// exactly once per session so other audio users' counts are never disturbed.
    private var activityHeld = false

    private let peakLock = NSLock()
    private var peak: Float = 0

    func attach(_ qso: QSOStore) { self.qso = qso }

    /// Start a voice memo (memo instance only). `stub` is the QSO logged with it when
    /// the memo is saved; the memo is tagged with the stub's satellite.
    func startMemo(source: AudioSource, qso: QSOStore, stub: QSORecord) {
        guard isMemo, !isRecording else { return }
        self.qso = qso
        memoStub = stub
        start(source: source, satellite: stub.sat)
        if !isRecording { memoStub = nil }
    }

    func start(source: AudioSource, satellite: String) {
        guard !isRecording, !stopping else { return }
        // Recording shares the AudioHub capture, so it can run alongside a decoder or the
        // monitor — no exclusive claim.
        errorText = ""
        lastSavedDuration = nil
        self.source = source
        self.sat = satellite
        self.startDate = Date()
        filename = isMemo
            ? "memo_\(stamp(Date()))\(satellite.isEmpty ? "" : "_" + safe(satellite)).m4a"
            : "\(safe(satellite))_\(stamp(Date())).m4a"
        recordURL = QSOStore.recordingsDir.appendingPathComponent(filename)
        fileCreateTried = false
        file = nil; processingFormat = nil
        source.inputGain = inputGain

        source.onError = { [weak self] m in self?.errorText = m; self?.stop() }
        do {
            try source.start(onFrames: { [weak self] frames in self?.write(frames) })
        } catch {
            errorText = error.localizedDescription
            file = nil; self.source = nil
            return
        }
        // Capture rate AFTER start(): the shared-hub facade only reports its true rate once
        // attached (network audio is 16 kHz, not the 48 kHz default); reading it earlier
        // recorded network passes at the wrong rate/speed. The AAC file is created lazily on
        // the first frame, so setting it here (before frames flow) is race-free.
        recordRate = source.sampleRate

        isRecording = true
        if !activityHeld { AudioActivity.begin(); activityHeld = true }
        startMeter()
    }

    func stop() {
        guard isRecording, !stopping else { return }
        stopping = true
        source?.stop()
        source = nil
        if activityHeld { AudioActivity.end(); activityHeld = false }
        meterTimer?.cancel(); meterTimer = nil
        let duration = startDate.map { Date().timeIntervalSince($0) } ?? elapsed
        let sat = self.sat, filename = self.filename, start = startDate ?? Date()
        let isMemo = self.isMemo, stub = memoStub
        memoStub = nil
        writeQueue.async { [weak self] in
            self?.file = nil     // finalize (AVAudioFile flushes on dealloc)
            // Only register a clip that was actually created (the lazy AAC create may have
            // failed, or no frames ever arrived).
            let exists = FileManager.default.fileExists(
                atPath: QSOStore.recordingsDir.appendingPathComponent(filename).path)
            DispatchQueue.main.async {
                self?.isRecording = false
                self?.stopping = false
                self?.meters.setLevel(0)
                if duration >= 0.5, exists {
                    let entry = RecordingEntry(sat: sat, start: start, duration: duration, filename: filename,
                                               isMemo: isMemo ? true : nil)
                    if isMemo, var stub {
                        stub.utc = start          // the contact time is when the memo began
                        self?.qso?.addVoiceMemo(entry, stub: stub)
                    } else {
                        self?.qso?.addRecording(entry)
                    }
                    self?.lastSavedDuration = duration
                }
            }
        }
    }

    // MARK: Writing

    private func write(_ frames: [Float]) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            // Lazily create the AAC file now that the AudioSource has an active,
            // recording-capable session (frames only flow once its engine is running), so
            // the encoder doesn't fail with '!dat' on a cold start. Try once.
            if self.file == nil {
                guard !self.fileCreateTried, let url = self.recordURL else { return }
                self.fileCreateTried = true
                // Belt-and-suspenders for the network-audio path, which brings up no
                // hardware session: ensure one is active before the encoder initializes.
                // Re-activating an already-active session (USB path) is a no-op.
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothA2DP])
                try? session.setActive(true)
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: self.recordRate,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 64_000,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
                ]
                do {
                    let f = try AVAudioFile(forWriting: url, settings: settings)
                    self.file = f
                    self.processingFormat = f.processingFormat
                } catch {
                    let msg = String(localized: "Could not create the recording file: \(error.localizedDescription)")
                    ODLog.shared.log("recording: AAC file create failed: \(error)", category: "audio")
                    DispatchQueue.main.async { [weak self] in self?.errorText = msg; self?.stop() }
                    return
                }
            }
            guard let file = self.file, let fmt = self.processingFormat,
                  let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames.count)) else { return }
            buffer.frameLength = AVAudioFrameCount(frames.count)
            if let ch = buffer.floatChannelData {
                frames.withUnsafeBufferPointer { src in ch[0].update(from: src.baseAddress!, count: frames.count) }
            }
            try? file.write(from: buffer)
            var p: Float = 0
            for s in frames { let a = abs(s); if a > p { p = a } }
            self.peakLock.lock(); if p > self.peak { self.peak = p }; self.peakLock.unlock()
        }
    }

    // MARK: Meter / elapsed

    private func startMeter() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in
            guard let self, let start = self.startDate else { return }
            let now = Date().timeIntervalSince(start)
            if now.rounded(.down) != self.elapsed { self.elapsed = now.rounded(.down) }
            self.peakLock.lock(); let p = self.peak; self.peak = 0; self.peakLock.unlock()
            self.meters.decayLevel(peak: p)
            if self.isMemo, now >= Self.memoCap { self.stop() }
        }
        t.resume()
        meterTimer = t
    }

    private func safe(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics
        return String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }).ifEmpty("SAT")
    }
    private func stamp(_ d: Date) -> String {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        return String(format: "%04d%02d%02d-%02d%02d%02dZ", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

// ===========================================================================
//  Audio Explorer support — markers sidecar, waveform envelope, time mapping
//
//  A saved recording can be opened in the Audio Explorer (RecordingViews.swift):
//  a min/max waveform of the whole file, playback with a playhead, zoom/scroll and
//  timeline markers. Two companion files live beside `<clip>.m4a`:
//    • `<clip>.m4a.markers.json` — `RecordingSidecar` (pass events + the operator's
//      own markers), Codable and tolerant of missing keys so older/newer files load.
//    • `<clip>.m4a.envelope` — the cached `AudioEnvelope` (binary), so reopening a
//      long pass is instant. Rebuilt whenever the audio file's size changes.
//  The envelope is computed off the main actor, reading the AAC in fixed-size chunks,
//  so an hour-long file never needs its PCM in memory.
// ===========================================================================

enum RecordingMarkerKind: String, Codable, Sendable {
    case aos, tca, los, user
}

/// A point on a recording's timeline: a pass event (AOS/TCA/LOS) or an operator marker.
struct RecordingMarker: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    /// Seconds from the start of the recording.
    var offset: TimeInterval
    var label: String
    var kind: RecordingMarkerKind = .user

    init(id: UUID = UUID(), offset: TimeInterval, label: String, kind: RecordingMarkerKind = .user) {
        self.id = id; self.offset = offset; self.label = label; self.kind = kind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        offset = try c.decodeIfPresent(TimeInterval.self, forKey: .offset) ?? 0
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        // An unknown kind from a newer version reads as an operator marker.
        kind = (try? c.decodeIfPresent(RecordingMarkerKind.self, forKey: .kind)) ?? .user
    }

    var isPassEvent: Bool { kind != .user }

    // Existing sidecars store the original event names. Preserve operator labels verbatim.
    var displayLabel: String {
        switch kind {
        case .aos: String(localized: "AOS")
        case .los: String(localized: "LOS")
        case .tca: label.replacingOccurrences(of: "TCA", with: String(localized: "TCA"), options: .anchored)
        case .user: label
        }
    }
}

/// The Audio Explorer's per-recording sidecar (`<clip>.markers.json`).
struct RecordingSidecar: Codable, Equatable, Sendable {
    static let currentVersion = 1
    var version = RecordingSidecar.currentVersion
    /// AOS/TCA/LOS computed from the satellite's orbit for the recording's time span.
    var passMarkers: [RecordingMarker] = []
    /// True once a pass lookup ran (found or not), so it isn't repeated on every open.
    var passLookupDone = false
    /// The operator's own markers.
    var userMarkers: [RecordingMarker] = []

    init(passMarkers: [RecordingMarker] = [], passLookupDone: Bool = false, userMarkers: [RecordingMarker] = []) {
        self.passMarkers = passMarkers; self.passLookupDone = passLookupDone; self.userMarkers = userMarkers
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        passMarkers = (try? c.decodeIfPresent([RecordingMarker].self, forKey: .passMarkers)) ?? []
        passLookupDone = (try? c.decodeIfPresent(Bool.self, forKey: .passLookupDone)) ?? false
        userMarkers = (try? c.decodeIfPresent([RecordingMarker].self, forKey: .userMarkers)) ?? []
    }

    /// Pass and operator markers together, in timeline order.
    var allMarkers: [RecordingMarker] {
        (passMarkers + userMarkers).sorted { $0.offset < $1.offset }
    }

    /// The sidecar file for a recording file.
    static func url(for audioURL: URL) -> URL {
        audioURL.deletingLastPathComponent().appendingPathComponent(audioURL.lastPathComponent + ".markers.json")
    }

    /// Load a recording's sidecar; a missing or unreadable file reads as empty.
    static func load(for audioURL: URL) -> RecordingSidecar {
        guard let data = try? Data(contentsOf: url(for: audioURL)),
              let s = try? JSONDecoder().decode(RecordingSidecar.self, from: data) else { return RecordingSidecar() }
        return s
    }

    func save(for audioURL: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(self) else { return }
        try? data.write(to: Self.url(for: audioURL), options: .atomic)
    }

    /// AOS / TCA / LOS markers for a pass, as offsets into a recording that began at
    /// `recordingStart` and lasted `duration`. Events outside the recording are left out.
    static func passMarkers(aos: Date, tca: Date, los: Date, maxElevation: Double,
                            recordingStart: Date, duration: TimeInterval) -> [RecordingMarker] {
        let events: [(Date, String, RecordingMarkerKind)] = [
            (aos, "AOS", .aos),
            (tca, String(format: "TCA %.0f°", maxElevation), .tca),
            (los, "LOS", .los)
        ]
        return events.compactMap { date, label, kind in
            let off = date.timeIntervalSince(recordingStart)
            guard off >= 0, off <= duration else { return nil }
            return RecordingMarker(offset: off, label: label, kind: kind)
        }
    }

    /// The pass of `satellite` that overlaps the recording most, or nil if none does.
    static func findPass(_ satellite: SatelliteRecord, observer: ObserverSite,
                         recordingStart: Date, duration: TimeInterval) -> PredictedPass? {
        let end = recordingStart.addingTimeInterval(duration)
        let from = recordingStart.addingTimeInterval(-1800)
        let days = (duration + 3600) / 86400
        let passes = (try? OrbitPredictor.predictPasses(satellite, observer: observer, from: from,
                                                       minElevation: 0, maxCount: 8, horizonDays: days)) ?? []
        func overlap(_ p: PredictedPass) -> TimeInterval {
            min(p.los, end).timeIntervalSince(max(p.aos, recordingStart))
        }
        return passes.filter { overlap($0) > 0 }.max { overlap($0) < overlap($1) }
    }
}

/// Recording time ↔ wall-clock (UTC) mapping and the explorer's readouts.
struct RecordingClock: Equatable, Sendable {
    var start: Date
    var duration: TimeInterval

    func date(at offset: TimeInterval) -> Date { start.addingTimeInterval(offset) }
    /// Offset of a wall-clock time into the recording, clamped to the recording.
    func offset(at date: Date) -> TimeInterval {
        min(max(0, date.timeIntervalSince(start)), max(0, duration))
    }

    /// "m:ss.s" or "h:mm:ss.s" elapsed time.
    static func elapsedString(_ offset: TimeInterval) -> String {
        let tenths = Int((max(0, offset) * 10).rounded(.down))
        let t = tenths % 10, s = (tenths / 10) % 60, m = (tenths / 600) % 60, h = tenths / 36000
        return h > 0 ? String(format: "%d:%02d:%02d.%d", h, m, s, t) : String(format: "%d:%02d.%d", m, s, t)
    }

    /// "HH:mm:ss.s UTC" wall-clock time at an offset (always UTC, like the log).
    func utcString(at offset: TimeInterval) -> String {
        let t = date(at: offset).timeIntervalSince1970
        let tenths = Int((t * 10).rounded(.down))
        let day = 864_000
        let inDay = ((tenths % day) + day) % day
        let h = inDay / 36000, m = (inDay / 600) % 60, s = (inDay / 10) % 60, d = inDay % 10
        return String(format: "%02d:%02d:%02d.%d UTC", h, m, s, d)
    }
}

/// The visible window of the explorer's zoomable timeline (pure math, no UI).
struct TimelineViewport: Equatable, Sendable {
    /// Total length of the recording, seconds.
    private(set) var duration: TimeInterval
    /// Seconds shown across the view.
    private(set) var visibleDuration: TimeInterval
    /// Offset at the left edge.
    private(set) var start: TimeInterval = 0
    /// Narrowest window (deepest zoom).
    static let minimumVisible: TimeInterval = 2

    init(duration: TimeInterval) {
        self.duration = max(0, duration)
        visibleDuration = max(self.duration, 0.001)
    }

    var end: TimeInterval { start + visibleDuration }
    var zoom: Double { duration > 0 ? duration / visibleDuration : 1 }
    private var narrowest: TimeInterval { min(max(duration, 0.001), Self.minimumVisible) }
    var canZoomIn: Bool { visibleDuration > narrowest + 1e-9 }
    var canZoomOut: Bool { visibleDuration < duration - 1e-9 }
    var isZoomed: Bool { canZoomOut }

    /// Zoom by `factor` (>1 zooms in) keeping `anchor` (an offset) at the same place on screen.
    mutating func zoom(by factor: Double, anchor: TimeInterval) {
        guard factor > 0, factor.isFinite else { return }
        let frac = visibleDuration > 0 ? (anchor - start) / visibleDuration : 0.5
        visibleDuration = min(max(visibleDuration / factor, narrowest), max(duration, 0.001))
        start = anchor - frac * visibleDuration
        clamp()
    }

    /// Show the whole recording.
    mutating func reset() { visibleDuration = max(duration, 0.001); start = 0 }

    mutating func pan(by seconds: TimeInterval) { start += seconds; clamp() }

    /// Center the window on an offset.
    mutating func center(on offset: TimeInterval) { start = offset - visibleDuration / 2; clamp() }

    /// Page the window so `offset` is visible (no move if it already is).
    mutating func reveal(_ offset: TimeInterval) {
        if offset < start || offset > end { start = offset - visibleDuration * 0.1; clamp() }
    }

    mutating func clamp() {
        start = min(max(0, start), max(0, duration - visibleDuration))
    }

    /// Screen x of an offset in a view `width` points wide.
    func x(for offset: TimeInterval, width: Double) -> Double {
        visibleDuration > 0 ? (offset - start) / visibleDuration * width : 0
    }
    /// Offset at screen x (clamped to the recording).
    func offset(atX x: Double, width: Double) -> TimeInterval {
        guard width > 0 else { return start }
        return min(max(0, start + x / width * visibleDuration), duration)
    }
    /// Seconds corresponding to a horizontal distance (for drag-to-pan).
    func seconds(forWidth dx: Double, width: Double) -> TimeInterval {
        width > 0 ? dx / width * visibleDuration : 0
    }
}

/// A coarse spectrogram: `columns` × `rows` bytes (0…255, column-major, row 0 = 0 Hz).
struct AudioSpectrogram: Equatable, Sendable {
    var columns: Int
    var rows: Int
    /// Frames between columns.
    var hopFrames: Int
    /// Top of the frequency axis.
    var maxHz: Float
    var data: [UInt8]
}

/// Min/max waveform envelope of a whole recording.
struct AudioEnvelope: Equatable, Sendable {
    var sampleRate: Double
    var totalFrames: Int64
    var bucketFrames: Int
    var mins: [Float]
    var maxs: [Float]
    var spectrogram: AudioSpectrogram?

    var duration: TimeInterval { sampleRate > 0 ? Double(totalFrames) / sampleRate : 0 }
    var bucketDuration: TimeInterval { sampleRate > 0 ? Double(bucketFrames) / sampleRate : 0 }

    /// Min/max over the buckets covering `from..<to` seconds (nil when empty).
    func extent(from: TimeInterval, to: TimeInterval) -> (min: Float, max: Float)? {
        guard bucketDuration > 0, !mins.isEmpty else { return nil }
        let lo = max(0, Int((from / bucketDuration).rounded(.down)))
        let hi = min(mins.count, max(lo + 1, Int((to / bucketDuration).rounded(.up))))
        guard lo < hi else { return nil }
        var mn = Float.infinity, mx = -Float.infinity
        for i in lo..<hi {
            if mins[i] < mn { mn = mins[i] }
            if maxs[i] > mx { mx = maxs[i] }
        }
        return (mn, mx)
    }

    /// Bucket size for a file: ~10 ms, coarser for very long files so the envelope
    /// stays under `maxBuckets` (an hour at 48 kHz is 360 k buckets ≈ 2.9 MB).
    static func bucketFrames(totalFrames: Int64, sampleRate: Double, maxBuckets: Int = 400_000) -> Int {
        let tenMs = max(1, Int(sampleRate / 100))
        let cap = Int((Double(max(0, totalFrames)) / Double(maxBuckets)).rounded(.up))
        return max(tenMs, cap)
    }
}

/// Streams samples (in chunks of any size) into per-bucket min/max values.
struct AudioEnvelopeBuilder {
    let bucketFrames: Int
    private(set) var mins: [Float] = []
    private(set) var maxs: [Float] = []
    private(set) var framesConsumed: Int64 = 0
    private var curMin = Float.infinity
    private var curMax = -Float.infinity
    private var curCount = 0

    init(bucketFrames: Int, reserve: Int = 0) {
        self.bucketFrames = max(1, bucketFrames)
        if reserve > 0 { mins.reserveCapacity(reserve); maxs.reserveCapacity(reserve) }
    }

    mutating func consume(_ samples: UnsafeBufferPointer<Float>) {
        for s in samples {
            if s < curMin { curMin = s }
            if s > curMax { curMax = s }
            curCount += 1
            if curCount == bucketFrames {
                mins.append(curMin); maxs.append(curMax)
                curMin = .infinity; curMax = -.infinity; curCount = 0
            }
        }
        framesConsumed += Int64(samples.count)
    }

    mutating func consume(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { consume($0) }
    }

    /// Flush a trailing partial bucket and return the envelope arrays.
    mutating func finish() -> (mins: [Float], maxs: [Float]) {
        if curCount > 0 {
            mins.append(curMin); maxs.append(curMax)
            curMin = .infinity; curMax = -.infinity; curCount = 0
        }
        return (mins, maxs)
    }
}

/// Streams samples into a coarse spectrogram using the shared `SpectrumAnalyzer`.
/// One FFT of the first `fftSize` frames of every `hopFrames` frames.
struct SpectrogramBuilder {
    static let fftSize = 1024
    static let rows = 64
    let hopFrames: Int
    let sampleRate: Double
    let maxHz: Float
    private let analyzer = SpectrumAnalyzer(n: SpectrogramBuilder.fftSize)
    private var frame: [Float] = []
    private var posInHop = 0
    private var columnsDB: [Float] = []
    private(set) var columns = 0

    init(sampleRate: Double, totalFrames: Int64, maxColumns: Int = 4000) {
        self.sampleRate = sampleRate
        let byTime = Int(sampleRate * 0.1)
        let byCount = Int((Double(max(0, totalFrames)) / Double(maxColumns)).rounded(.up))
        hopFrames = max(Self.fftSize, byTime, byCount)
        maxHz = Float(min(4000, sampleRate / 2))
        frame.reserveCapacity(Self.fftSize)
    }

    mutating func consume(_ samples: UnsafeBufferPointer<Float>) {
        for s in samples {
            if posInHop < Self.fftSize {
                frame.append(s)
                if frame.count == Self.fftSize { addColumn() }
            }
            posInHop += 1
            if posInHop == hopFrames { posInHop = 0 }
        }
    }

    private mutating func addColumn() {
        let db = analyzer.magnitudesDB(frame)
        frame.removeAll(keepingCapacity: true)
        guard !db.isEmpty else { return }
        let binHz = sampleRate / Double(Self.fftSize)
        for r in 0..<Self.rows {
            let f0 = Double(maxHz) * Double(r) / Double(Self.rows)
            let f1 = Double(maxHz) * Double(r + 1) / Double(Self.rows)
            let b0 = min(db.count - 1, Int(f0 / binHz))
            let b1 = min(db.count, max(b0 + 1, Int((f1 / binHz).rounded(.up))))
            var m = -Float.infinity
            for b in b0..<b1 where db[b] > m { m = db[b] }
            columnsDB.append(m)
        }
        columns += 1
    }

    /// Quantize to bytes between a low percentile (the noise floor) and the peak.
    func finish() -> AudioSpectrogram? {
        guard columns > 0 else { return nil }
        let sorted = columnsDB.sorted()
        let lo = sorted[Int(Double(sorted.count - 1) * 0.1)]
        let hi = sorted[sorted.count - 1]
        let span = max(1, hi - lo)
        let bytes = columnsDB.map { UInt8(max(0, min(255, (($0 - lo) / span * 255).rounded()))) }
        return AudioSpectrogram(columns: columns, rows: Self.rows, hopFrames: hopFrames, maxHz: maxHz, data: bytes)
    }
}

enum AudioEnvelopeCache {
    enum Failure: Error, LocalizedError {
        case empty
        var errorDescription: String? { String(localized: "The recording has no audio.") }
    }

    static func url(for audioURL: URL) -> URL {
        audioURL.deletingLastPathComponent().appendingPathComponent(audioURL.lastPathComponent + ".envelope")
    }

    /// The Audio Explorer's companion files for a recording (deleted with it).
    static func companionURLs(for audioURL: URL) -> [URL] {
        [url(for: audioURL), RecordingSidecar.url(for: audioURL)]
    }

    private static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    /// The cached envelope if it matches the audio file, else a freshly computed one
    /// (then cached). Runs off the main actor; `progress` gets 0…1.
    static func loadOrCompute(_ audioURL: URL,
                              progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> AudioEnvelope {
        let work = Task.detached(priority: .userInitiated) { () throws -> AudioEnvelope in
            let size = fileSize(audioURL)
            if let data = try? Data(contentsOf: url(for: audioURL)),
               let cached = decode(data, sourceSize: size) {
                return cached
            }
            let env = try compute(audioURL, progress: progress)
            try? encode(env, sourceSize: size).write(to: url(for: audioURL), options: .atomic)
            return env
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// Decode the whole file in fixed-size chunks into an envelope (+ spectrogram).
    static func compute(_ audioURL: URL, chunkFrames: AVAudioFrameCount = 65_536,
                        progress: @Sendable (Double) -> Void = { _ in }) throws -> AudioEnvelope {
        let file = try AVAudioFile(forReading: audioURL)
        let format = file.processingFormat
        let rate = format.sampleRate
        let estimated = file.length
        let bucket = AudioEnvelope.bucketFrames(totalFrames: estimated, sampleRate: rate)
        var env = AudioEnvelopeBuilder(bucketFrames: bucket, reserve: Int(estimated / Int64(bucket)) + 1)
        var spec = SpectrogramBuilder(sampleRate: rate, totalFrames: estimated)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else { throw Failure.empty }
        var lastReport = -1.0
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: chunkFrames)
            let n = Int(buffer.frameLength)
            if n == 0 { break }
            guard let ch = buffer.floatChannelData else { break }
            let ptr = UnsafeBufferPointer(start: ch[0], count: n)
            env.consume(ptr)
            spec.consume(ptr)
            let p = estimated > 0 ? Double(file.framePosition) / Double(estimated) : 0
            if p - lastReport >= 0.02 { lastReport = p; progress(min(1, p)) }
        }
        let total = env.framesConsumed
        let arrays = env.finish()
        guard total > 0 else { throw Failure.empty }
        return AudioEnvelope(sampleRate: rate, totalFrames: total, bucketFrames: bucket,
                             mins: arrays.mins, maxs: arrays.maxs, spectrogram: spec.finish())
    }

    // MARK: Binary cache format (little-endian)
    //  "ODEV" · u32 version · f64 rate · i64 frames · i64 sourceSize · i32 bucketFrames ·
    //  i32 count · count×f32 mins · count×f32 maxs · i32 specColumns · [i32 rows ·
    //  i32 hop · f32 maxHz · columns×rows u8]

    static let magic: [UInt8] = Array("ODEV".utf8)
    static let version: UInt32 = 1

    static func encode(_ e: AudioEnvelope, sourceSize: Int64) -> Data {
        var d = Data(magic)
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        put(version)
        put(e.sampleRate.bitPattern)
        put(e.totalFrames)
        put(sourceSize)
        put(Int32(e.bucketFrames))
        put(Int32(e.mins.count))
        for v in e.mins { put(v.bitPattern) }
        for v in e.maxs { put(v.bitPattern) }
        if let s = e.spectrogram {
            put(Int32(s.columns)); put(Int32(s.rows)); put(Int32(s.hopFrames)); put(s.maxHz.bitPattern)
            d.append(contentsOf: s.data)
        } else {
            put(Int32(0))
        }
        return d
    }

    /// Decode a cache; nil if malformed, an unknown version, or built from a different file size.
    static func decode(_ data: Data, sourceSize: Int64?) -> AudioEnvelope? {
        let bytes = [UInt8](data)
        var i = 0
        func get<T: FixedWidthInteger>(_: T.Type) -> T? {
            let n = MemoryLayout<T>.size
            guard i + n <= bytes.count else { return nil }
            var v: T = 0
            for k in 0..<n { v |= T(truncatingIfNeeded: bytes[i + k]) << (8 * k) }
            i += n
            return v
        }
        guard bytes.count >= 4, Array(bytes[0..<4]) == magic else { return nil }
        i = 4
        guard get(UInt32.self) == version,
              let rateBits = get(UInt64.self), let frames = get(Int64.self), let size = get(Int64.self),
              let bucket = get(Int32.self), let count = get(Int32.self),
              bucket > 0, count >= 0, frames > 0 else { return nil }
        if let sourceSize, sourceSize != size { return nil }
        let c = Int(count)
        guard i + c * 8 <= bytes.count else { return nil }
        var mins = [Float](), maxs = [Float]()
        mins.reserveCapacity(c); maxs.reserveCapacity(c)
        for _ in 0..<c { guard let b = get(UInt32.self) else { return nil }; mins.append(Float(bitPattern: b)) }
        for _ in 0..<c { guard let b = get(UInt32.self) else { return nil }; maxs.append(Float(bitPattern: b)) }
        var spec: AudioSpectrogram?
        guard let cols = get(Int32.self), cols >= 0 else { return nil }
        if cols > 0 {
            guard let rows = get(Int32.self), let hop = get(Int32.self), let hz = get(UInt32.self),
                  rows > 0, hop > 0 else { return nil }
            let n = Int(cols) * Int(rows)
            guard i + n <= bytes.count else { return nil }
            spec = AudioSpectrogram(columns: Int(cols), rows: Int(rows), hopFrames: Int(hop),
                                    maxHz: Float(bitPattern: hz), data: Array(bytes[i..<(i + n)]))
        }
        return AudioEnvelope(sampleRate: Double(bitPattern: rateBits), totalFrames: frames, bucketFrames: Int(bucket),
                             mins: mins, maxs: maxs, spectrogram: spec)
    }
}

/// Playback for the Audio Explorer: play/pause, seek and a ~30 Hz playhead.
@MainActor
final class ExplorerPlayback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var errorText: String?
    private(set) var duration: TimeInterval = 0
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func load(_ url: URL) {
        guard player == nil else { return }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            player = p
            duration = p.duration
        } catch {
            errorText = "Could not open the recording: \(error.localizedDescription)"
        }
    }

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard let player else { return }
        // While a capture runs (recording, memo, FT4…) the session is already
        // play-and-record; switching it to .playback would cut the capture off.
        if !AudioActivity.isActive {
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        if player.currentTime >= player.duration - 0.05 { player.currentTime = 0 }
        player.play()
        isPlaying = true
        startTimer()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        stopTimer()
        if let player { currentTime = player.currentTime }
    }

    func seek(to t: TimeInterval) {
        let clamped = min(max(0, t), duration)
        player?.currentTime = clamped
        currentTime = clamped
    }

    func skip(by seconds: TimeInterval) { seek(to: currentTime + seconds) }

    func stop() {
        player?.stop()
        player = nil
        isPlaying = false
        stopTimer()
    }

    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let p = self.player else { return }
                self.currentTime = p.currentTime
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() { timer?.invalidate(); timer = nil }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.isPlaying = false
            self.stopTimer()
            self.currentTime = self.duration
        }
    }
}

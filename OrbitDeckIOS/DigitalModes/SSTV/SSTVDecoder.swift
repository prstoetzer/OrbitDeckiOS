import Foundation
import AVFoundation
import UIKit
import Combine

// ===========================================================================
//  SSTVDecoder.swift — streaming SSTV receive decoder
//
//  Consumes an AudioSource and FM-demodulates the 1500–2300 Hz video subcarrier
//  incrementally (stateful quadrature demod at a 1900 Hz center). A state machine
//  searches for the VIS header (or, in manual mode, a leader tone) and then decodes
//  the image line-by-line as audio arrives, publishing the picture as it builds and
//  trimming consumed samples so memory stays bounded. Saves the finished image.
//
//  Robustness for weak satellite signals:
//   - The mode from the VIS header is verified against the measured line-sync period
//     over the first several lines (a weak Robot 36 header often reads as Robot 72).
//   - A damaged VIS header, or a picture joined mid-transmission with no header at
//     all, falls back to the satellite's expected modes (SSTVModes.expected), chosen
//     by line-sync period. A picture locked that way is placed at the bottom of the
//     frame when its end is heard, since that's where the received lines belong.
//   - Noisy lines (garbled sync, FM-discriminator clicks) are repaired by
//     interpolating from good neighbors; chroma is lightly smoothed (Robot/PD).
//   - Repeated copies of the same picture in one session are combined (median).
//
//  Experimental: timing uses the standard nominal model; on-air slant/tuning may
//  still be needed.
// ===========================================================================

/// Cross-feature hand-off of the live CAT Doppler residual (Hz) to the SSTV decoder,
/// for feed-forward tuning. RigController publishes the current commanded-vs-parked
/// downlink offset here each Doppler tick and clears it (0) when it stops or disconnects;
/// the SSTV decoder subtracts it per audio buffer. Defaults to 0 so an operator WITHOUT
/// CAT control (or with it idle) is completely unaffected. Thread-safe.
enum SSTVDopplerFeed {
    private nonisolated(unsafe) static var _hz = 0.0
    private static let lock = NSLock()
    static var currentHz: Double { lock.withLock { _hz } }
    static func set(_ hz: Double) { lock.withLock { _hz = hz } }
}

/// A leader + start-bit pattern found in the audio, with its decoded VIS code.
/// `parityOK` is false for a header whose parity bit disagrees (a bit was misread).
struct SSTVVISHit {
    let code: Int
    let startIndex: Int        // first sample after the stop bit (image start)
    let parityOK: Bool
    /// The mode named by a clean header (known code with good parity).
    var validMode: SSTVMode? { parityOK ? SSTVModes.mode(forVIS: code) : nil }
}

/// UserDefaults keys for the SSTV settings (own keys; defaults apply when missing).
private enum SSTVSettingsKey {
    static let chromaSmoothing = "orbitdeck.sstv.chromaSmoothing"
    static let autoArm = "orbitdeck.sstv.autoArm"
    static let autoMinElevation = "orbitdeck.sstv.autoMinElevation"
}

@MainActor
final class SSTVDecoder: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var image: UIImage?
    @Published private(set) var modeName = ""
    @Published private(set) var status = String(localized: "Idle")
    @Published var errorText = ""
    /// nil = auto-detect from the VIS header; otherwise force this mode.
    @Published var manualMode: SSTVMode?

    /// Slant correction: fractional clock error (±). A small nonzero value stretches
    /// or compresses each line to straighten a slanted picture (like the "slant" knob
    /// in MMSSTV / Robot36). Applied to the current image and re-decoded live.
    @Published var slant: Double = 0 {
        didSet { lock.lock(); slantMirror = slant; needsRedecode = true; lock.unlock(); work.async { [weak self] in self?.pump() } }
    }
    /// Tuning (frequency) offset in Hz (±). Shifts the demodulated video frequency
    /// mapping to compensate for an off-frequency receiver (brightness/contrast shift).
    @Published var tuningHz: Double = 0 {
        didSet { lock.lock(); tuningMirror = tuningHz; needsRedecode = true; lock.unlock(); work.async { [weak self] in self?.pump() } }
    }
    /// Contrast (luminance gain around mid-gray) and color saturation — cosmetic
    /// post-processing applied during decode; changing either re-decodes live.
    @Published var contrast: Double = 1 {
        didSet { lock.lock(); contrastMirror = contrast; needsRedecode = true; lock.unlock(); work.async { [weak self] in self?.pump() } }
    }
    @Published var saturation: Double = 1 {
        didSet { lock.lock(); saturationMirror = saturation; needsRedecode = true; lock.unlock(); work.async { [weak self] in self?.pump() } }
    }
    /// Horizontal image shift (ms): nudges where each line's pixels are sampled to
    /// correct a left/right offset. Positive shifts the picture left.
    @Published var hShiftMs: Double = 0 {
        didSet { lock.lock(); hShiftMirror = hShiftMs; needsRedecode = true; lock.unlock(); work.async { [weak self] in self?.pump() } }
    }
    /// Automatic Doppler frequency tracking. Each scan line's 1200 Hz horizontal-sync
    /// pulse is a known reference; its measured frequency minus 1200 is the live audio
    /// offset, which is folded into the color mapping per line. This tracks the Doppler
    /// drift of a fast LEO through the pass (and each CAT dial step) so colors stay
    /// correct without a manual tuning knob. The `tuningHz` knob remains an added trim.
    @Published var autoTune: Bool = true {
        didSet { lock.lock(); autoTuneMirror = autoTune; needsRedecode = true; lock.unlock(); work.async { [weak self] in self?.pump() } }
    }
    /// Light spatial smoothing of the chroma channels (Robot / PD modes) to reduce the
    /// color speckle a noisy downlink leaves in the low-rate color scans. Persisted.
    @Published var chromaSmoothing: Bool = UserDefaults.standard.object(forKey: SSTVSettingsKey.chromaSmoothing) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(chromaSmoothing, forKey: SSTVSettingsKey.chromaSmoothing)
            lock.lock(); chromaMirror = chromaSmoothing; needsRedecode = true; lock.unlock()
            work.async { [weak self] in self?.pump() }
        }
    }
    private nonisolated(unsafe) var slantMirror: Double = 0
    private nonisolated(unsafe) var tuningMirror: Double = 0
    private nonisolated(unsafe) var contrastMirror: Double = 1
    private nonisolated(unsafe) var saturationMirror: Double = 1
    private nonisolated(unsafe) var hShiftMirror: Double = 0
    private nonisolated(unsafe) var autoTuneMirror = true
    private nonisolated(unsafe) var chromaMirror = true
    private nonisolated(unsafe) var needsRedecode = false

    /// Input gain (linear) applied to captured audio. SSTV is FM, so this doesn't
    /// change the recovered colors directly, but it keeps a weak signal above the
    /// ADC/quantization noise floor (which *does* wash colors out). Receive-only —
    /// there is no transmit path, hence no output level.
    @Published var inputGain: Float = AudioGainStore.load("orbitdeck.sstv.inputGain") {
        didSet { source?.inputGain = inputGain; AudioGainStore.save("orbitdeck.sstv.inputGain", inputGain) }
    }
    /// Live input level (0…1) for the level meter.
    private(set) lazy var meters = LiveMeters()   // lazy: the init is nonisolated
    private nonisolated(unsafe) var inPeak: Float = 0
    private nonisolated(unsafe) var levelSmoothed: Float = 0
    private nonisolated(unsafe) var levelTimer: DispatchSourceTimer?
    private let levelQueue = DispatchQueue(label: "org.orbitdeck.sstv.level")

    // MARK: Auto start/stop by elevation (settings + state; main actor)

    /// Arm decoding automatically: start when the selected satellite rises above
    /// `autoMinElevation`, stop once it sets. Persisted.
    @Published var autoArm: Bool = UserDefaults.standard.bool(forKey: SSTVSettingsKey.autoArm) {
        didSet {
            UserDefaults.standard.set(autoArm, forKey: SSTVSettingsKey.autoArm)
            autoAttempted = false
            updateAutoTimer()
        }
    }
    @Published var autoMinElevation: Double = UserDefaults.standard.object(forKey: SSTVSettingsKey.autoMinElevation) as? Double ?? 10 {
        didSet { UserDefaults.standard.set(autoMinElevation, forKey: SSTVSettingsKey.autoMinElevation) }
    }
    /// True while the current session was started by the elevation trigger (so it's
    /// the one stopped automatically at set).
    @Published private(set) var autoStarted = false
    /// The satellite an auto-started session is following (its set ends the session).
    private var autoRunningSatellite: SatelliteRecord?
    @Published private(set) var autoSatelliteName = ""
    /// Armed = auto start/stop is on, a satellite is targeted, and we're waiting for it.
    var isArmed: Bool { autoArm && !autoSatelliteName.isEmpty && !isListening }
    private var autoSatellite: SatelliteRecord?
    private weak var autoStore: OrbitStore?
    private var autoSourceFactory: (() -> AudioSource?)?
    /// One auto-start attempt per pass (a manual stop mid-pass isn't overridden).
    private var autoAttempted = false
    private nonisolated(unsafe) var autoTimer: DispatchSourceTimer?
    private let autoQueue = DispatchQueue(label: "org.orbitdeck.sstv.auto")

    private weak var qso: QSOStore?
    private var source: AudioSource?
    private var satName = ""
    /// Gallery entries for combined images this session, by copy group, so a newer
    /// combination (more copies) replaces the one it supersedes.
    private var combinedEntries: [Int: SSTVImageEntry] = [:]

    // Session audio recording, so a decoded image can be re-decoded later with
    // different slant/tuning (a full demod-domain fix). Written on `recQueue`; created
    // lazily on the first frame (like PassRecorder) so the encoder has an active
    // session. The whole listening session goes to one file; each image decoded in it
    // references the same recording.
    private let recQueue = DispatchQueue(label: "org.orbitdeck.sstv.rec")
    private nonisolated(unsafe) var recFile: AVAudioFile?
    private nonisolated(unsafe) var recFormat: AVAudioFormat?
    private nonisolated(unsafe) var recURL: URL?
    private nonisolated(unsafe) var recFilename = ""
    private nonisolated(unsafe) var recRate: Double = 48_000
    private nonisolated(unsafe) var recTried = false

    // Streaming state (touched on `work` and the audio thread; guarded by `lock`).
    private nonisolated(unsafe) var rate: Double = 48_000
    private nonisolated(unsafe) var freq: [Float] = []       // instantaneous frequency stream (Float: half the RAM of the retained image buffer, ample precision for 1200–2300 Hz)
    private nonisolated(unsafe) var sampleBase = 0           // abs index of freq[0]
    private nonisolated(unsafe) var demod = StreamingDemod(rate: 48_000)
    private nonisolated(unsafe) var forcedMode: SSTVMode?
    /// Modes the selected satellite is known to send (fallback for a damaged/missed VIS).
    private nonisolated(unsafe) var expectedModes: [SSTVMode] = []
    private nonisolated(unsafe) let lock = NSLock()
    private nonisolated(unsafe) let work = DispatchQueue(label: "org.orbitdeck.sstv.decode")

    // Decode progress (only touched on `work`, under `lock`).
    private nonisolated(unsafe) var phase: Phase = .searching
    private nonisolated(unsafe) var mode: SSTVMode?
    private nonisolated(unsafe) var imageStart = 0           // abs index of first image line
    private nonisolated(unsafe) var currentLine = 0
    private nonisolated(unsafe) var lastLineStart = 0.0      // abs sample index of the last line's sync (tracks clock drift)
    private nonisolated(unsafe) var rgba: [UInt8] = []
    private nonisolated(unsafe) var lastPublishedLine = -1
    // Per-pixel Y/Cb/Cr as decoded (after contrast/saturation), for YCbCr modes, so
    // chroma can be smoothed at render time.
    private nonisolated(unsafe) var yP: [Float] = []
    private nonisolated(unsafe) var cbP: [Float] = []
    private nonisolated(unsafe) var crP: [Float] = []
    /// Per transmitted line: true if the line was judged noisy/garbled (for repair).
    private nonisolated(unsafe) var lineBad: [Bool] = []
    // Robot 36 carries only one chroma component per line (R-Y even / B-Y odd);
    // hold the most recent of each to reconstruct color for every row.
    private nonisolated(unsafe) var r36Cr: [Double] = []
    private nonisolated(unsafe) var r36Cb: [Double] = []
    // Auto-tune (Doppler AFC) running estimate of the audio-frequency offset (Hz),
    // tracked from each line's sync pulse. `valid` snaps it on the first good line.
    private nonisolated(unsafe) var autoOffsetHz = 0.0
    private nonisolated(unsafe) var autoOffsetValid = false
    /// Mode still to be confirmed from the line-sync period (nil once settled).
    private nonisolated(unsafe) var pending: PendingMode?
    /// False when the picture was locked from line syncs alone (no VIS) — i.e. joined
    /// mid-transmission — so its lines are placed at the bottom when the end is heard.
    private nonisolated(unsafe) var lockedByVIS = true
    private nonisolated(unsafe) var missedSyncRun = 0
    private nonisolated(unsafe) var lastGoodLine = -1
    private nonisolated(unsafe) var lastGoodSyncAbs = 0.0
    private nonisolated(unsafe) var partialEnded = false
    /// Absolute sample index of the last line-sync lock scan while searching (throttle).
    private nonisolated(unsafe) var lastSyncScanAbs = 0
    // Finished pictures this session (only touched on `work`), for combining repeats.
    private nonisolated(unsafe) var sessionCopies: [SessionCopy] = []
    private nonisolated(unsafe) var nextCopyGroup = 0

    private enum Phase { case searching, decoding, done }

    /// A decoded mode awaiting verification against the measured line-sync period.
    /// `vis` is the mode a clean header named (nil for a damaged header); `candidates`
    /// are the modes it may be corrected to.
    private struct PendingMode {
        let vis: SSTVMode?
        let candidates: [SSTVMode]
        /// Damaged header whose code still names a known mode (accepted unverified if
        /// the sync period can't be measured, matching the pre-parity-check behavior).
        let knownCodeOnly: Bool
    }

    private struct SessionCopy {
        let mode: String
        let width: Int, height: Int
        let rgba: [UInt8]
        let group: Int
        /// Offset of this copy relative to its group's first copy: copy(x+dx, y+dy) ≈ ref(x, y).
        let dx: Int, dy: Int
    }

    private enum LineStep { case needMore, decoded, ended }
    private enum ResolveResult { case settled, needMore, changed, aborted }

    /// A nonisolated init lets a throwaway instance be created off the main actor for
    /// offline re-decoding (see `decodeOffline`). All stored properties have defaults.
    nonisolated init() {}

    func attach(_ qso: QSOStore) { self.qso = qso }

    // MARK: Lifecycle

    func start(source: AudioSource, satellite: String, noradID: UInt? = nil) {
        guard !isListening else { return }
        // Only one input capture at a time (FT4/SSTV/recording each open their own engine).
        guard AudioActivity.claimCapture("SSTV") else {
            errorText = String(localized: "Audio is in use by \(AudioActivity.captureHolder ?? String(localized: "another feature")). Stop it first.")
            return
        }
        errorText = ""; image = nil; modeName = ""; status = String(localized: "Listening…")
        self.source = source; self.satName = satellite
        combinedEntries = [:]
        let forced = manualMode
        let expected = SSTVModes.expected(norad: noradID, name: satellite)
        lock.lock()
        freq.removeAll(keepingCapacity: true); sampleBase = 0
        phase = .searching; mode = nil; imageStart = 0; currentLine = 0; rgba = []; lastPublishedLine = -1
        yP = []; cbP = []; crP = []; lineBad = []
        r36Cr = []; r36Cb = []
        pending = nil; lockedByVIS = true; missedSyncRun = 0; lastGoodLine = -1; partialEnded = false
        lastSyncScanAbs = 0
        slantMirror = slant; tuningMirror = tuningHz
        contrastMirror = contrast; saturationMirror = saturation; hShiftMirror = hShiftMs; needsRedecode = false
        autoTuneMirror = autoTune; autoOffsetHz = 0; autoOffsetValid = false
        chromaMirror = chromaSmoothing
        forcedMode = forced
        expectedModes = expected
        lock.unlock()
        work.async { [weak self] in self?.sessionCopies = []; self?.nextCopyGroup = 0 }
        source.inputGain = inputGain
        source.onError = { [weak self] m in self?.errorText = m }
        do {
            try source.start(onFrames: { [weak self] frames in self?.ingest(frames) })
        } catch {
            errorText = error.localizedDescription; self.source = nil
            AudioActivity.releaseCapture("SSTV")
            return
        }
        // Read the capture rate AFTER start(): the shared-hub facade only reports its true
        // rate once attached (network audio is 16 kHz, not the 48 kHz default), so reading it
        // earlier decoded network SSTV at the wrong rate. Frame delivery is asynchronous, so
        // re-creating the demod here — before any frame flows — is race-free (and the default
        // 48 kHz demod harmlessly covers any gap).
        self.rate = source.sampleRate
        lock.lock(); demod = StreamingDemod(rate: rate); lock.unlock()
        // Set up the session recording (lazy file create on the first frame).
        recFilename = "SSTVREC_\(Int(Date().timeIntervalSince1970)).m4a"
        recURL = QSOStore.sstvDir.appendingPathComponent(recFilename)
        recRate = rate; recFile = nil; recFormat = nil; recTried = false
        isListening = true
        AudioActivity.begin()
        scheduleLevelTimer()
    }

    /// Steady input-level meter on a GCD timer (like FT4). A MainActor Task.sleep
    /// loop gets starved by the frequent image-publish Tasks during decode, which
    /// made the meter jitter/flash; a dedicated timer stays smooth.
    private nonisolated func scheduleLevelTimer() {
        let t = DispatchSource.makeTimerSource(queue: levelQueue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let p = self.lock.withLock { () -> Float in let v = self.inPeak; self.inPeak = 0; return v }
            self.levelSmoothed = max(p, self.levelSmoothed * 0.75)   // fast attack, slow release
            let v = self.levelSmoothed
            Task { @MainActor in self.meters.setLevel(v) }
        }
        t.resume()
        levelTimer = t
    }

    func stop() {
        guard isListening else { return }
        source?.stop(); source = nil
        levelTimer?.cancel(); levelTimer = nil
        levelSmoothed = 0; meters.setLevel(0)
        isListening = false
        autoStarted = false
        autoRunningSatellite = nil
        AudioActivity.end()
        AudioActivity.releaseCapture("SSTV")
        lock.lock()
        let decoded = !rgba.isEmpty && currentLine > 0
        // A picture cut off by the stop (e.g. LOS) is still worth keeping if a useful
        // part of it was received; finish and save it as a partial.
        var savePartial = false
        if phase == .decoding, pending == nil, let m = mode {
            savePartial = currentLine >= Self.minimumLines(m)
        }
        lock.unlock()
        if savePartial { work.async { [weak self] in self?.finishImage(stopping: true) } }
        // Finalize the AAC recording; discard it if no image was decoded (nothing
        // references it, so it would just be an orphan file).
        let recorded = recURL
        recQueue.async { [weak self] in
            self?.recFile = nil
            if !decoded, let recorded { try? FileManager.default.removeItem(at: recorded) }
        }
        status = decoded ? String(localized: "Idle — decoded \(modeName)") : String(localized: "Idle")
    }

    // MARK: Auto start/stop by elevation

    /// Point the elevation trigger at the selected satellite (called by the Home card
    /// when it appears or the selection changes). Pass nil to disarm.
    func configureAuto(satellite: SatelliteRecord?, store: OrbitStore, makeSource: @escaping () -> AudioSource?) {
        if satellite?.id != autoSatellite?.id { autoAttempted = false }
        autoSatellite = satellite
        autoSatelliteName = satellite?.name ?? ""
        autoStore = store
        autoSourceFactory = makeSource
        updateAutoTimer()
    }

    private func updateAutoTimer() {
        let want = autoArm && autoSatellite != nil
        if want {
            if autoTimer == nil { scheduleAutoTimer() }
            autoTick()
        } else {
            autoTimer?.cancel(); autoTimer = nil
        }
    }

    /// GCD timer (created nonisolated, hops to the main actor to act) — like the level
    /// meter, never a MainActor sleep loop. The check is cheap (one SGP4 look).
    private nonisolated func scheduleAutoTimer() {
        let t = DispatchSource.makeTimerSource(queue: autoQueue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.autoTick()
            }
        }
        t.resume()
        autoTimer = t
    }

    private func autoTick() {
        guard autoArm, let sat = autoSatellite, let store = autoStore else { return }
        // Respect the card being hidden: no capture for a feature the operator turned off.
        if UserDefaults.standard.string(forKey: FeatureVisibility.sstvKey) == FeatureVisibility.off.rawValue { return }
        let observer = store.preferences.observer
        // Stop on the satellite that started the session, not whatever is selected now (a
        // new selection below the horizon must not cut a decode in progress).
        if isListening, autoStarted, let running = autoRunningSatellite {
            if let rel = try? OrbitPredictor.look(running, observer: observer).elevation, rel < 0 {
                stop()
                status = String(localized: "Auto-stopped — \(running.name) set")
            }
            return
        }
        guard let el = try? OrbitPredictor.look(sat, observer: observer).elevation else { return }
        if el < 0 {
            autoAttempted = false          // re-arm for the next pass
            return
        }
        guard !isListening, !autoAttempted, el >= autoMinElevation else { return }
        autoAttempted = true
        guard let src = autoSourceFactory?() else {
            errorText = String(localized: "Auto start: no audio interface available.")
            return
        }
        start(source: src, satellite: sat.name, noradID: sat.id)
        if isListening {
            autoStarted = true
            autoRunningSatellite = sat
            status = String(localized: "Auto-started — \(sat.name) above \(Int(autoMinElevation))°")
        }
    }

    // MARK: Ingest + pump

    private nonisolated func ingest(_ frames: [Float]) {
        var peak: Float = 0
        for s in frames { let a = abs(s); if a > peak { peak = a } }
        lock.lock()
        if peak > inPeak { inPeak = peak }
        var out = demod.process(frames)
        // Feed-forward Doppler: when CAT is actively tuning this downlink, subtract its
        // current commanded-vs-parked residual so a mid-image dial step is corrected
        // continuously (no color tear) instead of only at the next line's sync. The feed
        // is 0 whenever CAT isn't tuning, so a no-CAT decode is byte-for-byte unchanged.
        // Gated by auto-tune so a fully-manual decode stays raw.
        if autoTuneMirror {
            let ff = SSTVDopplerFeed.currentHz
            if ff != 0 { let f = Float(ff); for i in out.indices { out[i] -= f } }
        }
        freq.append(contentsOf: out)
        lock.unlock()
        recordAudio(frames)
        work.async { [weak self] in self?.pump() }
    }

    /// Append captured audio to the session recording (for later re-decode). Lazily
    /// creates the AAC file on the first frame, when the input session is active.
    private nonisolated func recordAudio(_ frames: [Float]) {
        recQueue.async { [weak self] in
            guard let self else { return }
            if self.recFile == nil {
                guard !self.recTried, let url = self.recURL,
                      let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: self.recRate, channels: 1, interleaved: false) else { return }
                self.recTried = true
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: self.recRate,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 96_000
                ]
                self.recFile = try? AVAudioFile(forWriting: url, settings: settings)
                self.recFormat = fmt
            }
            guard let file = self.recFile, let fmt = self.recFormat,
                  let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames.count)) else { return }
            buf.frameLength = AVAudioFrameCount(frames.count)
            if let ch = buf.floatChannelData {
                frames.withUnsafeBufferPointer { src in ch[0].update(from: src.baseAddress!, count: frames.count) }
            }
            try? file.write(from: buf)
        }
    }

    /// How a VIS hit becomes a decode: the mode to start with plus what (if anything)
    /// must still be verified from the line-sync period. nil = ignore the hit.
    private nonisolated static func startPlan(_ hit: SSTVVISHit, forced: SSTVMode?, expected: [SSTVMode]) -> (mode: SSTVMode, pending: PendingMode?)? {
        if let forced { return (forced, nil) }
        if let v = hit.validMode {
            // Clean header: verify against modes a single misread bit could have
            // turned it into (Robot 36 ↔ Robot 72) plus the satellite's usual modes.
            var alts = SSTVModes.oneBitNeighbors(ofVIS: v.vis)
            for e in expected where !alts.contains(e) { alts.append(e) }
            alts.removeAll { $0 == v }
            return (v, PendingMode(vis: v, candidates: alts, knownCodeOnly: false))
        }
        // Damaged header: try the satellite's expected modes, plus the mode the code
        // still names (bad parity) if any.
        var cands = expected
        let known = SSTVModes.mode(forVIS: hit.code)
        if let known, !cands.contains(known) { cands.append(known) }
        guard let first = cands.first else { return nil }
        return (first, PendingMode(vis: nil, candidates: cands, knownCodeOnly: expected.isEmpty && known != nil))
    }

    /// Seconds of audio kept while searching: enough for a VIS header, or — when there
    /// are candidate modes for a line-sync lock — several lines of the longest one.
    private nonisolated static func searchKeepSeconds(_ candidates: [SSTVMode]) -> Double {
        guard let longest = candidates.map(\.lineMs).max() else { return 2.0 }
        return min(9.0, max(2.0, 7.5 * longest / 1000.0 + 0.5))
    }

    private nonisolated func pump() {
        lock.lock()
        let r = rate
        // Snapshot what we need; keep the lock only for buffer access below.
        let localPhase = phase
        lock.unlock()

        if localPhase == .searching {
            lock.lock()
            let forced = forcedMode
            let expected = expectedModes
            let candidates = forced.map { [$0] } ?? expected
            // The VIS search only needs the recent tail (a header is ~0.6 s).
            let tailN = min(freq.count, Int(r * 2.5))
            let tail = Array(freq.suffix(tailN))
            let tailBase = sampleBase + freq.count - tailN
            let available = sampleBase + freq.count
            lock.unlock()

            var begun = false
            if let hit = Self.findStart(tail, rate: r, forced: forced),
               let plan = Self.startPlan(hit, forced: forced, expected: expected) {
                lock.lock()
                beginDecode(mode: plan.mode, start: tailBase + hit.startIndex, pending: plan.pending, byVIS: true)
                lock.unlock()
                begun = true
            } else if !candidates.isEmpty, Double(available - lastSyncScanAbs) >= r * 0.75 {
                // No (usable) VIS: look for a run of line syncs at a candidate mode's
                // period — a picture joined mid-transmission, or one whose header was lost.
                lastSyncScanAbs = available
                lock.lock()
                let f = freq; let base = sampleBase
                lock.unlock()
                if let sl = Self.findSyncLock(f, rate: r, candidates: candidates) {
                    lock.lock()
                    beginDecode(mode: sl.mode, start: base + sl.start, pending: nil, byVIS: false)
                    lock.unlock()
                    begun = true
                }
            }
            if !begun {
                // Bound memory while searching.
                lock.lock()
                let keep = Int(r * Self.searchKeepSeconds(candidates))
                if freq.count > keep { let drop = freq.count - keep; freq.removeFirst(drop); sampleBase += drop }
                lock.unlock()
                return
            }
        }

        lock.lock()
        let decoding = phase == .decoding
        // A slant/tuning change requests a live re-decode of the current image
        // from the retained sample buffer.
        if decoding, needsRedecode, let m = mode {
            needsRedecode = false
            resetImage(for: m)
        }
        lock.unlock()
        if decoding { decodeAvailableLines(rate: r) }
    }

    /// Start decoding `m` at absolute sample `start`. Caller holds `lock`.
    private nonisolated func beginDecode(mode m: SSTVMode, start: Int, pending p: PendingMode?, byVIS: Bool) {
        mode = m
        imageStart = start
        pending = p
        lockedByVIS = byVIS
        resetImage(for: m)
        needsRedecode = false
        phase = .decoding
        let label = (p != nil) ? String(localized: "Checking mode…")
            : String(localized: "Decoding \(m.name)\(byVIS ? "" : String(localized: " (no VIS)"))…")
        Task { @MainActor in self.modeName = m.name; self.status = label }
    }

    /// Clear the image + per-line state to (re)decode from `imageStart`. Caller holds `lock`.
    private nonisolated func resetImage(for m: SSTVMode) {
        currentLine = 0
        lastLineStart = Double(imageStart)
        rgba = [UInt8](repeating: 0, count: m.width * m.height * 4)
        if m.colorSpace == .ycbcr {
            yP = [Float](repeating: 0, count: m.width * m.height)
            cbP = [Float](repeating: 0.5, count: m.width * m.height)
            crP = [Float](repeating: 0.5, count: m.width * m.height)
        } else {
            yP = []; cbP = []; crP = []
        }
        lineBad = [Bool](repeating: false, count: m.height / m.linesPerScan)
        r36Cr = [Double](repeating: 0.5, count: m.width)
        r36Cb = [Double](repeating: 0.5, count: m.width)
        autoOffsetHz = 0; autoOffsetValid = false
        missedSyncRun = 0; lastGoodLine = -1; lastGoodSyncAbs = Double(imageStart); partialEnded = false
        lastPublishedLine = -1
    }

    private nonisolated func decodeAvailableLines(rate r: Double) {
        while true {
            lock.lock()
            guard phase == .decoding, let m0 = mode else { lock.unlock(); return }
            switch resolvePending(rate: r) {
            case .needMore:
                lock.unlock(); return
            case .aborted:
                lock.unlock()
                Task { @MainActor in self.modeName = ""; self.status = String(localized: "Listening…") }
                return
            case .changed:
                if let m = mode {
                    let note = m == m0 ? "" : String(localized: " (corrected from sync timing)")
                    Task { @MainActor in self.modeName = m.name; self.status = String(localized: "Decoding \(m.name)\(note)…") }
                }
            case .settled:
                break
            }
            guard let m = mode else { lock.unlock(); return }
            let step = advanceLine(rate: r)
            switch step {
            case .needMore:
                lock.unlock(); return
            case .ended:
                lock.unlock(); finishImage(stopping: false); return
            case .decoded:
                break
            }
            // Safety cap: keep memory bounded on very long modes by trimming samples
            // that are safely behind the current decode point.
            let cap = Int(r * 300.0)
            if freq.count > cap {
                let safeAbs = Int(lastLineStart)
                let drop = min(freq.count - cap, max(0, safeAbs - sampleBase))
                if drop > 0 { freq.removeFirst(drop); sampleBase += drop }
            }
            let line = currentLine
            let transmitted = m.height / m.linesPerScan
            // Publish a live preview every few lines (rendered with repair/smoothing).
            var snapshot: [UInt8]?
            if line - lastPublishedLine >= 8 || line == transmitted {
                lastPublishedLine = line
                snapshot = Self.render(rgba, mode: m, y: yP, cb: cbP, cr: crP, lines: line, bad: lineBad,
                                       smooth: chromaMirror, rowShift: 0)
            }
            let w = m.width, h = m.height
            lock.unlock()
            if let snapshot {
                Task { @MainActor in self.image = Self.image(from: snapshot, width: w, height: h) }
            }
        }
    }

    /// Settle a pending mode from the line-sync period measured over the first several
    /// lines. Caller holds `lock`.
    private nonisolated func resolvePending(rate r: Double, final: Bool = false) -> ResolveResult {
        guard let p = pending, let current = mode else { return .settled }
        let all = [current] + p.candidates
        let longest = all.map(\.lineMs).max() ?? current.lineMs
        let span = Int(6.5 * longest / 1000.0 * r)
        let available = sampleBase + freq.count
        if available < imageStart + span, !final { return .needMore }
        let syncMs = all.map(Self.syncMs).min() ?? 9
        let a = imageStart - sampleBase - Int(0.02 * r)
        let dips = Self.syncDips(freq, from: a, to: a + span, rate: r, syncMs: syncMs)
        let measuredMs = Self.medianSpacing(dips).map { $0 / r * 1000.0 }
        var chosen: SSTVMode?
        if let v = p.vis {
            chosen = v
            if let ms = measuredMs {
                // A sync period that is a whole multiple of the header's mode is just
                // missed syncs; only a clear mismatch that fits a candidate corrects it.
                let ratio = ms / v.lineMs
                let multiple = (1...3).contains { abs(ratio - Double($0)) < 0.03 * Double($0) }
                if !multiple, let alt = Self.closestMode(ms, p.candidates, tolerance: 0.02) { chosen = alt }
            }
        } else if let ms = measuredMs {
            chosen = Self.closestMode(ms, p.candidates, tolerance: 0.03)
                ?? Self.closestMode(ms / 2, p.candidates, tolerance: 0.03)   // every other sync missed
        } else if p.knownCodeOnly {
            chosen = p.candidates.first
        }
        pending = nil
        guard let chosen else {
            // Not an SSTV picture we can place: drop its header and keep searching.
            phase = .searching
            mode = nil
            let drop = min(freq.count, max(0, imageStart - sampleBase))
            if drop > 0 { freq.removeFirst(drop); sampleBase += drop }
            lastSyncScanAbs = 0
            return .aborted
        }
        if chosen != current {
            mode = chosen
            resetImage(for: chosen)
        }
        return .changed
    }

    /// Decode the next transmitted line if its audio is available. Caller holds `lock`.
    private nonisolated func advanceLine(rate r: Double) -> LineStep {
        guard let m = mode else { return .ended }
        // Slant correction: a positive/negative `slantMirror` stretches/compresses the
        // effective sample rate so each line lands on the true pixel boundaries.
        let effRate = r * (1.0 + slantMirror)
        let lineSamples = m.lineMs / 1000.0 * effRate
        let transmitted = m.height / m.linesPerScan
        if currentLine >= transmitted { return .ended }

        // Nominal start from the previous line + one line period (tracks drift);
        // the first line starts at the detected image start.
        let nominal = (currentLine == 0) ? Double(imageStart) : lastLineStart + lineSamples
        // Search window: wide on the first line (VIS timing is coarse), narrower
        // afterward. Scale with line length — a long mode (PD) drifts more per
        // line than a short one (Robot), so a fixed window loses lock on PD.
        let searchW = (currentLine == 0) ? max(0.030 * effRate, lineSamples * 0.04)
                                         : max(0.006 * effRate, lineSamples * 0.02)
        let available = sampleBase + freq.count
        // Need enough samples to both search for the sync and decode the line.
        guard Double(available) >= nominal + searchW + lineSamples else { return .needMore }

        // Lock onto the horizontal sync pulse (the lowest-frequency part of the
        // line) so timing errors don't accumulate — the key to a clean image.
        let refined = refineSyncStart(nominal: nominal, mode: m, effRate: effRate, window: searchW)
        let start = refined.start
        lastLineStart = start

        // Auto-tune (Doppler AFC): the sync pulse is nominally 1200 Hz; its measured
        // frequency minus 1200 is the current audio offset. Track it smoothed and add
        // it to the tuning so colors follow Doppler through the pass. Held when this
        // line's sync wasn't confidently located.
        if autoTuneMirror, let syncHz = refined.syncHz {
            let est = syncHz - 1200.0
            if autoOffsetValid { autoOffsetHz += 0.25 * (est - autoOffsetHz) }
            else { autoOffsetHz = est; autoOffsetValid = true }
        }
        let effTuning = tuningMirror + (autoTuneMirror ? autoOffsetHz : 0)
        let syncOK = refined.syncHz != nil

        let offset = Int(start) - sampleBase
        let bad = decodeLine(into: &rgba, mode: m, freqOffset: offset, effRate: effRate, tuning: effTuning,
                             contrast: contrastMirror, saturation: saturationMirror, hShift: hShiftMirror,
                             transmittedLine: currentLine, syncOK: syncOK)
        if currentLine < lineBad.count { lineBad[currentLine] = bad }
        if syncOK { missedSyncRun = 0; lastGoodLine = currentLine; lastGoodSyncAbs = start }
        else { missedSyncRun += 1 }
        currentLine += 1

        // A picture locked from line syncs (no VIS) has no known start, so its end is
        // what places it: the signal stopping (syncs gone for a while) or the next
        // picture's VIS header means the transmission's last line has been heard.
        if !lockedByVIS {
            // ≥ 2 s of missing syncs: shorter dropouts (spin fades) happen mid-picture.
            let endRun = max(3, Int((2.0 / (m.lineMs / 1000.0)).rounded(.up)))
            if missedSyncRun >= endRun { partialEnded = true; return .ended }
            if !syncOK {
                let from = max(0, offset - Int(1.2 * r))
                let to = min(freq.count, offset + Int(lineSamples))
                if to - from > Int(0.5 * r), let hit = Self.findStart(Array(freq[from..<to]), rate: r, forced: nil),
                   hit.validMode != nil {
                    partialEnded = true
                    return .ended
                }
            }
        }
        return .decoded
    }

    /// Refine a line's start by locating the horizontal sync pulse (the lowest-
    /// frequency ~1200 Hz interval) within ±`window` samples of `nominal`, and report
    /// the pulse's measured frequency for the Doppler AFC. Returns `nominal` (and a nil
    /// syncHz) if no convincing dip is found (noise guard). Caller holds `lock`.
    private nonisolated func refineSyncStart(nominal: Double, mode m: SSTVMode, effRate: Double, window: Double) -> (start: Double, syncHz: Double?) {
        let syncMs = m.line.first(where: { $0.channel == .sync })?.ms ?? 5.0
        let syncSamples = max(2, Int(syncMs / 1000.0 * effRate))
        let W = Int(window)
        guard W > 0 else { return (nominal, nil) }
        let step = max(1, syncSamples / 40)
        var bestMean = Double.greatestFiniteMagnitude
        var bestOff = 0
        var off = -W
        while off <= W {
            let s = Int(nominal) + off - sampleBase
            if s >= 0, s + syncSamples <= freq.count {
                var sum = 0.0
                var k = s
                let end = s + syncSamples
                while k < end { sum += Double(freq[k]); k += 1 }
                let mean = sum / Double(syncSamples)
                if mean < bestMean { bestMean = mean; bestOff = off }
            }
            off += step
        }
        guard bestMean.isFinite else { return (nominal, nil) }
        // Accept the sync as a *relative* dip below the line's own average frequency,
        // NOT an absolute "< 1400 Hz". Doppler shifts the whole audio band, so on a
        // fast pass the sync can read ~1500 Hz+ — an absolute test rejected it, the
        // decoder lost per-line lock, and the picture slanted/tore. The sync is always
        // the lowest-frequency interval in a line, so a dip below the line mean is a
        // reliable, tuning-independent detector.
        let lineN = max(1, Int(m.lineMs / 1000.0 * effRate))
        let rs = Int(nominal) - sampleBase
        var refSum = 0.0, refCnt = 0, k = max(0, rs)
        let re = min(freq.count, rs + lineN)
        while k < re { refSum += Double(freq[k]); k += 1; refCnt += 1 }
        let lineMean = refCnt > 0 ? refSum / Double(refCnt) : 1900.0
        let isDip = bestMean < lineMean - 200.0 || bestMean < 1500.0
        guard isDip else { return (nominal, nil) }
        return (nominal + Double(bestOff), bestMean)
    }

    /// Fewest lines worth saving as a picture (shorter is most likely a false lock).
    private nonisolated static func minimumLines(_ m: SSTVMode) -> Int {
        max(8, (m.height / m.linesPerScan) / 20)
    }

    /// Finish the current picture: render (repair + smoothing + partial placement),
    /// save it, and combine it with earlier copies of the same picture. Runs on `work`.
    private nonisolated func finishImage(stopping: Bool) {
        lock.lock()
        guard phase == .decoding, let m = mode else { lock.unlock(); return }
        let transmitted = m.height / m.linesPerScan
        let lines = partialEnded ? max(0, lastGoodLine + 1) : min(currentLine, transmitted)
        // Joined mid-transmission and heard the end: the received lines are the
        // picture's last ones, so they belong at the bottom of the frame.
        let shiftLines = (!lockedByVIS && partialEnded) ? max(0, transmitted - lines) : 0
        let final: [UInt8]? = lines >= Self.minimumLines(m)
            ? Self.render(rgba, mode: m, y: yP, cb: cbP, cr: crP, lines: lines, bad: lineBad,
                          smooth: chromaMirror, rowShift: shiftLines * m.linesPerScan)
            : nil
        let partial = lines < transmitted
        let startSec = rate > 0 ? Double(imageStart) / rate : 0
        // Keep only the audio after the last decoded line, so the search neither
        // re-locks onto this picture's tail nor loses a header that followed it.
        let lineSamples = m.lineMs / 1000.0 * rate * (1.0 + slantMirror)
        let keepFrom = Int((partialEnded ? lastGoodSyncAbs : lastLineStart) + lineSamples)
        let drop = min(freq.count, max(0, keepFrom - sampleBase))
        if drop > 0 { freq.removeFirst(drop); sampleBase += drop }
        phase = stopping ? .done : .searching
        currentLine = 0; lastPublishedLine = -1; pending = nil; partialEnded = false
        lastSyncScanAbs = 0
        let w = m.width, h = m.height
        lock.unlock()
        guard let final else {
            if !stopping { Task { @MainActor in self.modeName = ""; self.status = String(localized: "Listening…") } }
            return
        }
        let label = m.name + (partial ? " (partial)" : "")
        let combined = addSessionCopy(final, mode: m.name, width: w, height: h)
        Task { @MainActor in
            guard let img = Self.image(from: final, width: w, height: h) else { return }
            self.image = img
            self.status = self.isListening ? String(localized: "Decoded \(label)") : String(localized: "Idle — saved \(label)")
            self.save(img, mode: label, startSec: startSec)
            if let combined, let cimg = Self.image(from: combined.rgba, width: w, height: h) {
                self.saveCombined(cimg, mode: m.name, copies: combined.count, group: combined.group)
            }
        }
    }

    @MainActor private func save(_ img: UIImage, mode: String, startSec: Double = 0) {
        guard let data = img.pngData() else { return }
        let name = "SSTV_\(Int(Date().timeIntervalSince1970)).png"
        let url = QSOStore.sstvDir.appendingPathComponent(name)
        do {
            try data.write(to: url)
            // Reference the session recording so this image can be re-decoded later.
            qso?.addSSTVImage(SSTVImageEntry(sat: satName, date: Date(), mode: mode, filename: name,
                                             audioFile: recFilename.isEmpty ? nil : recFilename,
                                             audioRate: recRate, audioStartSec: startSec))
        } catch { errorText = String(localized: "Could not save image: \(error.localizedDescription)") }
    }

    /// Save a combination of repeated copies alongside the originals. A newer
    /// combination of the same picture (more copies) replaces this session's previous
    /// one; the individual copies are always kept.
    @MainActor private func saveCombined(_ img: UIImage, mode: String, copies: Int, group: Int) {
        guard let data = img.pngData() else { return }
        let name = "SSTV_\(Int(Date().timeIntervalSince1970))_combined\(copies).png"
        do {
            try data.write(to: QSOStore.sstvDir.appendingPathComponent(name))
            if let old = combinedEntries[group] { qso?.deleteSSTVImage(old) }
            let entry = SSTVImageEntry(sat: satName, date: Date(), mode: "\(mode) (combined ×\(copies))", filename: name)
            qso?.addSSTVImage(entry)
            combinedEntries[group] = entry
        } catch { errorText = String(localized: "Could not save image: \(error.localizedDescription)") }
    }

    // MARK: Line decode

    /// Decode one transmitted line into `rgb` (and the Y/Cb/Cr planes for YCbCr modes).
    /// Returns true if the line looks noisy/garbled and should be repaired.
    private nonisolated func decodeLine(into rgb: inout [UInt8], mode m: SSTVMode, freqOffset: Int,
                                       effRate: Double, tuning: Double, contrast: Double, saturation: Double,
                                       hShift: Double, transmittedLine tl: Int, syncOK: Bool) -> Bool {
        let w = m.width, h = m.height
        // Line quality: the fraction of video samples far outside the 1500–2300 Hz band.
        // A clean FM signal stays inside it; when the signal sinks into the noise the
        // discriminator throws wild excursions ("clicks"). A missed sync plus a few
        // clicks, or many clicks alone, marks the line for repair.
        var videoMs = 0.0
        for seg in m.line { if seg.channel == .sync || seg.channel == .gap { videoMs += seg.ms } else { break } }
        var outN = 0, totN = 0
        do {
            let lo = Float(1100.0 + tuning), hi = Float(2700.0 + tuning)
            var k = max(0, freqOffset + Int(videoMs / 1000.0 * effRate))
            let kEnd = min(freq.count, freqOffset + Int(m.lineMs / 1000.0 * effRate))
            while k < kEnd { let v = freq[k]; if v < lo || v > hi { outN += 1 }; totN += 1; k += 2 }
        }
        let noise = totN > 0 ? Double(outN) / Double(totN) : 1
        let bad = noise > 0.10 || (!syncOK && noise > 0.04)

        // Cosmetic post-processing: contrast stretches luminance around mid-gray;
        // saturation scales chroma deviation from neutral.
        func cst(_ v: Double) -> Double { (v - 0.5) * contrast + 0.5 }
        func sat(_ v: Double) -> Double { (v - 0.5) * saturation + 0.5 }
        func csRGB(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
            let rr = cst(r), gg = cst(g), bb = cst(b)
            let luma = 0.299 * rr + 0.587 * gg + 0.114 * bb
            return (luma + (rr - luma) * saturation, luma + (gg - luma) * saturation, luma + (bb - luma) * saturation)
        }
        // Average the instantaneous frequency across each pixel's whole sample window
        // (not a single point) — this is the main noise reduction. Black = 1500 Hz,
        // white = 2300 Hz; `tuning` shifts the mapping for an off-frequency receiver.
        func sampleValue(segOffsetMs: Double, segMs: Double, px: Int) -> Double {
            let t0 = segOffsetMs + Double(px) / Double(w) * segMs + hShift
            let t1 = segOffsetMs + Double(px + 1) / Double(w) * segMs + hShift
            var i0 = freqOffset + Int(t0 / 1000.0 * effRate)
            var i1 = freqOffset + Int(t1 / 1000.0 * effRate)
            if i1 <= i0 { i1 = i0 + 1 }
            i0 = max(0, i0); i1 = min(freq.count, i1)
            guard i1 > i0 else { return 0 }
            var s = 0.0; for k in i0..<i1 { s += Double(freq[k]) }
            let f = s / Double(i1 - i0)
            return max(0, min(1, (f - 1500.0 - tuning) / 800.0))
        }
        var chan: [SSTVChannel: [Double]] = [:]
        var offMs = 0.0
        for seg in m.line {
            if seg.channel == .sync || seg.channel == .gap { offMs += seg.ms; continue }
            var row = [Double](repeating: 0, count: w)
            for px in 0..<w { row[px] = sampleValue(segOffsetMs: offMs, segMs: seg.ms, px: px) }
            chan[seg.channel] = row
            offMs += seg.ms
        }
        func put(_ y: Int, _ x: Int, _ rr: Double, _ g: Double, _ b: Double) {
            guard y >= 0, y < h, x >= 0, x < w else { return }
            let o = (y * w + x) * 4
            rgb[o] = UInt8(max(0, min(255, rr * 255)))
            rgb[o+1] = UInt8(max(0, min(255, g * 255)))
            rgb[o+2] = UInt8(max(0, min(255, b * 255)))
            rgb[o+3] = 255
        }
        // YCbCr pixel: also kept in the planes so chroma can be smoothed at render.
        func putYC(_ y: Int, _ x: Int, _ Y: Double, _ cb: Double, _ cr: Double) {
            guard y >= 0, y < h, x >= 0, x < w else { return }
            let i = y * w + x
            if i < yP.count { yP[i] = Float(Y); cbP[i] = Float(cb); crP[i] = Float(cr) }
            let (rr, g, b) = Self.ycbcr(Y, cb, cr); put(y, x, rr, g, b)
        }
        switch m.packing {
        case .perLine:
            if m.colorSpace == .rgb {
                let rC = chan[.r], gC = chan[.g], bC = chan[.b]
                for x in 0..<w { let (rr, g, b) = csRGB(rC?[x] ?? 0, gC?[x] ?? 0, bC?[x] ?? 0); put(tl, x, rr, g, b) }
            } else {
                let y0 = chan[.y0], cb = chan[.cb], cr = chan[.cr]
                for x in 0..<w { putYC(tl, x, cst(y0?[x] ?? 0), sat(cb?[x] ?? 0.5), sat(cr?[x] ?? 0.5)) }
            }
        case .pdDouble:
            let y0 = chan[.y0], y1 = chan[.y1], cb = chan[.cb], cr = chan[.cr]
            for x in 0..<w {
                let cbx = sat(cb?[x] ?? 0.5), crx = sat(cr?[x] ?? 0.5)
                putYC(tl*2, x, cst(y0?[x] ?? 0), cbx, crx)
                putYC(tl*2+1, x, cst(y1?[x] ?? 0), cbx, crx)
            }
        case .robot36:
            // One Y line + one chroma component this line (R-Y on even, B-Y on odd);
            // reuse the freshest of the other component from the neighbor line. A noisy
            // line's chroma isn't kept, so it can't smear into the next line's color.
            let y0 = chan[.y0] ?? [Double](repeating: 0, count: w)
            let c = chan[.cb] ?? [Double](repeating: 0.5, count: w)
            if !bad { if tl % 2 == 0 { r36Cr = c } else { r36Cb = c } }
            for x in 0..<w {
                let cr = x < r36Cr.count ? r36Cr[x] : 0.5
                let cb = x < r36Cb.count ? r36Cb[x] : 0.5
                putYC(tl, x, cst(y0[x]), sat(cb), sat(cr))
            }
        }
        return bad
    }

    // MARK: Render (smoothing, repair, placement)

    /// Build the displayed/saved picture from the decoded buffers:
    ///  1. chroma smoothing — a light 3×3 binomial blur of Cb/Cr (YCbCr modes only),
    ///     using only good rows so a noisy line can't bleed color into its neighbors;
    ///  2. noisy-line repair — runs of up to three bad transmitted lines between good
    ///     ones are replaced by a linear blend of the good lines above and below;
    ///  3. placement — shift everything down `rowShift` rows (partial capture).
    nonisolated static func render(_ rgba: [UInt8], mode m: SSTVMode, y yP: [Float], cb cbP: [Float], cr crP: [Float],
                                   lines: Int, bad: [Bool], smooth: Bool, rowShift: Int) -> [UInt8] {
        let w = m.width, h = m.height, lps = m.linesPerScan
        guard rgba.count == w * h * 4 else { return rgba }
        var out = rgba
        let lines = min(lines, h / lps)
        let rowsDone = min(h, lines * lps)
        @inline(__always) func lineBad(_ t: Int) -> Bool { t < bad.count && bad[t] }
        @inline(__always) func rowOK(_ r: Int) -> Bool { r >= 0 && r < rowsDone && !lineBad(r / lps) }
        @inline(__always) func u8(_ v: Double) -> UInt8 { UInt8(max(0, min(255, v * 255))) }

        if smooth, m.colorSpace == .ycbcr, yP.count == w * h, cbP.count == w * h, crP.count == w * h {
            let kw: [Float] = [1, 2, 1]
            for r in 0..<rowsDone where rowOK(r) {
                for x in 0..<w {
                    var sCb: Float = 0, sCr: Float = 0, sW: Float = 0
                    for dy in -1...1 {
                        let rr = r + dy
                        guard rowOK(rr) else { continue }
                        let wy = kw[dy + 1]
                        for dx in -1...1 {
                            let xx = x + dx
                            guard xx >= 0, xx < w else { continue }
                            let wt = wy * kw[dx + 1], i = rr * w + xx
                            sCb += wt * cbP[i]; sCr += wt * crP[i]; sW += wt
                        }
                    }
                    guard sW > 0 else { continue }
                    let i = r * w + x
                    let (cr, cg, cb) = ycbcr(Double(yP[i]), Double(sCb / sW), Double(sCr / sW))
                    let o = i * 4
                    out[o] = u8(cr); out[o+1] = u8(cg); out[o+2] = u8(cb); out[o+3] = 255
                }
            }
        }

        var t = 0
        while t < lines {
            guard lineBad(t) else { t += 1; continue }
            var e = t
            while e + 1 < lines, lineBad(e + 1) { e += 1 }
            if e - t + 1 <= 3, t > 0, e + 1 < lines {
                let top = t * lps - 1, bottom = (e + 1) * lps
                let span = Double(bottom - top)
                for r in (top + 1)..<bottom {
                    let f = Double(r - top) / span
                    for x in 0..<w {
                        let a = (top * w + x) * 4, b = (bottom * w + x) * 4, o = (r * w + x) * 4
                        for c in 0..<3 {
                            out[o + c] = UInt8(max(0, min(255, (Double(out[a + c]) * (1 - f) + Double(out[b + c]) * f).rounded())))
                        }
                        out[o + 3] = 255
                    }
                }
            }
            t = e + 1
        }

        if rowShift > 0 {
            var shifted = [UInt8](repeating: 0, count: out.count)
            let rows = h - rowShift
            if rows > 0 { shifted.replaceSubrange(rowShift * w * 4 ..< h * w * 4, with: out[0 ..< rows * w * 4]) }
            out = shifted
        }
        return out
    }

    // MARK: Combining repeated copies

    /// Remember a finished picture and, if it matches an earlier copy (same mode, high
    /// correlation after a small alignment search), return the per-pixel combination of
    /// every copy in its group. Runs on `work`.
    private nonisolated func addSessionCopy(_ px: [UInt8], mode: String, width w: Int, height h: Int) -> (rgba: [UInt8], count: Int, group: Int)? {
        var best: (group: Int, dx: Int, dy: Int, corr: Double)?
        var seen = Set<Int>()
        for c in sessionCopies where c.mode == mode && c.width == w && c.height == h && !seen.contains(c.group) {
            seen.insert(c.group)      // compare against each group's first (reference) copy
            if let s = Self.similarity(c.rgba, px, width: w, height: h), s.corr >= 0.85, s.corr > (best?.corr ?? 0) {
                best = (c.group, s.dx, s.dy, s.corr)
            }
        }
        let group: Int
        if let best { group = best.group } else { group = nextCopyGroup; nextCopyGroup += 1 }
        sessionCopies.append(SessionCopy(mode: mode, width: w, height: h, rgba: px, group: group,
                                         dx: best?.dx ?? 0, dy: best?.dy ?? 0))
        // Bound memory: drop the oldest group once many pictures have accumulated.
        if sessionCopies.count > 16, let oldest = sessionCopies.first?.group, oldest != group {
            sessionCopies.removeAll { $0.group == oldest }
        }
        let members = sessionCopies.filter { $0.group == group }
        guard best != nil, members.count >= 2 else { return nil }
        return (Self.combine(members.map { ($0.rgba, $0.dx, $0.dy) }, width: w, height: h), members.count, group)
    }

    /// Luma correlation of `b` against reference `a` on a coarse grid, searching small
    /// offsets (b(x+dx, y+dy) ≈ a(x, y)). Only pixels decoded in both are compared, so
    /// a partial copy still matches. nil if too little overlaps.
    nonisolated static func similarity(_ a: [UInt8], _ b: [UInt8], width w: Int, height h: Int) -> (corr: Double, dx: Int, dy: Int)? {
        guard a.count == w * h * 4, b.count == a.count, w > 0, h > 0 else { return nil }
        let gx = max(1, w / 48), gy = max(1, h / 36)
        let gridN = (w / gx) * (h / gy)
        func luma(_ p: [UInt8], _ x: Int, _ y: Int) -> Double? {
            let o = (y * w + x) * 4
            guard p[o + 3] == 255 else { return nil }
            return 0.299 * Double(p[o]) + 0.587 * Double(p[o + 1]) + 0.114 * Double(p[o + 2])
        }
        func corr(_ dx: Int, _ dy: Int) -> Double? {
            var n = 0.0, sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
            var y = 0
            while y < h {
                var x = 0
                while x < w {
                    let xb = x + dx, yb = y + dy
                    if xb >= 0, xb < w, yb >= 0, yb < h, let la = luma(a, x, y), let lb = luma(b, xb, yb) {
                        n += 1; sa += la; sb += lb; saa += la * la; sbb += lb * lb; sab += la * lb
                    }
                    x += gx
                }
                y += gy
            }
            guard n >= Double(gridN) / 4 else { return nil }
            let va = saa - sa * sa / n, vb = sbb - sb * sb / n
            guard va > 1e-6, vb > 1e-6 else { return nil }
            return (sab - sa * sb / n) / (va * vb).squareRoot()
        }
        var best: (corr: Double, dx: Int, dy: Int)?
        for dy in stride(from: -8, through: 8, by: 2) {
            for dx in stride(from: -8, through: 8, by: 2) {
                if let c = corr(dx, dy), c > (best?.corr ?? -2) { best = (c, dx, dy) }
            }
        }
        guard let coarse = best else { return nil }
        for dy in (coarse.dy - 1)...(coarse.dy + 1) {
            for dx in (coarse.dx - 1)...(coarse.dx + 1) where !(dx == coarse.dx && dy == coarse.dy) {
                if let c = corr(dx, dy), c > (best?.corr ?? -2) { best = (c, dx, dy) }
            }
        }
        return best
    }

    /// Per-pixel combination of aligned copies in the first copy's frame: the mean of
    /// two, the median of three or more (rejects a copy's local noise burst outright).
    /// Pixels missing from a copy (partial) are simply left out of that pixel's vote.
    nonisolated static func combine(_ copies: [(rgba: [UInt8], dx: Int, dy: Int)], width w: Int, height h: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let n = copies.count
        var vals = [[UInt8]](repeating: [UInt8](repeating: 0, count: n), count: 3)
        for y in 0..<h {
            for x in 0..<w {
                var c = 0
                for cp in copies {
                    let xs = x + cp.dx, ys = y + cp.dy
                    guard xs >= 0, xs < w, ys >= 0, ys < h else { continue }
                    let o = (ys * w + xs) * 4
                    guard cp.rgba[o + 3] == 255 else { continue }
                    vals[0][c] = cp.rgba[o]; vals[1][c] = cp.rgba[o + 1]; vals[2][c] = cp.rgba[o + 2]
                    c += 1
                }
                guard c > 0 else { continue }
                let o = (y * w + x) * 4
                for ch in 0..<3 {
                    if c <= 2 {
                        out[o + ch] = UInt8((Int(vals[ch][0]) + Int(vals[ch][c - 1]) + 1) / 2)
                    } else {
                        vals[ch][0..<c].sort()
                        out[o + ch] = c % 2 == 1 ? vals[ch][c / 2]
                                                 : UInt8((Int(vals[ch][c / 2 - 1]) + Int(vals[ch][c / 2]) + 1) / 2)
                    }
                }
                out[o + 3] = 255
            }
        }
        return out
    }

    // MARK: Start detection

    /// Find a VIS header: a 1900 Hz leader followed by the 1200 Hz start bit, then 7
    /// data bits (LSB first; 1100 Hz = 1, 1300 Hz = 0), an even-parity bit and the stop
    /// bit. Returns the first clean header, else the first damaged one (unknown code or
    /// bad parity) so the caller can fall back to the satellite's expected modes. With a
    /// forced mode any header is accepted. Indices are relative to `f`.
    nonisolated static func findStart(_ f: [Float], rate: Double, forced: SSTVMode?) -> SSTVVISHit? {
        let bit = Int(rate * 0.030)
        let leader = Int(rate * 0.100)
        guard bit > 0, f.count > leader + 12 * bit else { return nil }
        // Prefix sums make every window average O(1), so the scan can step finely.
        var pre = [Double](repeating: 0, count: f.count + 1)
        for i in 0..<f.count { pre[i + 1] = pre[i] + Double(f[i]) }
        func avg(_ a: Int, _ b: Int) -> Double {
            let lo = max(0, a), hi = min(f.count, b); guard hi > lo else { return 0 }
            return (pre[hi] - pre[lo]) / Double(hi - lo)
        }
        let step = max(1, Int(rate * 0.001))
        let half = bit / 2, trim = bit / 6
        var firstDamaged: SSTVVISHit?
        var n = leader
        while n + 12 * bit < f.count {
            if abs(avg(n - leader, n) - 1900) < 90, abs(avg(n, n + bit) - 1200) < 100 {
                // Align on the leader → start-bit edge (largest step down in frequency).
                var s0 = n, bestEdge = -Double.greatestFiniteMagnitude
                var m = n - half
                while m <= n + half {
                    let e = avg(m - half, m) - avg(m, m + half)
                    if e > bestEdge { bestEdge = e; s0 = m }
                    m += max(1, step / 4)
                }
                // The start bit's own frequency is the 1200 Hz reference, so a small audio
                // offset (SSB mistuning) doesn't flip the 1100/1300 Hz bit decisions.
                let ref = avg(s0 + trim, s0 + bit - trim)
                let start = s0 + bit
                var code = 0, ones = 0
                for b in 0..<7 where avg(start + b * bit + trim, start + (b + 1) * bit - trim) < ref {
                    code |= (1 << b); ones += 1
                }
                let parityBit = avg(start + 7 * bit + trim, start + 8 * bit - trim) < ref
                let hit = SSTVVISHit(code: code, startIndex: start + 8 * bit + bit,   // 7 data + parity + stop
                                     parityOK: (ones + (parityBit ? 1 : 0)) % 2 == 0)
                if forced != nil || hit.validMode != nil { return hit }
                if firstDamaged == nil { firstDamaged = hit }
                n = s0 + 10 * bit                 // skip past this header
                continue
            }
            n += step
        }
        return firstDamaged
    }

    // MARK: Line-sync analysis (mode verification and VIS-less lock)

    nonisolated static func syncMs(_ m: SSTVMode) -> Double {
        m.line.first(where: { $0.channel == .sync })?.ms ?? 5.0
    }

    /// Positions (indices into `f`) of horizontal-sync pulses in `f[a..<b]`: runs where
    /// a sync-length moving average dips well below the span's typical frequency. The
    /// threshold is relative (Doppler-tolerant) and samples are clamped first so a
    /// discriminator click can't drag the reference down.
    nonisolated static func syncDips(_ f: [Float], from a: Int, to b: Int, rate: Double, syncMs: Double) -> [Int] {
        let lo = max(0, a), hi = min(f.count, b)
        let S = max(4, Int(syncMs / 1000.0 * rate))
        guard hi - lo > 4 * S else { return [] }
        let stride = max(1, Int(rate * 0.0005))
        var pre = [Double](repeating: 0, count: hi - lo + 1)
        for i in lo..<hi { pre[i - lo + 1] = pre[i - lo] + Double(min(2600, max(1000, f[i]))) }
        var ma: [Double] = [], pos: [Int] = []
        ma.reserveCapacity((hi - lo) / stride + 1); pos.reserveCapacity((hi - lo) / stride + 1)
        var i = lo
        while i + S <= hi { ma.append((pre[i + S - lo] - pre[i - lo]) / Double(S)); pos.append(i); i += stride }
        guard ma.count > 8 else { return [] }
        let sorted = ma.sorted()
        let floor = sorted[sorted.count / 100]
        let mean = ma.reduce(0, +) / Double(ma.count)
        guard mean - floor > 250 else { return [] }
        let thr = floor + 0.35 * (mean - floor)
        let minRun = max(1, Int(0.0015 * rate) / stride)
        var dips: [Int] = []
        var k = 0
        while k < ma.count {
            guard ma[k] < thr else { k += 1; continue }
            var e = k
            while e + 1 < ma.count, ma[e + 1] < thr { e += 1 }
            if e - k + 1 >= minRun {
                let c = (pos[k] + pos[e]) / 2
                if let last = dips.last, c - last < S {} else { dips.append(c) }
            }
            k = e + 1
        }
        return dips
    }

    /// Median spacing (samples) between consecutive sync dips — the line period, robust
    /// to an occasional missed or spurious sync.
    nonisolated static func medianSpacing(_ dips: [Int]) -> Double? {
        guard dips.count >= 4 else { return nil }
        let d = zip(dips.dropFirst(), dips).map { Double($0 - $1) }.sorted()
        return d[d.count / 2]
    }

    nonisolated static func closestMode(_ periodMs: Double, _ modes: [SSTVMode], tolerance: Double) -> SSTVMode? {
        modes.map { ($0, abs(periodMs / $0.lineMs - 1)) }
            .filter { $0.1 < tolerance }
            .min { $0.1 < $1.1 }?.0
    }

    /// Lock onto a picture without a VIS header: find a run of line syncs whose spacing
    /// fits one of `candidates`. Requires ≥ 5 syncs on a consistent grid (one missed
    /// sync between neighbors allowed) so noise can't trigger it. Returns the mode and
    /// the index (in `f`) of the run's first sync.
    nonisolated static func findSyncLock(_ f: [Float], rate: Double, candidates: [SSTVMode]) -> (mode: SSTVMode, start: Int)? {
        guard let syncMs = candidates.map(syncMs).min() else { return nil }
        let dips = syncDips(f, from: 0, to: f.count, rate: rate, syncMs: syncMs)
        guard let med = medianSpacing(dips) else { return nil }
        let medMs = med / rate * 1000.0
        guard let m = closestMode(medMs, candidates, tolerance: 0.02) else { return nil }
        let P = m.lineMs / 1000.0 * rate
        let tol = 0.012 * P + 0.002 * rate
        var best: (first: Int, count: Int)?
        for i in dips.indices {
            var cur = dips[i], count = 1, spanLines = 0
            for j in (i + 1)..<dips.count {
                let d = Double(dips[j] - cur)
                if d > 2 * P + tol { break }
                for k in 1...2 where abs(d - Double(k) * P) < tol {
                    cur = dips[j]; count += 1; spanLines += k
                    break
                }
            }
            if count >= 5, count * 10 >= 6 * (spanLines + 1), count > (best?.count ?? 0) {
                best = (dips[i], count)
            }
        }
        guard let best else { return nil }
        return (m, best.first)
    }

    nonisolated static func ycbcr(_ y: Double, _ cb: Double, _ cr: Double) -> (Double, Double, Double) {
        let Y = y * 255.0, Cb = cb * 255.0 - 128.0, Cr = cr * 255.0 - 128.0
        return ((Y + 1.402 * Cr) / 255.0, (Y - 0.344136 * Cb - 0.714136 * Cr) / 255.0, (Y + 1.772 * Cb) / 255.0)
    }

    nonisolated static func image(from bytes: [UInt8], width: Int, height: Int) -> UIImage? {
        guard width > 0, height > 0, bytes.count == width * height * 4 else { return nil }
        var data = bytes
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: &data, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: cs, bitmapInfo: info),
              let cg = ctx.makeImage() else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: Offline re-decode (from a recording)

    /// Decode a whole buffer of captured audio in one pass, for re-decoding a saved
    /// image with different slant / auto-tune. Reuses the same demod, VIS/sync-lock,
    /// mode verification, line decode and render as the live path but runs to completion
    /// and returns the image instead of publishing/saving. Runs on a throwaway decoder
    /// instance, so it never touches the live decode state. Not tied to an AudioSource —
    /// no capture claim. `satellite` supplies the expected-mode fallback.
    nonisolated func decodeOffline(frames: [Float], rate r: Double, forced: SSTVMode?,
                                   slant: Double, autoTune: Bool, tuning: Double,
                                   satellite: String = "") -> (image: UIImage, mode: String)? {
        var d = StreamingDemod(rate: r)
        let f = d.process(frames)
        let expected = SSTVModes.expected(norad: nil, name: satellite)
        let candidates = forced.map { [$0] } ?? expected
        var plan: (mode: SSTVMode, start: Int, pending: PendingMode?, byVIS: Bool)?
        // The recording runs from just before the chosen picture to the end of the session,
        // so only look for its header near the start: a later picture's clean header must
        // not win (and a whole-session prefix sum would cost hundreds of MB).
        let head = Array(f.prefix(Int(r * 4)))
        if let hit = Self.findStart(head, rate: r, forced: forced), let p = Self.startPlan(hit, forced: forced, expected: expected) {
            plan = (p.mode, hit.startIndex, p.pending, true)
        } else if !candidates.isEmpty {
            // No header: scan the recording in overlapping windows for a line-sync lock.
            let win = Int(r * Self.searchKeepSeconds(candidates))
            var a = 0
            while a < f.count, plan == nil {
                let b = min(f.count, a + win)
                if let sl = Self.findSyncLock(Array(f[a..<b]), rate: r, candidates: candidates) {
                    plan = (sl.mode, a + sl.start, nil, false)
                }
                a += max(1, win / 2)
            }
        }
        guard let plan else { return nil }
        lock.lock()
        rate = r; freq = f; sampleBase = 0
        slantMirror = slant; tuningMirror = tuning; autoTuneMirror = autoTune
        contrastMirror = 1; saturationMirror = 1; hShiftMirror = 0
        chromaMirror = UserDefaults.standard.object(forKey: SSTVSettingsKey.chromaSmoothing) as? Bool ?? true
        beginDecodeOffline(mode: plan.mode, start: plan.start, pending: plan.pending, byVIS: plan.byVIS)
        if resolvePending(rate: r, final: true) == .aborted { lock.unlock(); return nil }
        while advanceLine(rate: r) == .decoded {}
        guard let m = mode else { lock.unlock(); return nil }
        let transmitted = m.height / m.linesPerScan
        let lines = partialEnded ? max(0, lastGoodLine + 1) : min(currentLine, transmitted)
        let shiftLines = (!lockedByVIS && partialEnded) ? max(0, transmitted - lines) : 0
        let snap = Self.render(rgba, mode: m, y: yP, cb: cbP, cr: crP, lines: lines, bad: lineBad,
                               smooth: chromaMirror, rowShift: shiftLines * m.linesPerScan)
        let w = m.width, h = m.height
        lock.unlock()
        guard let img = Self.image(from: snap, width: w, height: h) else { return nil }
        return (img, m.name + (lines < transmitted ? " (partial)" : ""))
    }

    /// `beginDecode` without the main-actor status publish (offline instance). Caller holds `lock`.
    private nonisolated func beginDecodeOffline(mode m: SSTVMode, start: Int, pending p: PendingMode?, byVIS: Bool) {
        mode = m; imageStart = start; pending = p; lockedByVIS = byVIS
        resetImage(for: m)
        phase = .decoding
    }
}

/// Stateful quadrature FM discriminator for streaming demodulation (1900 Hz center).
///
/// Mixes the video subcarrier to baseband, then runs I/Q through a CASCADED
/// one-pole lowpass. A single weak pole (the previous design) left the mixer sum
/// image (~1900+f, i.e. 3.4–4.2 kHz) and a wide noise band in the signal, which
/// biased the arctan frequency estimate toward the 1900 Hz center — the cause of
/// the noisy, washed-out picture. Three poles at ~900 Hz roll the image/noise off
/// ~34 dB while still passing the ±400 Hz video deviation.
struct StreamingDemod {
    let rate: Double
    private let w: Double
    private var phase = 0.0
    private var prevI = 0.0, prevQ = 0.0
    private let a: Double
    private let stages = 3
    private var fi: [Double]
    private var fq: [Double]

    init(rate: Double) {
        self.rate = rate
        self.w = 2.0 * Double.pi * 1900.0 / rate
        // Per-pole cutoff ≈ 900 Hz (one-pole: a = 1 − e^(−2π·fc/fs)).
        self.a = 1.0 - exp(-2.0 * Double.pi * 900.0 / rate)
        self.fi = [Double](repeating: 0, count: stages)
        self.fq = [Double](repeating: 0, count: stages)
    }

    mutating func process(_ x: [Float]) -> [Float] {
        var out = [Float](); out.reserveCapacity(x.count)
        let twoPi = 2.0 * Double.pi
        for s in x {
            let c = cos(phase), sn = sin(phase)
            phase += w; if phase > twoPi { phase -= twoPi }
            var i = Double(s) * c
            var q = -Double(s) * sn
            for k in 0..<stages { fi[k] += a * (i - fi[k]); i = fi[k] }
            for k in 0..<stages { fq[k] += a * (q - fq[k]); q = fq[k] }
            let dphi = atan2(q * prevI - i * prevQ, i * prevI + q * prevQ)
            prevI = i; prevQ = q
            out.append(Float(1900.0 + dphi * rate / twoPi))
        }
        return out
    }
}

// ===========================================================================
//  SSDV — Slow Scan Digital Video picture receive (packetized JPEG)
//
//  Implemented from the public SSDV packet format description (UKHAS wiki "SSDV")
//  and the JPEG standard (ITU-T T.81); no code was taken from the reference SSDV
//  implementation. Every packet is 256 bytes:
//
//    0      sync 0x55 (some downlinks omit it: 255 bytes)
//    1      type: 0x66 normal (Reed-Solomon FEC), 0x67 no FEC
//    2–5    callsign, base 40, big-endian
//    6      image ID
//    7–8    packet ID, big-endian
//    9, 10  width, height in 16-pixel units
//    11     flags 00qqqexx: qqq = quality level XOR 4, e = last packet (EOI),
//           xx = luma sampling (0 = 2×2, 1 = 1×2, 2 = 2×1, 3 = 1×1, H×V)
//    12     offset of the first MCU that starts in this packet (0xFF = none)
//    13–14  index of that MCU (0xFFFF = none)
//    15…    payload: 205 bytes (FEC) or 237 bytes (no FEC)
//    then   CRC-32 of byte 1 through the end of the payload, big-endian
//    then   32 Reed-Solomon parity bytes (FEC only) over bytes 1–223
//
//  The payload is baseline JPEG entropy-coded data with the standard (Annex K)
//  Huffman tables and no 0xFF byte stuffing. The first MCU that starts in a packet
//  is byte aligned at the MCU offset and codes its DC coefficients absolutely
//  (prediction restarts at 0); following MCUs are differential as usual, and the
//  bits of an MCU that doesn't fit carry on into the next packet. To rebuild a
//  JPEG the receiver decodes each run of MCUs to coefficients, fills MCUs it never
//  received with zero coefficients (mid gray), and re-encodes the whole picture
//  with one continuous DC prediction under standard headers.
// ===========================================================================

/// One parsed, CRC-checked SSDV packet.
struct SSDVPacket: Equatable, Sendable {
    var fec: Bool
    var callsign: String
    var imageID: UInt8
    var packetID: UInt16
    /// Width and height in pixels (the header carries them in 16-pixel units).
    var width: Int
    var height: Int
    /// Quality level 0…7 (4 = the default).
    var quality: Int
    var eoi: Bool
    /// Luma sampling mode 0…3 (see `SSDV.sampling`).
    var sampling: Int
    var mcuOffset: Int
    var mcuIndex: Int
    var payload: [UInt8]
    /// Bytes the Reed-Solomon decoder corrected (0 when the CRC passed as received).
    var repairedBytes = 0

    /// True if an MCU starts in this packet.
    var hasMCUStart: Bool { mcuOffset != 0xFF && mcuIndex != 0xFFFF && mcuOffset < payload.count }
}

enum SSDV {
    static let packetSize = 256
    static let sync: UInt8 = 0x55
    static let typeFEC: UInt8 = 0x66
    static let typeNoFEC: UInt8 = 0x67
    static let headerSize = 15
    nonisolated static func payloadSize(fec: Bool) -> Int { fec ? 205 : 237 }

    /// Luma sampling factors (H, V) for a mode; chroma is always one block each.
    nonisolated static func sampling(_ mode: Int) -> (h: Int, v: Int) {
        switch mode & 3 {
        case 0: return (2, 2)
        case 1: return (1, 2)
        case 2: return (2, 1)
        default: return (1, 1)
        }
    }

    // MARK: Callsign (base 40)

    /// Base-40 callsign: '0'–'9' → 1–10, 'A'–'Z' → 14–39, anything else 0; the first
    /// character is the least significant digit. Up to 6 characters.
    nonisolated static func encodeCallsign(_ call: String) -> UInt32 {
        var x: UInt32 = 0
        for c in Array(call.uppercased().unicodeScalars.prefix(6)).reversed() {
            x &*= 40
            switch c.value {
            case 0x41...0x5A: x &+= c.value - 0x41 + 14
            case 0x30...0x39: x &+= c.value - 0x30 + 1
            default: break
            }
        }
        return x
    }

    /// Decode a base-40 callsign; nil for codes beyond six characters (40^6).
    nonisolated static func decodeCallsign(_ code: UInt32) -> String? {
        guard code < 0xF424_0000 else { return nil }
        var x = code, out = ""
        while x > 0 {
            let s = x % 40
            x /= 40
            switch s {
            case 1...10: out.unicodeScalars.append(UnicodeScalar(UInt8(0x30 + s - 1)))
            case 14...39: out.unicodeScalars.append(UnicodeScalar(UInt8(0x41 + s - 14)))
            default: out += "-"
            }
        }
        return out
    }

    // MARK: CRC-32

    private static let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    /// CRC-32 (IEEE 802.3, reflected, init/xorout 0xFFFFFFFF). "123456789" → 0xCBF43926.
    nonisolated static func crc32<S: Sequence>(_ bytes: S) -> UInt32 where S.Element == UInt8 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }

    private nonisolated static func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    // MARK: Packet parse / build

    /// Parse one 256-byte packet (the sync byte may be wrong; it isn't covered by the
    /// CRC or the FEC). Repairs it with the Reed-Solomon parity if the CRC fails.
    nonisolated static func parse(_ raw: [UInt8]) -> SSDVPacket? {
        guard raw.count == packetSize else { return nil }
        var b = raw
        b[0] = sync
        if let p = header(b, repaired: 0) { return p }
        // CRC failed (or the type byte is damaged): try the FEC.
        var block = Array(b[1...])
        guard let fixed = SSDVReedSolomon.decode(&block), fixed > 0 else { return nil }
        b.replaceSubrange(1..., with: block)
        guard b[1] == typeFEC else { return nil }
        return header(b, repaired: fixed)
    }

    /// The header fields of a 256-byte packet whose CRC checks; nil otherwise.
    private nonisolated static func header(_ b: [UInt8], repaired: Int) -> SSDVPacket? {
        guard b.count == packetSize else { return nil }
        let fec: Bool
        switch b[1] {
        case typeFEC: fec = true
        case typeNoFEC: fec = false
        default: return nil
        }
        let crcAt = headerSize + payloadSize(fec: fec)
        guard crc32(b[1..<crcAt]) == be32(b, crcAt) else { return nil }
        guard let call = decodeCallsign(be32(b, 2)), b[9] > 0, b[10] > 0, b[11] & 0xC0 == 0 else { return nil }
        let flags = b[11]
        return SSDVPacket(fec: fec, callsign: call, imageID: b[6],
                          packetID: UInt16(b[7]) << 8 | UInt16(b[8]),
                          width: Int(b[9]) * 16, height: Int(b[10]) * 16,
                          quality: Int((flags >> 3) & 7) ^ 4, eoi: flags & 0x04 != 0,
                          sampling: Int(flags & 3), mcuOffset: Int(b[12]),
                          mcuIndex: Int(b[13]) << 8 | Int(b[14]),
                          payload: Array(b[headerSize..<crcAt]), repairedBytes: repaired)
    }

    /// Serialize a packet (with its CRC and, for FEC packets, the Reed-Solomon parity).
    nonisolated static func build(_ p: SSDVPacket) -> [UInt8] {
        let size = payloadSize(fec: p.fec)
        var b: [UInt8] = [sync, p.fec ? typeFEC : typeNoFEC]
        let call = encodeCallsign(p.callsign)
        b += [UInt8(call >> 24), UInt8((call >> 16) & 0xFF), UInt8((call >> 8) & 0xFF), UInt8(call & 0xFF)]
        b.append(p.imageID)
        b += [UInt8(p.packetID >> 8), UInt8(p.packetID & 0xFF)]
        b += [UInt8(p.width / 16), UInt8(p.height / 16)]
        b.append(UInt8(((p.quality ^ 4) & 7) << 3) | (p.eoi ? 0x04 : 0) | UInt8(p.sampling & 3))
        b.append(UInt8(p.mcuOffset & 0xFF))
        b += [UInt8((p.mcuIndex >> 8) & 0xFF), UInt8(p.mcuIndex & 0xFF)]
        var payload = Array(p.payload.prefix(size))
        if payload.count < size { payload += [UInt8](repeating: 0xFF, count: size - payload.count) }
        b += payload
        let crc = crc32(b[1...])
        b += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
        if p.fec { b += SSDVReedSolomon.encode(Array(b[1...])) }
        return b
    }

    /// Find an SSDV packet in a received frame's info field: a 256-byte packet with
    /// its sync byte or a 255-byte packet without it, possibly after a short header
    /// of the satellite's own. Runs the cheap CRC check on every candidate position
    /// before spending the Reed-Solomon decoder on the likeliest few.
    nonisolated static func packet(inFrame info: [UInt8]) -> SSDVPacket? {
        let n = info.count
        guard n >= packetSize - 1 else { return nil }
        func candidate(_ start: Int, _ withSync: Bool) -> [UInt8]? {
            if withSync {
                guard start >= 0, start + packetSize <= n else { return nil }
                return Array(info[start..<(start + packetSize)])
            }
            guard start >= 0, start + packetSize - 1 <= n else { return nil }
            return [sync] + info[start..<(start + packetSize - 1)]
        }
        var starts: [(Int, Bool)] = []
        for i in 0..<n where info[i] == typeFEC || info[i] == typeNoFEC {
            if i > 0, info[i - 1] == sync { starts.append((i - 1, true)) }
            starts.append((i, false))
        }
        // The whole frame and its tail, for a packet whose header was damaged in transit.
        let likely = [(0, true), (0, false), (n - packetSize, true), (n - packetSize + 1, false)]
        for (start, withSync) in starts + likely {
            if var c = candidate(start, withSync) {
                c[0] = sync
                if let p = header(c, repaired: 0) { return p }
            }
        }
        for (start, withSync) in (likely + starts).prefix(8) {
            if let c = candidate(start, withSync), let p = parse(c) { return p }
        }
        return nil
    }

    // MARK: JPEG tables

    /// Zigzag index → natural (row-major) index.
    static let zigzag: [Int] = [
        0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
        12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63]

    /// T.81 Annex K.1 quantization tables (natural order).
    static let lumaQuant: [Int] = [
        16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55,
        14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
        18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92,
        49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99]
    static let chromaQuant: [Int] = [
        17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
        24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99]
        + [Int](repeating: 99, count: 32)

    /// JPEG quality (IJG scale) used for each SSDV quality level 0…7.
    static let qualityLevels = [13, 18, 29, 43, 50, 71, 86, 100]

    /// The luma and chroma quantization tables for a quality level, in zigzag order.
    nonisolated static func quantTables(quality level: Int) -> (luma: [Int], chroma: [Int]) {
        let q = qualityLevels[max(0, min(7, level))]
        let scale = q < 50 ? 5000 / q : 200 - 2 * q
        func scaled(_ t: [Int]) -> [Int] { zigzag.map { max(1, min(255, (t[$0] * scale + 50) / 100)) } }
        return (scaled(lumaQuant), scaled(chromaQuant))
    }

    /// T.81 Annex K.3 Huffman tables: DC luma, DC chroma, AC luma, AC chroma.
    static let dcLuma = SSDVHuffman(bits: [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0], values: Array(0...11))
    static let dcChroma = SSDVHuffman(bits: [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0], values: Array(0...11))
    static let acLuma = SSDVHuffman(bits: [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7D], values: [
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
        0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xA1, 0x08, 0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0,
        0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
        0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
        0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7,
        0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3, 0xC4, 0xC5,
        0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA, 0xE1, 0xE2,
        0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
        0xF9, 0xFA])
    static let acChroma = SSDVHuffman(bits: [0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77], values: [
        0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
        0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xA1, 0xB1, 0xC1, 0x09, 0x23, 0x33, 0x52, 0xF0,
        0x15, 0x62, 0x72, 0xD1, 0x0A, 0x16, 0x24, 0x34, 0xE1, 0x25, 0xF1, 0x17, 0x18, 0x19, 0x1A, 0x26,
        0x27, 0x28, 0x29, 0x2A, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
        0x69, 0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5,
        0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3,
        0xC4, 0xC5, 0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA,
        0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
        0xF9, 0xFA])

    // MARK: Block coding

    /// Decode one 8×8 block (zigzag order) into `out[base..<base+64]`; `pred` is the
    /// component's DC prediction (updated).
    nonisolated static func decodeBlock(_ r: inout SSDVBitReader, dc: SSDVHuffman, ac: SSDVHuffman,
                                        pred: inout Int, into out: inout [Int16], at base: Int) throws {
        let s = try dc.decode(&r)
        guard s <= 11 else { throw SSDVError.badData }
        let diff = s == 0 ? 0 : extend(try r.bits(s), s)
        pred += diff
        out[base] = Int16(clamping: pred)
        var k = 1
        while k < 64 {
            let rs = try ac.decode(&r)
            let run = rs >> 4, size = rs & 15
            if size == 0 {
                if run == 15 { k += 16; continue }
                break
            }
            k += run
            guard k < 64, size <= 10 else { throw SSDVError.badData }
            out[base + k] = Int16(clamping: extend(try r.bits(size), size))
            k += 1
        }
        guard k <= 64 else { throw SSDVError.badData }
    }

    @inline(__always) nonisolated static func extend(_ v: Int, _ s: Int) -> Int {
        v < 1 << (s - 1) ? v - (1 << s) + 1 : v
    }

    /// Encode one block (zigzag order) from `coef[base..<base+64]`.
    nonisolated static func encodeBlock(_ w: inout SSDVBitWriter, dc: SSDVHuffman, ac: SSDVHuffman,
                                        pred: inout Int, _ coef: [Int16], at base: Int) {
        let value = max(-1024, min(1023, Int(coef[base])))
        let diff = value - pred
        pred = value
        let s = bitLength(diff)
        dc.encode(s, &w)
        if s > 0 { w.put(diff < 0 ? diff + (1 << s) - 1 : diff, s) }
        var run = 0
        for k in 1..<64 {
            let c = max(-1023, min(1023, Int(coef[base + k])))
            if c == 0 { run += 1; continue }
            while run > 15 { ac.encode(0xF0, &w); run -= 16 }
            let size = bitLength(c)
            ac.encode(run << 4 | size, &w)
            w.put(c < 0 ? c + (1 << size) - 1 : c, size)
            run = 0
        }
        if run > 0 { ac.encode(0x00, &w) }
    }

    @inline(__always) nonisolated static func bitLength(_ v: Int) -> Int {
        let m = v.magnitude
        return m == 0 ? 0 : UInt.bitWidth - m.leadingZeroBitCount
    }

    // MARK: JPEG output

    /// A baseline JFIF JPEG from MCU coefficients (zigzag order, quantized, absolute
    /// DC). A nil MCU is one never received, written as mid gray.
    nonisolated static func jpeg(width: Int, height: Int, sampling: Int, quality: Int, mcus: [[Int16]?]) -> [UInt8] {
        let (h, v) = Self.sampling(sampling)
        let lumaBlocks = h * v
        let q = quantTables(quality: quality)
        var out: [UInt8] = [0xFF, 0xD8,
                            0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00,
                            0x00, 0x01, 0x00, 0x01, 0x00, 0x00]
        out += [0xFF, 0xDB, 0x00, 0x84, 0x00] + q.luma.map { UInt8($0) } + [0x01] + q.chroma.map { UInt8($0) }
        out += [0xFF, 0xC0, 0x00, 0x11, 0x08, UInt8(height >> 8), UInt8(height & 0xFF),
                UInt8(width >> 8), UInt8(width & 0xFF), 0x03,
                0x01, UInt8(h << 4 | v), 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01]
        let tables: [(UInt8, SSDVHuffman)] = [(0x00, dcLuma), (0x10, acLuma), (0x01, dcChroma), (0x11, acChroma)]
        let dhtLength = 2 + tables.reduce(0) { $0 + 17 + $1.1.values.count }
        out += [0xFF, 0xC4, UInt8(dhtLength >> 8), UInt8(dhtLength & 0xFF)]
        for (id, t) in tables { out.append(id); out += t.bits.map { UInt8($0) }; out += t.values.map { UInt8($0) } }
        out += [0xFF, 0xDA, 0x00, 0x0C, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3F, 0x00]
        var w = SSDVBitWriter(stuffing: true)
        var preds = [0, 0, 0]
        let blocks = lumaBlocks + 2
        let gray = [Int16](repeating: 0, count: blocks * 64)
        for m in mcus {
            let c = m.map { $0.count == blocks * 64 ? $0 : gray } ?? gray
            for b in 0..<blocks {
                let comp = b < lumaBlocks ? 0 : b - lumaBlocks + 1
                encodeBlock(&w, dc: comp == 0 ? dcLuma : dcChroma, ac: comp == 0 ? acLuma : acChroma,
                            pred: &preds[comp], c, at: b * 64)
            }
        }
        w.flush()
        out += w.bytes
        out += [0xFF, 0xD9]
        return out
    }

    // MARK: Encoder

    /// Packetize a baseline JPEG as SSDV packets (for tests and for sending a
    /// picture). The picture must be a multiple of 16 pixels, grayscale or YCbCr
    /// with 1×1 chroma and one of SSDV's luma samplings, in a single scan; its
    /// coefficients are requantized to the SSDV tables for `quality`.
    nonisolated static func encode(jpeg: [UInt8], callsign: String, imageID: UInt8,
                                   quality: Int = 4, fec: Bool = true) throws -> [[UInt8]] {
        let src = try SSDVJPEGSource(jpeg)
        let dst = quantTables(quality: quality)
        let blocks = src.lumaBlocks + 2
        let size = payloadSize(fec: fec)
        var packets: [SSDVPacket] = []
        var payload: [UInt8] = []
        var acc = 0, accBits = 0
        var start: (offset: Int, index: Int)?
        func emitIfFull() {
            guard payload.count == size else { return }
            packets.append(SSDVPacket(fec: fec, callsign: callsign, imageID: imageID,
                                      packetID: UInt16(truncatingIfNeeded: packets.count),
                                      width: src.width, height: src.height,
                                      quality: quality, eoi: false, sampling: src.mode,
                                      mcuOffset: start?.offset ?? 0xFF, mcuIndex: start?.index ?? 0xFFFF,
                                      payload: payload))
            payload = []; start = nil
        }
        func put(_ value: Int, _ n: Int) {
            for i in stride(from: n - 1, through: 0, by: -1) {
                acc = acc << 1 | (value >> i) & 1; accBits += 1
                if accBits == 8 { payload.append(UInt8(acc)); acc = 0; accBits = 0; emitIfFull() }
            }
        }
        var preds = [0, 0, 0]
        for (index, mcu) in src.mcus.enumerated() {
            if start == nil {
                // The packet's first MCU: byte aligned, DC coded absolutely.
                if accBits > 0 { put((1 << (8 - accBits)) - 1, 8 - accBits) }
                start = (payload.count, index)
                preds = [0, 0, 0]
            }
            var coef = [Int16](repeating: 0, count: blocks * 64)
            for b in 0..<blocks {
                let comp = b < src.lumaBlocks ? 0 : b - src.lumaBlocks + 1
                let table = comp == 0 ? dst.luma : dst.chroma
                let sq = src.quant(forComponent: comp)
                for k in 0..<64 where mcu[b * 64 + k] != 0 {
                    let x = Double(mcu[b * 64 + k]) * Double(sq[k]) / Double(table[k])
                    coef[b * 64 + k] = Int16(clamping: Int(x.rounded()))
                }
            }
            var w = SSDVBitWriter(stuffing: false)
            for b in 0..<blocks {
                let comp = b < src.lumaBlocks ? 0 : b - src.lumaBlocks + 1
                encodeBlock(&w, dc: comp == 0 ? dcLuma : dcChroma, ac: comp == 0 ? acLuma : acChroma,
                            pred: &preds[comp], coef, at: b * 64)
            }
            for (value, n) in w.codes { put(value, n) }
        }
        if accBits > 0 { put((1 << (8 - accBits)) - 1, 8 - accBits) }
        if !payload.isEmpty {
            payload += [UInt8](repeating: 0xFF, count: size - payload.count)
            emitIfFull()
        }
        guard !packets.isEmpty else { throw SSDVError.badData }
        packets[packets.count - 1].eoi = true
        return packets.map(build)
    }
}

enum SSDVError: Error { case outOfData, badData, unsupported(String) }

/// A canonical JPEG Huffman table (BITS counts for code lengths 1…16, then symbols).
struct SSDVHuffman: Sendable {
    let bits: [Int]
    let values: [Int]
    private let maxCode: [Int]      // per length 1…16 (index 0 unused); -1 = none
    private let valPtr: [Int]
    private let minCode: [Int]
    private let codeFor: [Int]      // symbol → code
    private let lengthFor: [Int]    // symbol → length (0 = not in the table)

    init(bits: [Int], values: [Int]) {
        self.bits = bits; self.values = values
        var maxCode = [Int](repeating: -1, count: 17), valPtr = [Int](repeating: 0, count: 17)
        var minCode = [Int](repeating: 0, count: 17)
        var codeFor = [Int](repeating: 0, count: 256), lengthFor = [Int](repeating: 0, count: 256)
        var code = 0, k = 0
        for len in 1...16 {
            let n = len - 1 < bits.count ? bits[len - 1] : 0
            if n > 0 {
                valPtr[len] = k; minCode[len] = code
                for _ in 0..<n {
                    if k < values.count { codeFor[values[k] & 0xFF] = code; lengthFor[values[k] & 0xFF] = len }
                    code += 1; k += 1
                }
                maxCode[len] = code - 1
            }
            code <<= 1
        }
        self.maxCode = maxCode; self.valPtr = valPtr; self.minCode = minCode
        self.codeFor = codeFor; self.lengthFor = lengthFor
    }

    nonisolated func decode(_ r: inout SSDVBitReader) throws -> Int {
        var code = 0
        for len in 1...16 {
            code = code << 1 | (try r.bit())
            if maxCode[len] >= 0, code <= maxCode[len] {
                let i = valPtr[len] + code - minCode[len]
                guard i >= 0, i < values.count else { throw SSDVError.badData }
                return values[i]
            }
        }
        throw SSDVError.badData
    }

    nonisolated func encode(_ symbol: Int, _ w: inout SSDVBitWriter) {
        let len = lengthFor[symbol & 0xFF]
        if len > 0 { w.put(codeFor[symbol & 0xFF], len) }
    }
}

/// MSB-first bit reader over unstuffed entropy-coded bytes.
struct SSDVBitReader {
    let bytes: [UInt8]
    private(set) var position = 0      // in bits

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    nonisolated mutating func bit() throws -> Int {
        guard position < bytes.count * 8 else { throw SSDVError.outOfData }
        let b = Int(bytes[position >> 3]) >> (7 - (position & 7)) & 1
        position += 1
        return b
    }

    nonisolated mutating func bits(_ n: Int) throws -> Int {
        var v = 0
        for _ in 0..<n { v = v << 1 | (try bit()) }
        return v
    }
}

/// MSB-first bit writer; `stuffing` adds JPEG's 0x00 after every 0xFF byte. Without
/// stuffing it also keeps the (value, length) codes, for packing into SSDV packets.
struct SSDVBitWriter {
    let stuffing: Bool
    private(set) var bytes: [UInt8] = []
    private(set) var codes: [(Int, Int)] = []
    private var acc = 0, count = 0

    init(stuffing: Bool) { self.stuffing = stuffing }

    nonisolated mutating func put(_ value: Int, _ n: Int) {
        guard n > 0 else { return }
        if !stuffing { codes.append((value & ((1 << n) - 1), n)) }
        for i in stride(from: n - 1, through: 0, by: -1) {
            acc = acc << 1 | (value >> i) & 1
            count += 1
            if count == 8 { emit() }
        }
    }

    /// Pad the last byte with 1 bits.
    nonisolated mutating func flush() {
        guard count > 0 else { return }
        while count < 8 { acc = acc << 1 | 1; count += 1 }
        emit()
    }

    private nonisolated mutating func emit() {
        let b = UInt8(acc & 0xFF)
        bytes.append(b)
        if stuffing, b == 0xFF { bytes.append(0x00) }
        acc = 0; count = 0
    }
}

/// A baseline JPEG decoded to quantized coefficients (input to the SSDV encoder).
struct SSDVJPEGSource {
    var width = 0, height = 0
    /// SSDV sampling mode of the picture.
    var mode = 3
    var lumaBlocks: Int { let s = SSDV.sampling(mode); return s.h * s.v }
    /// Each MCU's blocks (luma blocks, then Cb, Cr), zigzag order.
    var mcus: [[Int16]] = []
    private var quantTables: [Int: [Int]] = [:]
    private var componentQuant: [Int] = [0, 1, 1]

    nonisolated func quant(forComponent c: Int) -> [Int] {
        quantTables[componentQuant[min(c, componentQuant.count - 1)]] ?? [Int](repeating: 1, count: 64)
    }

    init(_ data: [UInt8]) throws {
        guard data.count > 4, data[0] == 0xFF, data[1] == 0xD8 else { throw SSDVError.unsupported("not a JPEG") }
        var i = 2
        var huff: [Int: SSDVHuffman] = [:]         // class << 4 | id
        var comps: [(id: Int, h: Int, v: Int, tq: Int)] = []
        var restart = 0
        func u16(_ at: Int) -> Int { Int(data[at]) << 8 | Int(data[at + 1]) }
        while i + 4 <= data.count {
            guard data[i] == 0xFF else { throw SSDVError.badData }
            let marker = data[i + 1]
            if marker == 0xFF { i += 1; continue }
            if marker == 0xD9 { break }
            let len = u16(i + 2)
            let seg = i + 4, end = i + 2 + len
            guard len >= 2, end <= data.count else { throw SSDVError.badData }
            switch marker {
            case 0xDB:
                var p = seg
                while p < end {
                    let pq = Int(data[p] >> 4), tq = Int(data[p] & 15); p += 1
                    guard p + 64 * (pq + 1) <= end else { throw SSDVError.badData }
                    var t: [Int] = []
                    for _ in 0..<64 { t.append(pq == 0 ? Int(data[p]) : u16(p)); p += pq + 1 }
                    quantTables[tq] = t
                }
            case 0xC0, 0xC1:
                guard len >= 8, data[seg] == 8 else { throw SSDVError.unsupported("12-bit JPEG") }
                height = u16(seg + 1); width = u16(seg + 3)
                let n = Int(data[seg + 5])
                guard seg + 6 + n * 3 <= end else { throw SSDVError.badData }
                for c in 0..<n {
                    let b = seg + 6 + c * 3
                    comps.append((Int(data[b]), Int(data[b + 1] >> 4), Int(data[b + 1] & 15), Int(data[b + 2])))
                }
            case 0xC2, 0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF:
                throw SSDVError.unsupported("only baseline JPEG")
            case 0xC4:
                var p = seg
                while p + 17 <= end {
                    let tc = Int(data[p])
                    let bits = (0..<16).map { Int(data[p + 1 + $0]) }
                    let n = bits.reduce(0, +)
                    guard p + 17 + n <= end else { throw SSDVError.badData }
                    huff[tc] = SSDVHuffman(bits: bits, values: (0..<n).map { Int(data[p + 17 + $0]) })
                    p += 17 + n
                }
            case 0xDD:
                restart = u16(seg)
            case 0xDA:
                try decodeScan(data, header: seg, end: end, comps: comps, huff: huff, restart: restart)
                return
            default:
                break
            }
            i = end
        }
        throw SSDVError.badData
    }

    private mutating func decodeScan(_ data: [UInt8], header: Int, end: Int,
                                     comps: [(id: Int, h: Int, v: Int, tq: Int)],
                                     huff: [Int: SSDVHuffman], restart: Int) throws {
        guard width > 0, height > 0, width % 16 == 0, height % 16 == 0, width <= 4080, height <= 4080 else {
            throw SSDVError.unsupported("picture must be a multiple of 16 pixels, up to 4080")
        }
        let ns = Int(data[header])
        guard ns == comps.count, comps.count == 1 || comps.count == 3 else { throw SSDVError.unsupported("components") }
        var tables: [(dc: SSDVHuffman, ac: SSDVHuffman)] = []
        for c in 0..<ns {
            let sel = data[header + 2 + c * 2]
            guard let dc = huff[Int(sel >> 4)], let ac = huff[0x10 | Int(sel & 15)] else { throw SSDVError.badData }
            tables.append((dc, ac))
        }
        if comps.count == 1 {
            mode = 3; componentQuant = [comps[0].tq, comps[0].tq, comps[0].tq]
        } else {
            guard comps[1].h == 1, comps[1].v == 1, comps[2].h == 1, comps[2].v == 1 else {
                throw SSDVError.unsupported("chroma sampling")
            }
            switch (comps[0].h, comps[0].v) {
            case (2, 2): mode = 0
            case (1, 2): mode = 1
            case (2, 1): mode = 2
            case (1, 1): mode = 3
            default: throw SSDVError.unsupported("luma sampling")
            }
            componentQuant = comps.map(\.tq)
        }
        // Entropy-coded data: split at restart markers, removing the byte stuffing.
        var segments: [[UInt8]] = [[]]
        var p = end
        while p < data.count {
            let b = data[p]
            if b == 0xFF, p + 1 < data.count {
                let m = data[p + 1]
                if m == 0x00 { segments[segments.count - 1].append(0xFF); p += 2; continue }
                if (0xD0...0xD7).contains(m) { segments.append([]); p += 2; continue }
                if m == 0xFF { p += 1; continue }
                break
            }
            segments[segments.count - 1].append(b); p += 1
        }
        let s = SSDV.sampling(mode)
        let total = (width / (8 * s.h)) * (height / (8 * s.v))
        let blocks = lumaBlocks + 2
        let coded = comps.count == 1 ? 1 : blocks      // grayscale: no chroma blocks coded
        var segIndex = 0
        var reader = SSDVBitReader(segments[0])
        var preds = [0, 0, 0]
        mcus.reserveCapacity(total)
        for m in 0..<total {
            if restart > 0, m > 0, m % restart == 0 {
                segIndex += 1
                reader = SSDVBitReader(segIndex < segments.count ? segments[segIndex] : [])
                preds = [0, 0, 0]
            }
            var mcu = [Int16](repeating: 0, count: blocks * 64)
            for b in 0..<coded {
                let comp = b < lumaBlocks ? 0 : b - lumaBlocks + 1
                try SSDV.decodeBlock(&reader, dc: tables[comp].dc, ac: tables[comp].ac,
                                     pred: &preds[comp], into: &mcu, at: b * 64)
            }
            mcus.append(mcu)
        }
    }
}

/// Reed-Solomon RS(255,223) over GF(2^8) with the CCSDS parameters (field polynomial
/// x^8+x^7+x^2+x+1, first consecutive root 112, primitive element α^11, 32 roots) in
/// the conventional (not dual-basis) symbol representation. Corrects up to 16 byte
/// errors per codeword. The first byte is the highest-degree coefficient.
enum SSDVReedSolomon {
    static let nroots = 32
    static let fcr = 112
    static let prim = 11

    private static let field: (exp: [UInt8], log: [Int]) = {
        var exp = [UInt8](repeating: 0, count: 512), log = [Int](repeating: -1, count: 256)
        var x = 1
        for i in 0..<255 {
            exp[i] = UInt8(x); log[x] = i
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x187 }
        }
        for i in 255..<512 { exp[i] = exp[i - 255] }
        return (exp, log)
    }()

    @inline(__always) private nonisolated static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        a == 0 || b == 0 ? 0 : field.exp[field.log[Int(a)] + field.log[Int(b)]]
    }
    @inline(__always) private nonisolated static func div(_ a: UInt8, _ b: UInt8) -> UInt8 {
        a == 0 ? 0 : field.exp[(field.log[Int(a)] - field.log[Int(b)] + 255) % 255]
    }
    @inline(__always) private nonisolated static func alpha(_ e: Int) -> UInt8 {
        field.exp[((e % 255) + 255) % 255]
    }
    private nonisolated static func power(_ x: UInt8, _ e: Int) -> UInt8 {
        x == 0 ? 0 : field.exp[(field.log[Int(x)] * e) % 255]
    }

    /// Generator polynomial, lowest degree first (g[32] = 1).
    private static let generator: [UInt8] = {
        var g: [UInt8] = [1]
        for i in 0..<nroots {
            let root = alpha(prim * (fcr + i))
            var next = [UInt8](repeating: 0, count: g.count + 1)
            for j in 0..<g.count {
                next[j + 1] ^= g[j]
                next[j] ^= mul(g[j], root)
            }
            g = next
        }
        return g
    }()

    /// The 32 parity bytes for up to 223 data bytes (a shorter block is a shortened
    /// code, with leading zeros implied).
    nonisolated static func encode(_ data: [UInt8]) -> [UInt8] {
        var rem = [UInt8](repeating: 0, count: nroots)
        for d in data {
            let fb = d ^ rem[0]
            rem.removeFirst(); rem.append(0)
            if fb != 0 { for i in 0..<nroots { rem[i] ^= mul(fb, generator[nroots - 1 - i]) } }
        }
        return rem
    }

    private nonisolated static func syndromes(_ block: [UInt8]) -> [UInt8] {
        (0..<nroots).map { i in
            let beta = alpha(prim * (fcr + i))
            var s: UInt8 = 0
            for c in block { s = mul(s, beta) ^ c }
            return s
        }
    }

    /// Correct a codeword (data then parity, at most 255 bytes) in place. Returns the
    /// number of bytes corrected (0 = it was clean), or nil if it can't be corrected.
    nonisolated static func decode(_ block: inout [UInt8]) -> Int? {
        let n = block.count
        guard n > nroots, n <= 255 else { return nil }
        let s = syndromes(block)
        if s.allSatisfy({ $0 == 0 }) { return 0 }
        // Berlekamp–Massey: the error locator Λ(x), lowest degree first.
        var c: [UInt8] = [1], b: [UInt8] = [1]
        var l = 0, m = 1
        var lastD: UInt8 = 1
        for i in 0..<nroots {
            var d = s[i]
            if l > 0 { for j in 1...l where j < c.count { d ^= mul(c[j], s[i - j]) } }
            if d == 0 { m += 1; continue }
            let coef = div(d, lastD)
            var t = c
            if t.count < b.count + m { t += [UInt8](repeating: 0, count: b.count + m - t.count) }
            for j in 0..<b.count { t[j + m] ^= mul(coef, b[j]) }
            if 2 * l <= i {
                b = c; l = i + 1 - l; lastD = d; m = 1
            } else {
                m += 1
            }
            c = t
        }
        while c.count > 1, c.last == 0 { c.removeLast() }
        guard l == c.count - 1, l <= nroots / 2 else { return nil }
        // Error evaluator Ω(x) = S(x)Λ(x) mod x^32.
        var omega = [UInt8](repeating: 0, count: nroots)
        for i in 0..<nroots { for j in 0...l where i - j >= 0 { omega[i] ^= mul(c[j], s[i - j]) } }
        func eval(_ p: [UInt8], _ x: UInt8) -> UInt8 {
            var y: UInt8 = 0
            for coef in p.reversed() { y = mul(y, x) ^ coef }
            return y
        }
        // Chien search over the positions in this (possibly shortened) block, then
        // Forney: Y = X^(1−fcr) Ω(X⁻¹) / Λ'(X⁻¹).
        var fixes: [(index: Int, value: UInt8)] = []
        for degree in 0..<n {
            let xInv = alpha(-prim * degree)
            guard eval(c, xInv) == 0 else { continue }
            var deriv: UInt8 = 0
            var j = 1
            while j <= l { deriv ^= mul(c[j], power(xInv, j - 1)); j += 2 }
            guard deriv != 0 else { return nil }
            let value = mul(alpha(prim * degree * (1 - fcr)), div(eval(omega, xInv), deriv))
            fixes.append((n - 1 - degree, value))
        }
        guard fixes.count == l else { return nil }
        var fixed = block
        for f in fixes { fixed[f.index] ^= f.value }
        guard syndromes(fixed).allSatisfy({ $0 == 0 }) else { return nil }
        block = fixed
        return fixes.count
    }
}

/// The packets of one SSDV picture (one callsign + image ID), rebuilt into a JPEG.
struct SSDVImageAssembly: Sendable {
    let callsign: String
    let imageID: UInt8
    let width: Int
    let height: Int
    let quality: Int
    let sampling: Int
    private(set) var packets: [Int: SSDVPacket] = [:]
    private(set) var eoiPacketID: Int?
    private(set) var repairedPackets = 0

    init(first p: SSDVPacket) {
        callsign = p.callsign; imageID = p.imageID
        width = p.width; height = p.height; quality = p.quality; sampling = p.sampling
        add(p)
    }

    /// True if `p` belongs to this picture (same source, ID and geometry).
    func accepts(_ p: SSDVPacket) -> Bool {
        p.callsign == callsign && p.imageID == imageID && p.width == width && p.height == height
            && p.quality == quality && p.sampling == sampling
    }

    /// Add a packet; false if it was already here.
    @discardableResult mutating func add(_ p: SSDVPacket) -> Bool {
        let id = Int(p.packetID)
        guard accepts(p), packets[id] == nil else { return false }
        packets[id] = p
        if p.eoi { eoiPacketID = id }
        if p.repairedBytes > 0 { repairedPackets += 1 }
        return true
    }

    var receivedCount: Int { packets.count }
    /// The picture's packet count, known once its last packet (EOI) is heard.
    var expectedCount: Int? { eoiPacketID.map { $0 + 1 } }
    var highestPacketID: Int { packets.keys.max() ?? 0 }
    var isComplete: Bool {
        guard let expected = expectedCount else { return false }
        return (0..<expected).allSatisfy { packets[$0] != nil }
    }

    /// Packet IDs not received, up to the last packet (or the highest heard so far).
    var missingRanges: [ClosedRange<Int>] {
        let upper = eoiPacketID ?? highestPacketID
        var out: [ClosedRange<Int>] = []
        var runStart: Int?
        for id in 0...upper {
            if packets[id] == nil {
                if runStart == nil { runStart = id }
            } else if let s = runStart {
                out.append(s...(id - 1)); runStart = nil
            }
        }
        if let s = runStart { out.append(s...upper) }
        return out
    }

    var mcuCount: Int {
        let s = SSDV.sampling(sampling)
        return (width / (8 * s.h)) * (height / (8 * s.v))
    }

    /// Decode every MCU that can be recovered from the packets received. Each packet
    /// that starts an MCU begins a run (absolute DC), carried on through the packets
    /// that follow it until the next run start, a missing packet, or bad data.
    func decodeMCUs() -> [[Int16]?] {
        let total = mcuCount
        let s = SSDV.sampling(sampling)
        let lumaBlocks = s.h * s.v, blocks = lumaBlocks + 2
        var out = [[Int16]?](repeating: nil, count: total)
        let starts = packets.keys.sorted().filter { packets[$0]!.hasMCUStart && packets[$0]!.mcuIndex < total }
        for (n, id) in starts.enumerated() {
            let p = packets[id]!
            var bytes = Array(p.payload[p.mcuOffset...])
            var limit = total
            var q = id + 1
            while let next = packets[q] {
                if next.hasMCUStart {
                    bytes += next.payload[..<next.mcuOffset]
                    limit = min(limit, next.mcuIndex)
                    break
                }
                bytes += next.payload
                q += 1
            }
            if n + 1 < starts.count { limit = min(limit, packets[starts[n + 1]]!.mcuIndex) }
            var reader = SSDVBitReader(bytes)
            var preds = [0, 0, 0]
            var m = p.mcuIndex
            while m < limit {
                var mcu = [Int16](repeating: 0, count: blocks * 64)
                do {
                    for b in 0..<blocks {
                        let comp = b < lumaBlocks ? 0 : b - lumaBlocks + 1
                        try SSDV.decodeBlock(&reader, dc: comp == 0 ? SSDV.dcLuma : SSDV.dcChroma,
                                             ac: comp == 0 ? SSDV.acLuma : SSDV.acChroma,
                                             pred: &preds[comp], into: &mcu, at: b * 64)
                    }
                } catch { break }
                out[m] = mcu
                m += 1
            }
        }
        return out
    }

    /// The picture so far as a JPEG (missing MCUs mid gray) and how many MCUs decoded.
    func render() -> (jpeg: [UInt8], decodedMCUs: Int, totalMCUs: Int) {
        let mcus = decodeMCUs()
        let jpeg = SSDV.jpeg(width: width, height: height, sampling: sampling, quality: quality, mcus: mcus)
        return (jpeg, mcus.reduce(0) { $0 + ($1 == nil ? 0 : 1) }, mcus.count)
    }
}

/// A picture being received (or finished), for the UI.
struct SSDVPicture: Identifiable {
    let id: UUID
    var callsign: String
    var imageID: UInt8
    var width: Int
    var height: Int
    var satellite: String
    var received = 0
    var expected: Int?
    var missing: [ClosedRange<Int>] = []
    var repaired = 0
    var decodedMCUs = 0
    var totalMCUs = 0
    var firstHeard: Date
    var lastHeard: Date
    var complete = false
    var jpeg: Data?
    var image: UIImage?
    /// The autosaved file under the SSTV images folder (nil until first saved).
    var savedFilename: String?

    var title: String { "\(callsign) #\(imageID)" }

    /// "12–15, 40, 52–60" (capped so a bad pass doesn't flood the card).
    var missingText: String {
        let parts = missing.prefix(6).map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)–\($0.upperBound)" }
        return parts.joined(separator: ", ") + (missing.count > 6 ? ", …" : "")
    }

    var missingCount: Int { missing.reduce(0) { $0 + $1.count } }

    var progressText: String {
        if let expected { return String(localized: "\(received) of \(expected) packets") }
        return received == 1 ? String(localized: "1 packet — end not heard yet") : String(localized: "\(received) packets — end not heard yet")
    }
}

/// Receives SSDV pictures from the packet engine's decoded frames (1200 AFSK and
/// 9600 G3RUH alike, or a KISS TNC): finds the SSDV packet in each frame, groups
/// packets by callsign and image ID, renders the picture as it builds, and
/// autosaves completed and partial pictures to the SSTV image gallery.
@MainActor
final class SSDVReceiver: ObservableObject {
    static let enabledKey = "orbitdeck.ssdv.enabled"
    static let autoArmKey = "orbitdeck.ssdv.autoArm"
    /// Pictures kept in memory (older ones stay in the gallery once saved).
    static let maxPictures = 20
    /// A packet for a callsign + image ID heard this long after the last one starts a
    /// new picture (image IDs wrap around after 256 pictures).
    static let newPictureGap: TimeInterval = 20 * 60
    /// A partial picture is saved this long after its last packet.
    static let partialSaveDelay: TimeInterval = 20

    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: SSDVReceiver.enabledKey) {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            if !enabled { saveAllPending() }
        }
    }
    /// Listen automatically while the selected satellite lists an SSDV transmitter.
    @Published var autoArm: Bool = UserDefaults.standard.object(forKey: SSDVReceiver.autoArmKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoArm, forKey: Self.autoArmKey) }
    }
    /// Newest first.
    @Published private(set) var pictures: [SSDVPicture] = []
    @Published private(set) var packetsHeard = 0
    @Published private(set) var packetsRepaired = 0
    @Published var errorText = ""

    private var assemblies: [UUID: SSDVImageAssembly] = [:]
    private var renderGeneration: [UUID: Int] = [:]
    private var saveTasks: [UUID: Task<Void, Never>] = [:]
    /// Pictures with packets not yet written to disk.
    private var unsaved: Set<UUID> = []
    /// Gallery entry of each saved picture.
    private var galleryEntries: [UUID: UUID] = [:]
    private weak var qso: QSOStore?
    private weak var store: OrbitStore?
    private let ioQueue = DispatchQueue(label: "org.orbitdeck.ssdv.io", qos: .utility)

    func attach(packet: PacketEngine, qso: QSOStore, store: OrbitStore) {
        self.qso = qso; self.store = store
        packet.addFrameObserver { [weak self] frame in self?.received(frame) }
    }

    /// True while frames are checked for SSDV packets.
    var isActive: Bool { enabled || (autoArm && Self.mentionsSSDV(store?.selectedSatellite)) }

    /// True if the satellite lists a transmitter carrying SSDV.
    static func mentionsSSDV(_ sat: SatelliteRecord?) -> Bool {
        sat?.transponders.contains { "\($0.mode) \($0.description)".uppercased().contains("SSDV") } ?? false
    }

    private func received(_ frame: AX25Frame) {
        guard isActive else { return }
        ingest(frame.info)
    }

    /// Feed one frame's info field. Returns true if it carried an SSDV packet.
    @discardableResult func ingest(_ info: [UInt8], at date: Date = Date()) -> Bool {
        guard let p = SSDV.packet(inFrame: info) else { return false }
        packetsHeard += 1
        if p.repairedBytes > 0 { packetsRepaired += 1 }
        let id: UUID
        if let existing = pictures.first(where: {
            assemblies[$0.id]?.accepts(p) == true && date.timeIntervalSince($0.lastHeard) < Self.newPictureGap
        }) {
            id = existing.id
            guard assemblies[id]?.add(p) == true else { return true }    // a repeat
        } else {
            id = UUID()
            assemblies[id] = SSDVImageAssembly(first: p)
            pictures.insert(SSDVPicture(id: id, callsign: p.callsign, imageID: p.imageID, width: p.width,
                                        height: p.height, satellite: store?.selectedSatellite?.name ?? "",
                                        firstHeard: date, lastHeard: date), at: 0)
            trim()
        }
        guard let asm = assemblies[id], let i = pictures.firstIndex(where: { $0.id == id }) else { return true }
        pictures[i].lastHeard = date
        pictures[i].received = asm.receivedCount
        pictures[i].expected = asm.expectedCount
        pictures[i].missing = asm.missingRanges
        pictures[i].repaired = asm.repairedPackets
        pictures[i].complete = asm.isComplete
        unsaved.insert(id)
        render(id, asm)
        return true
    }

    /// Forget the pictures held in memory (saved ones stay in the gallery).
    func clear() {
        saveAllPending()
        pictures.removeAll(); assemblies.removeAll(); renderGeneration.removeAll()
    }

    // MARK: Rendering

    private func render(_ id: UUID, _ asm: SSDVImageAssembly) {
        let generation = (renderGeneration[id] ?? 0) + 1
        renderGeneration[id] = generation
        Task.detached(priority: .userInitiated) { [weak self] in
            let r = asm.render()
            await self?.rendered(id, generation: generation, jpeg: Data(r.jpeg), decoded: r.decodedMCUs, total: r.totalMCUs)
        }
    }

    private func rendered(_ id: UUID, generation: Int, jpeg: Data, decoded: Int, total: Int) {
        guard renderGeneration[id] == generation, let i = pictures.firstIndex(where: { $0.id == id }) else { return }
        pictures[i].jpeg = jpeg
        pictures[i].image = UIImage(data: jpeg)
        pictures[i].decodedMCUs = decoded
        pictures[i].totalMCUs = total
        if pictures[i].complete {
            save(id)
        } else {
            scheduleSave(id)
        }
    }

    // MARK: Autosave

    private func scheduleSave(_ id: UUID) {
        saveTasks[id]?.cancel()
        saveTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.partialSaveDelay))
            guard !Task.isCancelled else { return }
            self?.save(id)
        }
    }

    private func saveAllPending() {
        for id in unsaved { save(id) }
    }

    /// Write the picture's JPEG (overwriting its earlier save) and list it in the
    /// gallery the first time. A write failure is reported and never stops receiving.
    private func save(_ id: UUID) {
        saveTasks[id]?.cancel(); saveTasks[id] = nil
        guard unsaved.contains(id), let qso, let i = pictures.firstIndex(where: { $0.id == id }),
              let jpeg = pictures[i].jpeg else { return }
        // The operator deleted it from the gallery: don't write it back.
        if let entry = galleryEntries[id], !qso.sstvImages.contains(where: { $0.id == entry }) {
            unsaved.remove(id); return
        }
        unsaved.remove(id)
        let pic = pictures[i]
        let filename = pic.savedFilename
            ?? "SSDV_\(pic.callsign)_\(pic.imageID)_\(Int(pic.firstHeard.timeIntervalSince1970)).jpg"
        pictures[i].savedFilename = filename
        let url = QSOStore.sstvDir.appendingPathComponent(filename)
        let entry = galleryEntries[id] == nil
            ? SSTVImageEntry(sat: pic.satellite, date: pic.firstHeard, mode: "SSDV \(pic.title)", filename: filename)
            : nil
        ioQueue.async { [weak self] in
            let failure: String?
            do { try jpeg.write(to: url, options: .atomic); failure = nil } catch { failure = error.localizedDescription }
            Task { @MainActor in
                guard let self else { return }
                if let failure {
                    self.errorText = String(localized: "Could not save SSDV picture: \(failure)")
                    self.unsaved.insert(id)            // try again with the next packet
                } else if let entry, self.galleryEntries[id] == nil {
                    self.qso?.addSSTVImage(entry)
                    self.galleryEntries[id] = entry.id
                }
            }
        }
    }

    private func trim() {
        while pictures.count > Self.maxPictures, let old = pictures.last {
            save(old.id)
            pictures.removeLast()
            assemblies[old.id] = nil; renderGeneration[old.id] = nil; unsaved.remove(old.id)
        }
    }
}

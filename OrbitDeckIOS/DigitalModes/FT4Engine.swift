import Foundation
import Combine
import UIKit
import Network
import Accelerate
import CoreML

// ===========================================================================
//  FT4Engine.swift — full-duplex FT4 over an AudioSource, using ft8_lib (MIT)
//
//  Linear-transponder FT4: decode the downlink while transmitting the uplink at
//  the same time (full duplex). RX audio is fed to ft8_lib's monitor/decoder on
//  UTC-aligned 7.5 s slots; TX is a continuous-phase 4-FSK synthesis of the
//  encoded tones played back through the same interface. PTT is keyed over CAT
//  when the radio supports it (RigController.acquirePTT); otherwise the operator uses
//  VOX or manual PTT, aided by the on-screen TX indicator.
//
//  FT4 is ~100% duty cycle — the UI warns operators to limit power out of respect
//  for others sharing the transponder.
// ===========================================================================

/// FT4 slot period (seconds). File-scope so the nonisolated slot handler can use it.
private let kFT4SlotSeconds = 7.5

/// How far before each slot boundary the TX "pre-arm" fires: it steps the CAT dial and
/// keys PTT in the dead-air tail of the previous slot (FT4's signal occupies only 5.04 s
/// of the 7.5 s slot, so retuning ~0.5 s early lands after the signal), so the burst can
/// start right at the boundary instead of after two serial CAT round-trips. This is also
/// the maximum key-up "dead carrier" before the burst — kept short out of transponder
/// courtesy while still covering typical BLE CAT latency.
private let kFT4PreArmLead = 0.5

/// How far into a slot a TX request for that slot's parity still starts transmitting in
/// the same slot (late start), rather than waiting for the next matching slot. The
/// elapsed part of the burst is skipped so the remaining symbols stay on the slot clock.
private let kFT4LateStartWindow = 2.0

enum FT4MsgKind: Sendable { case received, sent }

struct FT4DecodedMessage: Identifiable, Sendable {
    let id = UUID()
    let text: String
    let snr: Int          // estimated signal report (dB) — sent as our report to this station
    let freqHz: Double
    let atSlot: Int
    var kind: FT4MsgKind = .received
    /// WSJT-X-style time offset (s) relative to the nominal FT4 start, 0.5 s into the slot.
    var dt: Double = 0
    /// Found by "Decode again (deep)" rather than the live decoder.
    var deep = false
    /// Found after subtracting stronger decodes (second/third pass).
    var subtracted = false
    /// UTC start of the slot this decode came from.
    var slotDate: Date { Date(timeIntervalSince1970: Double(atSlot) * kFT4SlotSeconds) }

    init(text: String, snr: Int, freqHz: Double, atSlot: Int, kind: FT4MsgKind = .received,
         dt: Double = 0, deep: Bool = false, subtracted: Bool = false) {
        self.text = text; self.snr = snr; self.freqHz = freqHz; self.atSlot = atSlot
        self.kind = kind; self.dt = dt; self.deep = deep; self.subtracted = subtracted
    }

    init(_ d: FT4DSP.Decode, atSlot: Int, deep: Bool = false) {
        self.init(text: d.text, snr: d.snr, freqHz: d.freq, atSlot: atSlot, dt: d.dt, deep: deep, subtracted: d.pass > 1)
    }
}

/// A waterfall slot-boundary line: its row position (0 = top, 1 = bottom) and UTC time.
struct FT4WaterfallMark: Sendable, Equatable, Identifiable {
    var id: Int { slot }
    let slot: Int
    let position: Double
    var date: Date { Date(timeIntervalSince1970: Double(slot) * kFT4SlotSeconds) }
}

/// High-rate display state — level meters and a waterfall image — published on its own
/// object rather than the engine's, so a 10 Hz meter update re-renders only the small
/// views that show it (via `LiveMetersReader`) instead of a whole mode card.
@MainActor
final class LiveMeters: ObservableObject {
    @Published private(set) var level: Float = 0
    @Published private(set) var txLevel: Float = 0
    @Published var image: UIImage?
    @Published var marks: [FT4WaterfallMark] = []

    /// Fast attack, slow release (reads like a VU meter); settles to exactly 0 so an
    /// idle meter stops publishing.
    func decayLevel(peak: Float) { setLevel(max(peak, level * 0.75)) }
    func decayTX(peak: Float) { setTX(max(peak, txLevel * 0.75)) }
    func setLevel(_ v: Float) { let q = v < 0.002 ? 0 : v; if q != level { level = q } }
    func setTX(_ v: Float) { let q = v < 0.002 ? 0 : v; if q != txLevel { txLevel = q } }
    func setMarks(_ m: [FT4WaterfallMark]) { if m != marks { marks = m } }
}

@MainActor
final class FT4Engine: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var decodes: [FT4DecodedMessage] = []
    @Published private(set) var status = String(localized: "Idle")
    @Published private(set) var isTransmitting = false
    /// Live TX/RX levels (0…1).
    let meters = LiveMeters()
    /// The scrolling waterfall and its slot-boundary lines — a separate object so level
    /// ticks don't redraw the image and waterfall lines don't redraw the gain sliders.
    let spectrum = LiveMeters()
    @Published var errorText = ""

    // MARK: Settings (persisted under their own keys; missing keys fall back to defaults)

    /// TX watchdog: stop transmitting when nothing addressed to us has been decoded for
    /// `watchdogMinutes` while TX is enabled (CQ, auto-sequence or a repeated manual message).
    @Published var watchdogEnabled = FT4Settings.bool(FT4Settings.watchdogKey, default: true) {
        didSet { UserDefaults.standard.set(watchdogEnabled, forKey: FT4Settings.watchdogKey) }
    }
    @Published var watchdogMinutes = FT4Settings.int(FT4Settings.watchdogMinutesKey, default: 6, in: 2...15) {
        didSet { UserDefaults.standard.set(watchdogMinutes, forKey: FT4Settings.watchdogMinutesKey) }
    }
    /// Why the watchdog last halted TX (banner), or nil. Cleared when TX is re-enabled.
    @Published private(set) var watchdogTripped: String?
    /// Draw slot-boundary lines with UTC labels on the waterfall.
    @Published var waterfallSlotLines = FT4Settings.bool(FT4Settings.waterfallSlotLinesKey, default: true) {
        didSet { UserDefaults.standard.set(waterfallSlotLines, forKey: FT4Settings.waterfallSlotLinesKey); wfSlotLines = waterfallSlotLines }
    }
    /// Seconds of history the waterfall shows (12 / 24 / 48).
    @Published var waterfallSeconds = FT4Settings.int(FT4Settings.waterfallSecondsKey, default: 12, in: 12...48) {
        didSet {
            UserDefaults.standard.set(waterfallSeconds, forKey: FT4Settings.waterfallSecondsKey)
            wfTicksPerLine = FT4Engine.ticksPerLine(forSeconds: waterfallSeconds)
        }
    }
    /// Drop decodes whose |DT| exceeds 1.5 s (almost always false decodes).
    @Published var dtFilter = FT4Settings.bool(FT4Settings.dtFilterKey, default: true) {
        didSet { UserDefaults.standard.set(dtFilter, forKey: FT4Settings.dtFilterKey); dtFilterShared = dtFilter }
    }
    /// Subtract decoded signals and decode again to find weaker ones underneath.
    @Published var subtraction = FT4Settings.bool(FT4Settings.subtractionKey, default: true) {
        didSet { UserDefaults.standard.set(subtraction, forKey: FT4Settings.subtractionKey); subtractionShared = subtraction }
    }
    /// TX audio start delay (ms): after CAT PTT keys, wait this long before the burst's
    /// audio plays, for radios/amplifiers/sequencers that need time to switch to TX.
    /// 0 = start right away (the default). A satellite can override it (see
    /// `satelliteTxAudioDelayOverride`).
    @Published var txAudioDelayMs = FT4Settings.int(FT4Settings.txAudioDelayKey, default: 0, in: SatelliteTxDelayOverride.ft4Range) {
        didSet { UserDefaults.standard.set(txAudioDelayMs, forKey: FT4Settings.txAudioDelayKey) }
    }
    /// The selected satellite's TX audio delay override, if any (set up by the app).
    var satelliteTxAudioDelayOverride: (@MainActor () -> Int?)?
    /// The TX audio start delay in force: the satellite's override, else the global.
    var effectiveTxAudioDelayMs: Int {
        SatelliteTxDelayOverride.resolve(override: satelliteTxAudioDelayOverride?(), global: txAudioDelayMs,
                                         range: SatelliteTxDelayOverride.ft4Range)
    }

    /// A deep re-decode of the previous slot is running.
    @Published private(set) var deepDecoding = false
    /// A previous slot's audio is kept and can be decoded again.
    @Published private(set) var canDecodeDeep = false
    /// Tune carrier on the air (a steady tone at the TX audio frequency).
    @Published private(set) var isTuning = false
    /// What the decoder saw in the last slot (sync candidates, blocks), for Setup —
    /// distinguishes "no audio" from "signal but no sync" from "candidates but no decode".
    @Published private(set) var decoderDiagnostics = ""
    /// Courtesy warning when the radio's RF power setting reads high (never blocks TX).
    @Published private(set) var rfPowerWarning: String?

    // Audio levels (linear multipliers) applied to the shared source. Persisted so the
    // operator's setup survives relaunch.
    @Published var inputGain: Float = AudioGainStore.load("orbitdeck.ft4.inputGain") {
        didSet { source?.inputGain = inputGain; AudioGainStore.save("orbitdeck.ft4.inputGain", inputGain) }
    }
    @Published var outputGain: Float = AudioGainStore.load("orbitdeck.ft4.outputGain") {
        didSet { source?.outputGain = outputGain; AudioGainStore.save("orbitdeck.ft4.outputGain", outputGain) }
    }

    // Operator-set TX state. Any change re-checks for a late start in the current slot
    // (see `requestLateStart`) or swaps the message of a burst that just began.
    @Published var txEnabled = false {
        didSet {
            guard txEnabled != oldValue else { return }
            if txEnabled { resetWatchdog(); watchdogTripped = nil; checkRFPower() }
            requestLateStart()
        }
    }
    @Published var txOnEvenSlots = true { didSet { if txOnEvenSlots != oldValue { requestLateStart() } } }
    @Published var txMessage = "" {
        didSet {
            guard txMessage != oldValue else { return }
            // An operator edit of a manual (non-sequenced) message counts as activity.
            if !autoSequence { resetWatchdog() }
            requestLateStart()
        }
    }

    /// Wait-and-pounce: callsigns and/or grids (space- or comma-separated). When a CQ from
    /// a target call (or from a station in a target grid), or a message to me from a
    /// target call, is decoded while idle, the engine works it automatically. Persisted.
    @Published var pounceTargets = UserDefaults.standard.string(forKey: FT4Settings.pounceTargetsKey) ?? "" {
        didSet { UserDefaults.standard.set(pounceTargets, forKey: FT4Settings.pounceTargetsKey) }
    }
    /// Armed state is deliberately not persisted (the targets are): a session started
    /// later just to monitor must never transmit on its own.
    @Published var pounceEnabled = false {
        didSet { if pounceEnabled != oldValue { ODLog.shared.log("FT4 pounce \(pounceEnabled ? "armed" : "off")", category: "ft4") } }
    }
    /// Callsigns never auto-answered while calling CQ (a manual tap still works them).
    /// Persisted.
    @Published var cqBlockList: [String] = UserDefaults.standard.stringArray(forKey: FT4Settings.cqBlockListKey) ?? [] {
        didSet { UserDefaults.standard.set(cqBlockList, forKey: FT4Settings.cqBlockListKey) }
    }
    @Published var txAudioFreq = 1500.0
    /// Pre-compensate the transmitted audio for the uplink Doppler drift across the burst
    /// so the emitted RF stays steady in the transponder passband (others decode you at a
    /// fixed spot instead of a smear). ON by default: while FT4 runs, `holdDoppler` freezes
    /// the CAT dial for the whole slot, so the within-burst uplink drift MUST be removed in
    /// the audio domain — without this the burst drifts ~tens of Hz and others report smear.
    /// Requires `dopplerProvider` (a configured transponder). No-op when it's unavailable.
    @Published var audioDopplerTX = true
    /// De-Doppler the whole received slot in the audio domain before decoding, using the
    /// ephemeris downlink-Doppler drift (common to every signal on the transponder). ON by
    /// default: the slot-gated CAT loop holds the dial steady within each slot and only
    /// re-tunes at boundaries, so this removes the residual within-slot drift (no double
    /// correction). Requires `dopplerProvider`. No-op when it's unavailable.
    @Published var audioDopplerRX = true { didSet { rxDeDopplerEnabled = audioDopplerRX } }

    /// Supplies instantaneous downlink/uplink Doppler SHIFT (Hz) at a given time, from
    /// the ephemeris. Set by the view at start(); used for the readout and TX pre-comp.
    var dopplerProvider: (@Sendable (Date) -> (dl: Double, ul: Double)?)?
    /// The FM-only gate for the transponder now tracked (set by the card at start).
    var fmOnlyCheck: (() -> String?)?
    private var fmOnlyBlock: String? { fmOnlyCheck?() }
    /// True when the uplink is keyed in LSB (inverting linear transponders). In LSB the
    /// audio→RF mapping is inverted (RF = dial − audio), so the TX Doppler pre-comp slope
    /// must flip sign — otherwise it DOUBLES the drift on an inverting bird instead of
    /// canceling it. Set by the view from the transponder's inversion + downlink mode.
    var uplinkAudioInverted = false

    /// Opt-in PSKReporter uploader (nil = disabled). Set by the view at start() when the
    /// operator has enabled reporting and has a callsign + grid.
    var pskReporter: PSKReporter?
    /// Current absolute downlink RF base (Hz) — the Doppler-corrected downlink dial from
    /// CAT, or the transponder downlink center. A decode's reported frequency is this plus
    /// its audio offset. Called on the main actor. Returns 0 when unknown (then no spot).
    var rxBaseHzProvider: (() -> Double)?
    /// Automatic transponder calibration (opt-in). When set, each time we decode our OWN
    /// FT4 signal via full duplex the engine reports the measured downlink-frequency error
    /// (Hz) — the gap between where our signal landed and our TX audio frequency, which is
    /// the transponder's LO offset (downlink-referred). The view folds it into the
    /// per-satellite calibration. Nil = off. See `advanceCalibration`.
    var ownSignalCalibration: ((_ errHz: Double) -> Void)?

    // Nonisolated mirrors read from the slot queue (onSlotBoundary is nonisolated).
    private nonisolated(unsafe) var rxDeDopplerEnabled = false
    private nonisolated(unsafe) var dopplerProviderShared: (@Sendable (Date) -> (dl: Double, ul: Double)?)?
    private nonisolated(unsafe) let deDoppler = HilbertDeDoppler()

    /// Quietest spot in the passband (Hz), updated from the waterfall — for "clear TX".
    /// Not published: read only when "Clear spot" is tapped (a 10 Hz update would
    /// re-render the whole FT4 card).
    private(set) var suggestedTxFreq: Double = 1500

    // Auto-sequencing (WSJT-style): the engine advances the standard FT4 exchange
    // and logs on completion. Report we send (dB); the station we're working.
    @Published var autoSequence = false
    /// The exchange state (worked station, reports, logged flag) — a pure, unit-tested
    /// state machine; see `FT4Sequencer`.
    private var seq = FT4Sequencer()
    /// The station being worked ("" when idle).
    var workedCall: String { seq.workedCall }
    @Published private(set) var seqStatus = ""

    /// Called when an auto-sequenced QSO completes so the UI can log it with the
    /// current satellite/transponder context.
    var onQSOComplete: ((_ call: String, _ grid: String, _ rstSent: String, _ rstRcvd: String) -> Void)?

    private var myCallSeq = "" { didSet { seq.myCall = myCallSeq } }
    private var myGridSeq = ""
    /// When set, the sequence completes (stops auto-TX) once the current/queued
    /// transmission finishes — used to send a single final 73 and then stop.
    private var stopAfterThisTx = false

    /// Last time TX was (re)enabled or a message addressed to us was decoded (watchdog).
    private var watchdogActivity = Date()

    // Nonisolated mirrors of settings read on the slot/analysis queues.
    private nonisolated(unsafe) var wfSlotLines = true
    private nonisolated(unsafe) var wfTicksPerLine = 2
    private nonisolated(unsafe) var dtFilterShared = true
    private nonisolated(unsafe) var subtractionShared = true

    // The previous slot's audio (after RX de-Doppler), kept for "Decode again (deep)".
    private nonisolated let keptLock = NSLock()
    private nonisolated(unsafe) var keptSlot: (samples: [Float], rate: Double, slot: Int)?

    /// True when the connected radio can be keyed over CAT; false ⇒ VOX/manual.
    @Published private(set) var pttOverCAT = false

    private weak var rig: RigController?
    private weak var qso: QSOStore?
    private var source: AudioSource?
    private var satName = ""      // for FT4 activity-log entries

    private let slotQueue = DispatchQueue(label: "org.orbitdeck.ft4.slot")
    private nonisolated(unsafe) var slotTimer: DispatchSourceTimer?

    // TX pre-arm: fires `kFT4PreArmLead` before each boundary. For an upcoming TX slot it
    // steps the dial and keys PTT ahead of time (in the previous slot's dead-air tail) so
    // the boundary handler can start the burst immediately (dT ≈ 0) rather than after the
    // serial CAT round-trips. All arm state is main-actor-isolated (touched only from the
    // pre-arm hop and the boundary's main-actor Task).
    private nonisolated(unsafe) var preArmTimer: DispatchSourceTimer?
    private var preArmTask: Task<Void, Never>?
    private var armedLease: PTTLease? {     // PTT pre-keyed for the upcoming TX slot
        didSet { if armedLease != nil { sessionKeyed = true } }
    }
    private var armedSlotIndex = -1         // starting-slot index we've armed for
    private var armedKeyedAt: Date?         // when the pre-arm keyed (TX audio start delay)
    private var dialSteppedForSlot = -1     // guard against double-stepping the dial
    private var dialStepTask: Task<Void, Never>?   // the boundary's in-flight dial step

    // Late start / in-burst message switch (see `requestLateStart`).
    private var lateStartPending = false    // a re-check is already queued
    private var txSlotIndex = -1            // slot the current burst belongs to
    private var txOnAirMessage = ""         // message the current burst is sending

    // PTT safety. Every key is a lease from the rig's PTT authority; every path that ends
    // a session, a burst or an arm hands its lease back (`releaseLease`). `sessionGeneration`
    // is bumped by start() and stop(), so a pre-arm, boundary or late-start task that
    // resumes after an await into a different (or no) session gives its key back instead
    // of transmitting.
    private var sessionGeneration = 0
    private var txLease: PTTLease? {        // the burst's or Tune's key
        didSet { if txLease != nil { sessionKeyed = true } }
    }
    private var sessionKeyed = false        // FT4 keyed CAT PTT at some point this session
    private var burstID = 0                 // bumped per burst/tune, for its end timer

    // RX buffer for the current slot (filled on the audio thread).
    private nonisolated(unsafe) var rxBuffer: [Float] = []
    private nonisolated(unsafe) var sampleRate: Double = 48_000
    private nonisolated(unsafe) let lock = NSLock()

    // TX playback buffer.
    private nonisolated(unsafe) var txBuffer: [Float] = []
    private nonisolated(unsafe) var txIndex = 0
    private nonisolated(unsafe) let txLock = NSLock()

    // Spectrum waterfall + RX level (computed on `analysisQueue`).
    private let analysisQueue = DispatchQueue(label: "org.orbitdeck.ft4.spec")
    private nonisolated(unsafe) var analysisTimer: DispatchSourceTimer?
    private nonisolated(unsafe) let specLock = NSLock()
    /// The latest `specCapacity` input samples as a ring (audio thread writes, the
    /// analysis tick copies it out in time order) — no per-buffer memmove of the window.
    private nonisolated let specCapacity = 8192
    private nonisolated(unsafe) var specRing = [Float](repeating: 0, count: 8192)
    private nonisolated(unsafe) var specWrite = 0          // next write index
    private nonisolated(unsafe) var specFilled = 0         // valid samples (≤ capacity)
    private nonisolated(unsafe) var specScratch: [Float] = []   // analysisQueue only
    private nonisolated(unsafe) var rxPeak: Float = 0
    private nonisolated(unsafe) let analyzer = SpectrumAnalyzer(n: 4096)
    // Waterfall pixels (newest row last), colored once when each row arrives, so a refresh
    // is a single copy into the image. Each row remembers the slot it started in for the
    // boundary lines.
    private nonisolated(unsafe) var waterBytes: [UInt8] = []
    private nonisolated(unsafe) var waterWidth = 0
    private nonisolated(unsafe) var waterRowSlots: [Int] = []
    private nonisolated(unsafe) var waterFloor: Float = 0          // tracked noise floor (dB)
    private nonisolated(unsafe) var wfAccum: [Float] = []          // linear power, current line
    private nonisolated(unsafe) var wfAccumFrames = 0
    private nonisolated(unsafe) var wfTicks = 0
    private nonisolated let waterHeight = 120

    /// Analysis ticks (0.1 s each) per waterfall line for a visible history in seconds.
    nonisolated static func ticksPerLine(forSeconds s: Int) -> Int { s <= 12 ? 1 : (s <= 24 ? 2 : 4) }

    func attach(rig: RigController, qso: QSOStore) {
        self.rig = rig; self.qso = qso
        // The PTT authority took a key away (max key time, CAT disconnect or link drop,
        // Stop all): stop the audio so a VOX radio can't carry on, and clear the TX state.
        for owner in [PTTOwner.ft4, .tune] {
            rig.onPTTForcedRelease(owner) { [weak self] lease, reason in self?.pttForciblyReleased(lease, reason: reason) }
        }
    }

    /// Whether a task that captured `generation` still belongs to the running session.
    private func sessionIsCurrent(_ generation: Int) -> Bool { generation == sessionGeneration && isRunning }

    /// Hand a PTT lease back (unkey, or cancel a key still in flight). Nil or stale leases
    /// are ignored, so every early return can call this.
    private func releaseLease(_ lease: PTTLease?) {
        guard let lease else { return }
        rig?.releasePTT(lease)
    }

    private func pttForciblyReleased(_ lease: PTTLease, reason: String) {
        if armedLease == lease { armedLease = nil }
        guard txLease == lease else { return }
        txLease = nil
        source?.stopPlayback()
        burstID += 1        // the burst's end timer must not touch the next one
        isTransmitting = false
        isTuning = false
        errorText = String(localized: "Transmit stopped: \(reason).")
        status = isRunning ? String(localized: "Listening…") : String(localized: "Idle")
    }

    /// Whether FT4 must not start on this transponder: FM-only (not linear, FM downlink).
    /// Linear transponders — AO-7 included — are never gated. nil = allowed.
    nonisolated static func fmOnlyReason(_ tp: TransponderRecord?) -> String? {
        guard let tp, !tp.isLinear, RigMode.downlink(for: tp).isFM else { return nil }
        return String(localized: "FT4 isn't used on FM transponders — an FM repeater carries one signal at a time and FT4's continuous duty would block everyone else. Pick a linear (SSB) transponder.")
    }

    // MARK: Lifecycle

    func start(source: AudioSource, myCall: String, myGrid: String, satellite: String = "") {
        guard !isRunning else { return }
        // Only one input capture at a time (FT4/SSTV/recording each open their own engine).
        guard AudioActivity.claimCapture("FT4") else {
            errorText = String(localized: "Audio is in use by \(AudioActivity.captureHolder ?? String(localized: "another feature")). Stop it first.")
            return
        }
        errorText = ""; decodes.removeAll(); decoderDiagnostics = ""
        self.source = source
        self.satName = satellite
        rxDeDopplerEnabled = audioDopplerRX
        dopplerProviderShared = dopplerProvider
        wfSlotLines = waterfallSlotLines
        wfTicksPerLine = FT4Engine.ticksPerLine(forSeconds: waterfallSeconds)
        dtFilterShared = dtFilter
        subtractionShared = subtraction
        keptLock.withLock { keptSlot = nil }
        canDecodeDeep = false; deepDecoding = false
        rfPowerWarning = nil; watchdogTripped = nil
        lock.lock(); rxBuffer.removeAll(keepingCapacity: true); lock.unlock()
        myCallSeq = myCall.uppercased()
        // Only a valid locator goes on the air; anything else counts as missing.
        let grid4 = String(myGrid.prefix(4)).uppercased()
        myGridSeq = FT4Engine.isGrid(grid4) ? grid4 : ""
        endSequence()
        if txMessage.isEmpty, !myCallSeq.isEmpty {
            txMessage = myGridSeq.isEmpty ? "CQ \(myCallSeq)" : "CQ \(myCallSeq) \(myGridSeq)"
        }
        // Hashed-callsign memory: our own call plus recent log calls resolve `<...>`.
        FT4CallsignHashes.shared.preload(myCall: myCallSeq, logCalls: (qso?.qsos ?? []).prefix(200).map(\.call))
        pttOverCAT = rig?.pttSupported ?? false
        source.inputGain = inputGain
        source.outputGain = outputGain
        source.onError = { [weak self] m in self?.errorText = m }
        do {
            try source.start(onFrames: { [weak self] frames in
                guard let self else { return }
                self.lock.lock(); self.rxBuffer.append(contentsOf: frames); self.lock.unlock()
                self.ingestAnalysis(frames)
            })
        } catch {
            errorText = error.localizedDescription; self.source = nil
            AudioActivity.releaseCapture("FT4")
            return
        }
        // Read the sample rate AFTER start(): the shared-hub AudioSubscription only learns
        // the real capture rate once it attaches (it defaults to 48 kHz beforehand). Reading
        // it too early pinned network audio (16 kHz) at 48 kHz — which pushed the per-slot
        // "have audio" threshold above a full 16 kHz slot ("No RX audio this slot") and fed
        // the decoder the wrong rate. USB is genuinely 48 kHz, so only network audio broke.
        self.sampleRate = source.sampleRate
        isRunning = true; status = String(localized: "Listening…")
        AudioActivity.begin()
        // Slot-gate CAT Doppler while FT4 runs: hold the continuous loop and step the
        // dial once per slot boundary, so the radio never retunes mid-slot (which would
        // break the coherent decode). The within-slot drift is smooth and is removed in
        // the audio domain when RX de-Doppler is on.
        if let rig, rig.connected, rig.config.tuning.trackDoppler {
            rig.holdDoppler = true
            Task { await rig.stepDopplerNow() }
        }
        // Fresh waterfall state (safe: the analysis timer isn't running yet).
        waterBytes.removeAll(keepingCapacity: true); waterRowSlots.removeAll(keepingCapacity: true); waterWidth = 0
        waterFloor = 0; wfAccum = []; wfAccumFrames = 0; wfTicks = 0
        spectrum.setMarks([])
        // A new session: tasks from an earlier one see the new generation and stand down.
        // (Nothing should be held here — stop() released it — but never drop a key silently.)
        sessionGeneration += 1
        releaseLease(armedLease); releaseLease(txLease)
        preArmTask = nil; armedLease = nil; txLease = nil; armedSlotIndex = -1; dialSteppedForSlot = -1
        sessionKeyed = false
        scheduleSlotTimer()
        schedulePreArmTimer()
        scheduleAnalysisTimer()
        checkRFPower()
    }

    func stop() {
        guard isRunning else { return }
        sessionGeneration += 1
        isTuning = false
        slotTimer?.cancel(); slotTimer = nil
        preArmTimer?.cancel(); preArmTimer = nil
        preArmTask?.cancel(); preArmTask = nil
        analysisTimer?.cancel(); analysisTimer = nil
        source?.stopPlayback()
        source?.stop()
        source = nil
        pskReporter?.stop(); pskReporter = nil
        // Resume continuous CAT Doppler tracking (undo the FT4 slot-gating).
        if let rig, rig.holdDoppler {
            rig.holdDoppler = false
            Task { await rig.stepDopplerNow() }
        }
        // Unkey: FT4's leases (a pre-arm or burst key still in flight too) and, when nobody
        // else holds the transmitter, a plain PTT-off if this session ever keyed (or a key
        // frame is still unanswered) — not otherwise, so a hand-mic or foot-switch
        // transmission isn't cut by stopping FT4.
        releaseLease(armedLease); releaseLease(txLease)
        rig?.releasePTT(owners: [.ft4, .tune], unkeyIfIdle: sessionKeyed)
        armedLease = nil; txLease = nil; burstID += 1
        armedSlotIndex = -1; dialSteppedForSlot = -1
        dialStepTask = nil; txSlotIndex = -1; txOnAirMessage = ""
        isTransmitting = false
        isRunning = false
        AudioActivity.end()
        AudioActivity.releaseCapture("FT4")
        specLock.lock(); specWrite = 0; specFilled = 0; rxPeak = 0; specLock.unlock()
        meters.setLevel(0); meters.setTX(0)
        keptLock.withLock { keptSlot = nil }
        canDecodeDeep = false
        qso?.flushFT4Traffic()          // write the session's activity log now (it's coalesced)
        status = String(localized: "Idle")
    }

    // MARK: Slot timing (UTC-aligned)

    private nonisolated func scheduleSlotTimer() {
        let period = kFT4SlotSeconds
        let now = Date().timeIntervalSince1970
        let delay = (floor(now / period) + 1) * period - now
        let t = DispatchSource.makeTimerSource(queue: slotQueue)
        t.schedule(deadline: .now() + delay, repeating: period)
        t.setEventHandler { [weak self] in self?.onSlotBoundary() }
        t.resume()
        slotTimer = t
    }

    /// Fires `kFT4PreArmLead` before each slot boundary so an upcoming TX slot can key up
    /// early (see `preArmUpcomingSlot`).
    private nonisolated func schedulePreArmTimer() {
        let period = kFT4SlotSeconds
        let now = Date().timeIntervalSince1970
        var delay = (floor(now / period) + 1) * period - kFT4PreArmLead - now
        while delay < 0 { delay += period }
        let t = DispatchSource.makeTimerSource(queue: slotQueue)
        t.schedule(deadline: .now() + delay, repeating: period)
        // Dispatch through the main queue so the timer's sendable handler does not
        // transfer the main-actor engine into an unstructured task.
        t.setEventHandler { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.preArmUpcomingSlot()
            }
        }
        t.resume()
        preArmTimer = t
    }

    /// If the slot starting at the next boundary is ours to transmit, step the CAT dial and
    /// key PTT now — during the dead-air tail of the current slot — so the burst can start
    /// at the boundary with the RF already up and settled (dT ≈ 0). Only meaningful with a
    /// slot-gated CAT radio (`holdDoppler`); without one the boundary path is already fast.
    /// The boundary handler awaits `preArmTask` before transmitting, so no retune is ever in
    /// flight while a burst is on the air.
    private func preArmUpcomingSlot() {
        guard isRunning, !isTransmitting, let rig, rig.connected, rig.holdDoppler else { return }
        guard txEnabled, !txMessage.isEmpty, !watchdogExpired else { return }
        let period = kFT4SlotSeconds
        let upcoming = Int((Date().timeIntervalSince1970 / period).rounded(.down)) + 1
        guard (upcoming % 2 == 0) == txOnEvenSlots else { return }   // our TX slot?
        guard armedSlotIndex != upcoming else { return }             // already armed
        armedSlotIndex = upcoming
        let keyPTT = pttOverCAT
        let generation = sessionGeneration
        preArmTask = Task { @MainActor in
            if self.dialSteppedForSlot != upcoming {
                await rig.stepDopplerNow()
                guard self.sessionIsCurrent(generation) else { return }
                self.dialSteppedForSlot = upcoming
            }
            guard keyPTT, !Task.isCancelled, self.sessionIsCurrent(generation) else { return }
            // Refused (e.g. a receive-only transponder): not armed, so the boundary path
            // tries again and aborts the burst with the reason.
            let lease = rig.confirmedPTT(await rig.acquirePTT(.ft4))
            // Stopped, restarted, canceled by Tune or re-armed while the key was in flight:
            // give it back rather than leave the radio keyed.
            guard self.sessionIsCurrent(generation), !Task.isCancelled, self.armedSlotIndex == upcoming,
                  !self.isTransmitting, self.armedLease == nil else {
                self.releaseLease(lease)
                return
            }
            self.armedLease = lease
            self.armedKeyedAt = Date()
        }
    }

    // MARK: Spectrum + level metering

    /// Accumulate the running spectrum window and RX peak (on the audio thread).
    private nonisolated func ingestAnalysis(_ frames: [Float]) {
        guard !frames.isEmpty else { return }
        var peak: Float = 0
        vDSP_maxmgv(frames, 1, &peak, vDSP_Length(frames.count))
        let cap = specCapacity
        specLock.lock()
        frames.withUnsafeBufferPointer { src in
            specRing.withUnsafeMutableBufferPointer { ring in
                // Only the newest `cap` samples of a (rare) oversized buffer matter.
                var from = max(0, src.count - cap)
                while from < src.count {
                    let n = min(src.count - from, cap - specWrite)
                    (ring.baseAddress! + specWrite).update(from: src.baseAddress! + from, count: n)
                    specWrite = (specWrite + n) % cap
                    from += n
                }
            }
        }
        specFilled = min(cap, specFilled + frames.count)
        if peak > rxPeak { rxPeak = peak }
        specLock.unlock()
    }

    /// Copy the ring's valid samples, oldest first, into `specScratch` (analysisQueue).
    private nonisolated func snapshotSpectrumWindow() -> Float {
        let cap = specCapacity
        if specScratch.capacity < cap { specScratch.reserveCapacity(cap) }
        specLock.lock()
        let filled = specFilled, w = specWrite
        let peak = rxPeak; rxPeak = 0
        specScratch.removeAll(keepingCapacity: true)
        if filled == cap {
            specScratch.append(contentsOf: specRing[w...])
            specScratch.append(contentsOf: specRing[..<w])
        } else {
            let start = (w - filled + cap) % cap
            if start + filled <= cap {
                specScratch.append(contentsOf: specRing[start..<(start + filled)])
            } else {
                specScratch.append(contentsOf: specRing[start...])
                specScratch.append(contentsOf: specRing[..<w])
            }
        }
        specLock.unlock()
        return peak
    }

    private nonisolated func scheduleAnalysisTimer() {
        let t = DispatchSource.makeTimerSource(queue: analysisQueue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.analyze() }
        t.resume()
        analysisTimer = t
    }

    /// Compute spectrum frames + RX peak (on `analysisQueue`, every 0.1 s) and publish a
    /// new waterfall line every `wfTicksPerLine` ticks. Each line averages 2–4 overlapping
    /// FFT frames (in linear power): two per tick at the fastest speed, one per tick at the
    /// slower ones — smoother lines without extra work.
    private nonisolated func analyze() {
        let peak = snapshotSpectrumWindow()
        let txPeakNow = txLock.withLock { () -> Float in let v = txPeak; txPeak = 0; return v }
        let rate = sampleRate
        let ticksPerLine = max(1, wfTicksPerLine)

        var image: UIImage?
        var marks: [FT4WaterfallMark]?
        var clearHz: Double?
        let n = analyzer.n
        let count = specScratch.count
        if count >= n {
            let binHz = rate / Double(n)
            let frames = (ticksPerLine == 1 && count >= n + n / 2) ? 2 : 1
            for f in 0..<frames {
                // Frame 0 is the newest `n` samples; frame 1 ends half a frame earlier.
                let end = f == 0 ? count : count - n / 2
                let maxBin = max(1, min(n / 2, Int(3000.0 / binHz)))
                if wfAccum.count != maxBin { wfAccum = [Float](repeating: 0, count: maxBin); wfAccumFrames = 0 }
                let ok = specScratch.withUnsafeBufferPointer { src in
                    wfAccum.withUnsafeMutableBufferPointer { acc in
                        analyzer.accumulatePower(src.baseAddress! + (end - n), into: acc.baseAddress!, bins: maxBin)
                    }
                }
                if ok { wfAccumFrames += 1 }
            }
            wfTicks += 1
            if wfTicks >= ticksPerLine, wfAccumFrames > 0 {
                // Mean linear power → dB (floored at -120 dB), vectorized.
                let m = wfAccum.count
                var row = [Float](repeating: 0, count: m)
                var inv = 1 / Float(wfAccumFrames)
                var lowest: Float = 1e-12
                vDSP_vsmul(wfAccum, 1, &inv, &row, 1, vDSP_Length(m))
                vDSP_vthr(row, 1, &lowest, &row, 1, vDSP_Length(m))
                var cnt = Int32(m)
                vvlog10f(&row, row, &cnt)
                var ten: Float = 10
                vDSP_vsmul(row, 1, &ten, &row, 1, vDSP_Length(m))
                vDSP_vclr(&wfAccum, 1, vDSP_Length(m))
                wfAccumFrames = 0; wfTicks = 0
                let slot = Int((Date().timeIntervalSince1970 / kFT4SlotSeconds).rounded(.down))
                let out = appendWaterfall(row, slot: slot)
                image = out.image; marks = out.marks
                clearHz = quietestFreq(row, binHz: binHz)
            }
        }
        Task { @MainActor in
            self.meters.decayLevel(peak: peak)
            // Live TX meter so the operator can confirm audio is going out (burst or tune)
            // even without monitoring the rig; settles to 0 (no publish) when idle.
            if self.isTransmitting { self.meters.decayTX(peak: txPeakNow) } else { self.meters.setTX(0) }
            if let image { self.spectrum.image = image }
            if let marks { self.spectrum.setMarks(marks) }
            if let clearHz { self.suggestedTxFreq = clearHz }
        }
    }

    /// The center of the quietest ~150 Hz spot in the 500–2500 Hz FT4 sub-band — a good
    /// place to drop your TX so you don't sit on another signal.
    private nonisolated func quietestFreq(_ db: [Float], binHz: Double) -> Double? {
        let lo = max(1, Int(500 / binHz)), hi = min(db.count - 1, Int(2500 / binHz))
        guard hi > lo else { return nil }
        let win = max(1, Int(75 / binHz))               // ±75 Hz window
        var bestC = lo, bestSum = Float.greatestFiniteMagnitude
        var c = lo + win
        while c <= hi - win {
            var s: Float = 0; for k in (c - win)...(c + win) { s += db[k] }
            if s < bestSum { bestSum = s; bestC = c }
            c += win                                     // step by the window for speed
        }
        return Double(bestC) * binHz
    }

    /// Color a new magnitude row, push it, and render the scrolling waterfall (newest at
    /// the bottom). Rows are colored once against the noise floor at the time they arrive,
    /// so a refresh is just a byte copy.
    private nonisolated func appendWaterfall(_ row: [Float], slot: Int) -> (image: UIImage?, marks: [FT4WaterfallMark]) {
        let w = row.count
        guard w > 0 else { return (nil, []) }
        // Noise floor = a low percentile of the current line (signals occupy a minority of
        // bins). It moves 35% of the way to each new estimate, at most 6 dB per line, so a
        // gain change or band opening settles within a second or two without one loud line
        // yanking the palette.
        var sortedRow = row
        vDSP.sort(&sortedRow, sortOrder: .ascending)
        let floorNow = sortedRow[min(sortedRow.count - 1, max(0, Int(Float(sortedRow.count) * 0.4)))]
        if waterFloor == 0 { waterFloor = floorNow }
        else { waterFloor += max(-6, min(6, (floorNow - waterFloor) * 0.35)) }
        let lo = waterFloor
        let range: Float = 55   // dB from noise floor to white; only strong signals go red
        // A width change (sample rate switch) invalidates the old rows.
        if waterWidth != w { waterBytes.removeAll(keepingCapacity: true); waterRowSlots.removeAll(); waterWidth = w }
        let boundary = wfSlotLines && waterRowSlots.last.map { $0 != slot } == true
        // Drop the oldest row first (one memmove of the pixel buffer), then append the new one.
        let rowBytes = w * 4
        if waterRowSlots.count >= waterHeight {
            let drop = waterRowSlots.count - waterHeight + 1
            waterBytes.removeFirst(drop * rowBytes)
            waterRowSlots.removeFirst(drop)
        }
        let base = waterBytes.count
        waterBytes.append(contentsOf: repeatElement(255, count: rowBytes))
        waterBytes.withUnsafeMutableBufferPointer { px in
            for x in 0..<w {
                var c = Heatmap.color((row[x] - lo) / range)
                if boundary {
                    // Slot-start line: blend toward light gray so it reads without hiding signals.
                    c = (UInt8((Int(c.r) + 200) / 2), UInt8((Int(c.g) + 200) / 2), UInt8((Int(c.b) + 200) / 2))
                }
                let o = base + x * 4
                px[o] = c.r; px[o + 1] = c.g; px[o + 2] = c.b
            }
        }
        waterRowSlots.append(slot)
        let h = waterRowSlots.count
        var marks: [FT4WaterfallMark] = []
        if wfSlotLines {
            for i in 1..<max(1, h) where waterRowSlots[i] != waterRowSlots[i - 1] {
                marks.append(FT4WaterfallMark(slot: waterRowSlots[i], position: Double(i) / Double(h)))
            }
        }
        return (Self.imageFromRGBA(waterBytes, width: w, height: h), marks)
    }

    /// An opaque RGBA image over a copy of `bytes` (alpha ignored). Built straight from a
    /// data provider: no bitmap context to allocate and draw into.
    nonisolated static func imageFromRGBA(_ bytes: [UInt8], width: Int, height: Int) -> UIImage? {
        guard width > 0, height > 0, bytes.count == width * height * 4 else { return nil }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                               bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false,
                               intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// Runs on `slotQueue` at each 7.5 s boundary: decode the slot that just ended,
    /// then start a TX if it's our turn.
    private nonisolated func onSlotBoundary() {
        // Grab and reset the just-ended slot's audio.
        lock.lock(); var slot = rxBuffer; rxBuffer.removeAll(keepingCapacity: true); let rate = sampleRate; lock.unlock()

        let endedSlotIndex = Int((Date().timeIntervalSince1970 / kFT4SlotSeconds).rounded()) - 1

        // EXPERIMENTAL RX de-Doppler: flatten the downlink Doppler drift across this slot
        // (common to all signals on the transponder) before decoding. Sample the ephemeris
        // downlink shift at the slot's start and end for a linear drift rate; a smooth
        // audio de-chirp counters it. Gated off by default; needs on-air validation.
        if rxDeDopplerEnabled, slot.count > Int(rate * 3.0), let provider = dopplerProviderShared {
            let slotStart = Date(timeIntervalSince1970: Double(endedSlotIndex) * kFT4SlotSeconds)
            if let d0 = provider(slotStart), let d1 = provider(slotStart.addingTimeInterval(kFT4SlotSeconds)) {
                let slope = (d1.dl - d0.dl) / kFT4SlotSeconds     // Hz/s of downlink drift
                slot = deDoppler.removeLinearDrift(slot, rate: rate, slopeHzPerSec: slope)
            }
        }

        let haveAudio = slot.count > Int(rate * 3.0)
        let doSubtract = subtractionShared
        var seen = Set<UInt16>()
        // Pass 1 only here: the TX decision below must not wait for the subtraction passes.
        let result = haveAudio
            ? FT4DSP.decode(slot, rate: rate, options: FT4DSP.Options(), hashIF: FT4CallsignHashes.cInterface, seen: &seen)
            : FT4DSP.Result()
        let found = filterDT(result.decodes)
        let startingSlot = endedSlotIndex + 1
        if haveAudio {
            keptLock.withLock { keptSlot = (slot, rate, endedSlotIndex) }
        }

        let first = Task { @MainActor in
            if haveAudio, !self.canDecodeDeep { self.canDecodeDeep = true }
            let generation = self.sessionGeneration
            // Ensure any pre-arm (dial step + PTT) for this starting slot has settled, so a
            // retune is never in flight once the burst goes on the air.
            await self.preArmTask?.value
            // Slot-gated CAT Doppler: step the dial once now, at the boundary between the
            // slot that just ended and the one starting — the only moment we retune, so the
            // radio holds one frequency through each RX/TX slot. Skip it if the pre-arm
            // already stepped for this slot (a TX slot arms in the previous slot's tail).
            if self.sessionIsCurrent(generation), let rig = self.rig, rig.holdDoppler, self.dialSteppedForSlot != startingSlot {
                self.dialSteppedForSlot = startingSlot
                // Kept as a task so a late start in this slot can wait for it to land.
                let step = Task { @MainActor in await rig.stepDopplerNow() }
                self.dialStepTask = step
                await step.value
            }

            self.handleDecodes(found, endedSlot: endedSlotIndex)
            // Always report what the decoder saw this slot — distinguishes "no audio"
            // from "signal but no sync candidates" from "candidates but no decode".
            // The candidate/block counts are diagnostics, shown in Setup rather than the headline.
            if !self.isTransmitting {
                let s = haveAudio ? String(localized: "\(found.count) decoded") : String(localized: "No RX audio this slot")
                if self.status != s { self.status = s }
            }
            let diag = haveAudio ? String(localized: "Last slot: \(found.count) decoded from \(result.candidates) sync candidates (\(result.blocks) blocks)")
                                 : String(localized: "Last slot: no RX audio")
            if self.decoderDiagnostics != diag { self.decoderDiagnostics = diag }

            // Stopped or restarted while this boundary was being handled: no TX decision.
            // (stop() released any pre-armed key; a lease seen here is released anyway.)
            guard self.sessionIsCurrent(generation) else { return }

            // TX watchdog: halt before deciding on this slot's transmission.
            self.enforceWatchdog()

            let armed = self.armedLease
            self.armedLease = nil
            let wantTx = self.txEnabled && !self.txMessage.isEmpty
                && ((startingSlot % 2 == 0) == self.txOnEvenSlots)
            if wantTx {
                self.beginTransmit(slot: startingSlot, preArmed: armed)
            } else {
                // Pre-armed PTT but this slot won't transmit after all — release it.
                self.releaseLease(armed)
            }
        }

        // Signal subtraction (optional): subtract every decode and decode the residual for
        // weaker stations underneath (second pass, and a third when the second finds more).
        // Runs after the TX decision was handed off; anything new is merged once the first
        // hop finishes (a reply to us found here can still switch the burst inside the
        // late-start window).
        guard haveAudio, doSubtract, !result.decodes.isEmpty else { return }
        var opts = FT4DSP.Options()
        opts.subtractPasses = 2
        let extra = filterDT(FT4DSP.decodeAfterSubtracting(slot, rate: rate, prior: result.decodes, options: opts,
                                                            hashIF: FT4CallsignHashes.cInterface, seen: &seen))
        guard !extra.isEmpty else { return }
        Task { @MainActor in
            await first.value
            self.handleDecodes(extra, endedSlot: endedSlotIndex)
            if !self.isTransmitting {
                self.status = String(localized: "\(found.count + extra.count) decoded (\(extra.count) after subtraction)")
            }
            self.decoderDiagnostics = String(localized: "Last slot: \(found.count + extra.count) decoded (\(extra.count) after subtraction) from \(result.candidates) sync candidates (\(result.blocks) blocks)")
        }
    }

    /// Drop decodes with an implausible time offset (|DT| > 1.5 s), when enabled.
    private nonisolated func filterDT(_ d: [FT4DSP.Decode]) -> [FT4DSP.Decode] {
        dtFilterShared ? d.filter { abs($0.dt) <= 1.5 } : d
    }

    /// Show, log, report and act on one batch of decodes from `endedSlot`.
    private func handleDecodes(_ found: [FT4DSP.Decode], endedSlot endedSlotIndex: Int) {
        // One mutation (one publish) for the whole batch, trimmed before it's assigned.
        if !found.isEmpty {
            var list = decodes
            list.append(contentsOf: found.map { FT4DecodedMessage($0, atSlot: endedSlotIndex) })
            if list.count > 100 { list.removeFirst(list.count - 100) }
            decodes = list
        }
        advanceCalibration(found)
        guard !found.isEmpty else { return }
        // Anything addressed to us from another station feeds the TX watchdog.
        let callers = found.filter { isToMe($0.text) && !isFromMe($0.text) }
        if !callers.isEmpty { resetWatchdog() }
        callAlertIfNeeded(callers, endedSlot: endedSlotIndex)
        // Persist the full activity log (reviewable later on the Log screen).
        let when = Date(timeIntervalSince1970: Double(endedSlotIndex) * kFT4SlotSeconds)
        qso?.addFT4Traffic(found.map {
            FT4TrafficEntry(date: when, sat: satName, text: $0.text, snr: $0.snr, freqHz: Int($0.freq), sent: false)
        })
        // Opt-in PSKReporter spots: report each received station at its absolute
        // downlink RF (downlink dial + audio offset). Skips our own signal and
        // decodes with no known RF base.
        if let psk = pskReporter {
            let base = rxBaseHzProvider?() ?? 0
            if base > 0 {
                for f in found {
                    guard let fields = FT4Engine.parse(f.text) else { continue }
                    let sender = fields.de
                    guard !sender.isEmpty, sender != myCallSeq else { continue }
                    let grid = FT4Engine.isGrid(fields.extra) ? fields.extra : ""
                    psk.enqueue(PSKSpot(call: sender, grid: grid,
                                        freqHz: Int64((base + f.freq).rounded()),
                                        snr: f.snr, mode: "FT4", when: when))
                }
                psk.flush()
            }
        }
        // Pounce (if armed and idle) engages a target first; then the auto-sequencer
        // updates txMessage/txEnabled before the TX decision.
        pounceIfMatched(found, endedSlot: endedSlotIndex)
        if autoSequence { advance(found, endedSlot: endedSlotIndex) }
    }

    // MARK: TX watchdog

    private func resetWatchdog() { watchdogActivity = Date() }

    /// TX is enabled and nothing addressed to us arrived within the watchdog time.
    private var watchdogExpired: Bool {
        watchdogEnabled && txEnabled && Date().timeIntervalSince(watchdogActivity) > Double(watchdogMinutes) * 60
    }

    /// Halt TX when the watchdog has expired: disable TX, unkey, log, and raise the banner.
    private func enforceWatchdog() {
        guard watchdogExpired else { return }
        let mins = watchdogMinutes
        txEnabled = false
        stopAfterThisTx = false
        if isTransmitting { Task { await self.endTransmit() } }
        watchdogTripped = String(localized: "TX watchdog: nothing addressed to you was decoded in \(mins) minutes, so transmitting stopped. Enable TX (or call CQ) to resume.")
        seqStatus = String(localized: "TX stopped by watchdog")
        ODLog.shared.log("FT4 TX watchdog tripped after \(mins) min without a reply", category: "ft4")
    }

    // MARK: RF power courtesy check

    /// Read the radio's RF power setting (where CAT can) and warn above ~30 W. Silent when
    /// it can't be read. Never blocks transmitting.
    private func checkRFPower() {
        guard isRunning, let rig, rig.connected else { return }
        Task { @MainActor in
            guard let watts = await rig.readRFPowerWatts() else { return }
            ODLog.shared.log(String(format: "FT4 RF power setting reads %.0f W", watts), category: "ft4")
            self.rfPowerWarning = watts > 30
                ? String(format: String(localized: "The radio's RF power is set to about %.0f W. FT4 is ~100%% duty cycle — a few watts usually suffice, so please turn it down."), watts)
                : nil
        }
    }

    // MARK: Decode again (deep)

    /// Re-decode the previous slot with more candidates, more LDPC iterations and a small
    /// grid of de-chirp slopes (stations whose uplink slides). New messages are merged into
    /// the list, marked "deep". Runs off the main actor.
    func decodeAgainDeep() {
        guard !deepDecoding, let kept = keptLock.withLock({ keptSlot }) else { return }
        deepDecoding = true
        let existing = Set(decodes.filter { $0.atSlot == kept.slot && $0.kind == .received }.map(\.text))
        runDeepDecode(kept.samples, rate: kept.rate, slot: kept.slot, existing: existing)
    }

    /// Nonisolated so the GCD closure isn't main-actor-isolated (it runs on a background queue).
    private nonisolated func runDeepDecode(_ samples: [Float], rate: Double, slot: Int, existing: Set<String>) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var seen = Set<UInt16>()
            let all = FT4DSP.deepDecode(samples, rate: rate, hashIF: FT4CallsignHashes.cInterface, seen: &seen)
            guard let self else { return }
            let found = self.filterDT(all)
            Task { @MainActor in self.mergeDeep(found, slot: slot, existing: existing) }
        }
    }

    private func mergeDeep(_ found: [FT4DSP.Decode], slot: Int, existing: Set<String>) {
        deepDecoding = false
        var texts = existing
        var fresh: [FT4DecodedMessage] = []
        for d in found where !texts.contains(d.text) {
            texts.insert(d.text)
            fresh.append(FT4DecodedMessage(d, atSlot: slot, deep: true))
        }
        let label = String(localized: "Deep decode: \(fresh.count) new")
        ODLog.shared.log("FT4 \(label) in slot \(slot)", category: "ft4")
        if !isTransmitting { status = label }
        guard !fresh.isEmpty else { return }
        // Insert right after that slot's other decodes so the list stays in time order.
        let at = decodes.lastIndex(where: { $0.atSlot <= slot }).map { $0 + 1 } ?? 0
        decodes.insert(contentsOf: fresh, at: at)
        if decodes.count > 100 { decodes.removeFirst(decodes.count - 100) }
        let when = Date(timeIntervalSince1970: Double(slot) * kFT4SlotSeconds)
        qso?.addFT4Traffic(fresh.map {
            FT4TrafficEntry(date: when, sat: satName, text: $0.text, snr: $0.snr, freqHz: Int($0.freqHz), sent: false)
        })
    }

    // MARK: Auto-sequencer

    /// Message field parse. `isCQ` messages carry the caller in `de` (and an optional CQ
    /// modifier such as DX / POTA / TEST / a 3-digit frequency). Directed messages are
    /// `<to> <de> [extra]`; a bare `<call> <grid>` (a station announcing itself without CQ)
    /// has an empty `to`. Resolved hashed calls (`<PJ4/K1ABC>`) are unbracketed; an
    /// unresolved hash stays `<...>`. `extra` is a grid, report, RR73/RRR/73, or "".
    struct FT4Fields {
        let isCQ: Bool; let to: String; let de: String; let extra: String
        var cqModifier = ""
        /// A general call (CQ, or `<call> <grid>` with no addressee) — what pounce answers.
        var isGeneralCall: Bool { isCQ || (to.isEmpty && !de.isEmpty) }
    }

    nonisolated static func parse(_ text: String) -> FT4Fields? {
        let t = text.split(whereSeparator: { $0 == " " }).map { normalizeCallToken($0.uppercased()) }
        guard !t.isEmpty else { return nil }
        if t[0] == "CQ" {
            // CQ [modifier] <call> [grid]. A modifier is a letters-only word (DX, POTA,
            // TEST, NA, EU…) or a 1–3 digit number (CQ 123). Neither can be a callsign —
            // every callsign carries a digit and a letter — so a real call never gets
            // mistaken for one.
            var i = 1
            var modifier = ""
            if t.count > 1, isCQModifier(t[1]) { modifier = t[1]; i = 2 }
            let call = t.count > i && isCallToken(t[i]) ? t[i] : ""
            let rest = Array(t.dropFirst(i + 1))
            return FT4Fields(isCQ: true, to: "", de: call, extra: extraField(rest), cqModifier: modifier)
        }
        if t[0] == "DE", t.count > 1, isCallToken(t[1]) {
            // DE <call> [grid] — a self-announcement.
            return FT4Fields(isCQ: false, to: "", de: t[1], extra: extraField(Array(t.dropFirst(2))))
        }
        guard isCallToken(t[0]) else { return nil }                  // free text / telemetry
        if t.count == 1 { return FT4Fields(isCQ: false, to: t[0], de: "", extra: "") }
        if isCallToken(t[1]) {
            return FT4Fields(isCQ: false, to: t[0], de: t[1], extra: extraField(Array(t.dropFirst(2))))
        }
        // `<call> <grid>`: the call is the SENDER (no addressee). Anything else after a
        // lone call (a report or RR73 with no sender) is addressed to that call.
        if isGrid(t[1]) { return FT4Fields(isCQ: false, to: "", de: t[0], extra: t[1]) }
        return FT4Fields(isCQ: false, to: t[0], de: "", extra: extraField(Array(t.dropFirst(1))))
    }

    /// The meaningful trailing field: a grid, report, or sign-off token. A roger-grid
    /// (`R FN42`, EU VHF style) yields the grid.
    private nonisolated static func extraField(_ rest: [String]) -> String {
        guard let first = rest.first else { return "" }
        if first == "R", rest.count > 1, isGrid(rest[1]) { return rest[1] }
        return first
    }

    /// Strip the brackets ft8_lib puts around a call resolved from its hash (`<K1ABC>` →
    /// `K1ABC`); an unresolved `<...>` is kept as is.
    nonisolated static func normalizeCallToken(_ s: String) -> String {
        guard s.count > 2, s.hasPrefix("<"), s.hasSuffix(">"), s != "<...>" else { return s }
        return String(s.dropFirst().dropLast())
    }

    /// A CQ modifier: letters only (DX, POTA, TEST, NA, EU…) or a 1–3 digit number.
    nonisolated static func isCQModifier(_ s: String) -> Bool {
        guard !s.isEmpty, s != "<...>" else { return false }
        if s.allSatisfy({ $0.isASCII && $0.isLetter }) { return true }
        return s.count <= 3 && s.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Callsign-shaped token: a standard or compound call (`K1ABC`, `K1ABC/P`, `SM/R1CR`,
    /// `PJ4/K1ABC`) or an unresolved hash `<...>`. Needs at least one letter and one digit,
    /// only A–Z / 0–9 / `/`, and is never a grid, report, or sign-off token.
    nonisolated static func isCallToken(_ s: String) -> Bool {
        if s == "<...>" { return true }
        guard (3...11).contains(s.count), !s.hasPrefix("/"), !s.hasSuffix("/"), !s.contains("//") else { return false }
        guard s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "/") }) else { return false }
        guard s.contains(where: { $0.isLetter }), s.contains(where: { $0.isNumber }) else { return false }
        return !isGrid(s) && !isReportToken(s) && !isSignoffToken(s)
    }

    /// RR73 / RRR / 73.
    nonisolated static func isSignoffToken(_ s: String) -> Bool { s == "RR73" || s == "RRR" || s == "73" }

    /// Begin calling CQ (auto-seq will engage the first station that answers).
    func callCQ() {
        guard !myCallSeq.isEmpty else { errorText = FT4Engine.noCallsignReason; return }
        seq.reset()
        resetWatchdog()
        txMessage = myGridSeq.isEmpty ? "CQ \(myCallSeq)" : "CQ \(myCallSeq) \(myGridSeq)"
        autoSequence = true; txEnabled = true
        // Never send a grid-less CQ silently: the Next-TX panel says so (and the card
        // shows a persistent missing-grid warning).
        seqStatus = myGridSeq.isEmpty ? String(localized: "Calling CQ without a grid") : String(localized: "Calling CQ")
    }

    /// Whether the session's locator is missing (CQ/replies go out without a grid).
    var gridMissing: Bool { myGridSeq.isEmpty }

    /// Start working a decoded station (tap any decode). Answers a CQ, or calls a
    /// station heard in a directed message; the auto-sequencer takes it from there.
    func work(_ d: FT4DecodedMessage) {
        guard let f = FT4Engine.parse(d.text), !myCallSeq.isEmpty else { return }
        // The other station: the caller of a CQ / `<call> <grid>`; in a directed message
        // the sender — unless that's us (our own echo), then the addressee.
        let their: String
        if f.isGeneralCall { their = f.de }
        else if !f.de.isEmpty && f.de != myCallSeq { their = f.de }
        else { their = f.to }
        // Can't call ourselves, or a hashed call we never resolved.
        guard !their.isEmpty, their != myCallSeq, their != "<...>" else { return }
        seq.engage(their, grid: FT4Engine.isGrid(f.extra) ? f.extra : "", report: d.snr)   // our report = their SNR
        stopAfterThisTx = false
        resetWatchdog()
        let mine = myGridSeq.isEmpty ? FT4Engine.reportString(d.snr) : myGridSeq
        txMessage = "\(their) \(myCallSeq) \(mine)"
        autoSequence = true
        txOnEvenSlots = (d.atSlot % 2 != 0)     // transmit opposite to their slot
        txEnabled = true                        // last: may late-start this slot
        seqStatus = String(localized: "Working \(their)")
    }

    // MARK: Wait-and-pounce + CQ block list

    /// The pounce targets as normalized tokens (callsigns and/or grids).
    var pounceTokens: [String] { FT4Engine.listTokens(pounceTargets) }

    nonisolated static func listTokens(_ s: String) -> [String] {
        s.uppercased().split(whereSeparator: { $0 == " " || $0 == "," || $0 == ";" || $0 == "\n" })
            .map(String.init).filter { !$0.isEmpty }
    }

    /// Whether `call` matches a target callsign, ignoring a compound prefix/suffix
    /// (target `K1ABC` matches `K1ABC/P` and `PJ4/K1ABC`).
    nonisolated static func callMatches(_ call: String, _ target: String) -> Bool {
        let c = call.uppercased(), t = target.uppercased()
        guard !c.isEmpty, !t.isEmpty, c != "<...>" else { return false }
        return c == t || c.split(separator: "/").contains { String($0) == t }
    }

    /// Does this decode match a pounce target? A CQ (or `<call> <grid>`) from a target
    /// call or from a station in a target grid, or any message to me from a target call.
    nonisolated static func pounceMatches(_ f: FT4Fields, targets: [String], myCall: String) -> Bool {
        for target in targets {
            if isGrid(target) {
                guard f.isGeneralCall, isGrid(f.extra) else { continue }
                let g = f.extra.uppercased()
                if g.hasPrefix(target) || target.hasPrefix(g) { return true }
            } else if callMatches(f.de, target) {
                if f.isGeneralCall || (!myCall.isEmpty && f.to == myCall) { return true }
            }
        }
        return false
    }

    /// Pounce: while idle (not mid-QSO), automatically work the first decode this slot
    /// that matches a target. Fires once, then turns itself off so a completed QSO isn't
    /// repeated on the station's next CQ.
    private func pounceIfMatched(_ found: [FT4DSP.Decode], endedSlot: Int) {
        // Idle only: no QSO in progress and no manual (non-sequenced) transmission running.
        guard pounceEnabled, workedCall.isEmpty, !myCallSeq.isEmpty,
              !(txEnabled && !autoSequence) else { return }
        let targets = pounceTokens
        guard !targets.isEmpty else { return }
        for d in found {
            guard let f = FT4Engine.parse(d.text), f.de != myCallSeq,
                  FT4Engine.pounceMatches(f, targets: targets, myCall: myCallSeq) else { continue }
            let msg = FT4DecodedMessage(d, atSlot: endedSlot)
            work(msg)
            guard !workedCall.isEmpty else { continue }
            pounceEnabled = false
            seqStatus = String(localized: "Pounced on \(workedCall)")
            ODLog.shared.log("FT4 pounce: \(d.text)", category: "ft4")
            return
        }
    }

    /// Whether a call is on the CQ block list (never auto-answered while calling CQ).
    func isBlocked(_ call: String) -> Bool {
        cqBlockList.contains { FT4Engine.callMatches(call, $0) }
    }

    func block(_ call: String) {
        let c = FT4Engine.normalizeCallToken(call.uppercased())
        guard FT4Engine.isCallToken(c), c != "<...>", !cqBlockList.contains(c) else { return }
        cqBlockList.append(c)
    }

    /// Remove every block-list entry that covers `call` (exact, or its base call).
    func unblock(_ call: String) { cqBlockList.removeAll { FT4Engine.callMatches(call, $0) || $0 == call.uppercased() } }

    /// Set a single pounce target from a decode (context menu) and arm pounce.
    func pounce(on d: FT4DecodedMessage) {
        guard let f = FT4Engine.parse(d.text) else { return }
        let call = (!f.de.isEmpty && f.de != myCallSeq) ? f.de : f.to
        guard FT4Engine.isCallToken(call), call != "<...>", call != myCallSeq else { return }
        pounceTargets = call
        pounceEnabled = true
    }

    /// The other station in a decode (for the context-menu labels), or nil.
    func otherStation(_ d: FT4DecodedMessage) -> String? {
        guard let f = FT4Engine.parse(d.text) else { return nil }
        let call = (!f.de.isEmpty && f.de != myCallSeq) ? f.de : f.to
        return (FT4Engine.isCallToken(call) && call != "<...>" && call != myCallSeq) ? call : nil
    }

    /// The operator's call as the sequencer uses it (for view equality checks).
    var ownCall: String { myCallSeq }

    /// Whether a decode is addressed to us (for highlighting).
    func isToMe(_ text: String) -> Bool {
        guard let f = FT4Engine.parse(text), !f.isCQ else { return false }
        return f.to == myCallSeq && !myCallSeq.isEmpty
    }

    /// Whether a decode was sent BY us (our own signal heard via full duplex).
    func isFromMe(_ text: String) -> Bool {
        guard !myCallSeq.isEmpty, let f = FT4Engine.parse(text) else { return false }
        return f.de == myCallSeq
    }

    // MARK: Call alert

    /// Whether the phone's own audio output can't reach the radio (set by the card at
    /// start; nil = never play). See `callAlertIfNeeded`.
    var callAlertSoundIsSafe: (() -> Bool)?
    private var callAlertLimiter = FT4CallAlertLimiter()

    /// Optional (Settings key `callAlertKey`, off by default): a haptic and a short system
    /// sound when another station calls us, rate-limited by `FT4CallAlertLimiter`. Same
    /// approach as packet's message alert: System Sound Services mixes with the running
    /// capture session and follows the ring/silent switch (the haptic still fires on
    /// silent). Foreground only, never while transmitting, and the sound only when the
    /// phone's output isn't the TX audio path.
    private func callAlertIfNeeded(_ callers: [FT4DSP.Decode], endedSlot: Int) {
        guard !callers.isEmpty, FT4Settings.bool(FT4Settings.callAlertKey, default: false) else { return }
        let calls = callers.compactMap { FT4Engine.parse($0.text)?.de }.filter { !$0.isEmpty }
        guard callAlertLimiter.shouldAlert(callers: calls, slot: endedSlot, now: Date()) else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if !isTransmitting, callAlertSoundIsSafe?() == true { AudioServicesPlaySystemSound(1007) }
    }

    /// Automatic transponder calibration. On a properly-netted linear transponder your OWN
    /// signal returns at ~the audio frequency you transmit — inverting or not, because
    /// OrbitDeck sets the uplink sideband to match. So when we decode our own callsign via
    /// full duplex, the gap between the decoded audio frequency and our TX audio frequency is
    /// the residual transponder LO error (downlink-referred, after the current calibration).
    /// Report it to the sink (the view damps it into the per-satellite calibration). The RX
    /// de-Doppler anchors positions to the slot start, so it doesn't bias this measurement.
    private func advanceCalibration(_ found: [FT4DSP.Decode]) {
        guard let sink = ownSignalCalibration, txEnabled else { return }
        for f in found where isFromMe(f.text) {
            let errHz = f.freq - txAudioFreq
            guard abs(errHz) < 3000 else { continue }   // reject an implausible/mis-decoded outlier
            sink(errHz)
            ODLog.shared.log(String(format: "FT4 auto-cal: own signal %.0f Hz (tx %.0f) → err %+.0f Hz",
                                    f.freq, txAudioFreq, errHz), category: "ft4")
        }
    }

    /// Advance the exchange based on messages addressed to us this slot (the decision is
    /// `FT4Sequencer.step`, a pure function covered by unit tests).
    private func advance(_ found: [FT4DSP.Decode], endedSlot: Int) {
        guard !myCallSeq.isEmpty else { return }
        let input = found.map { (text: $0.text, snr: $0.snr) }
        guard let step = seq.step(input, endedSlot: endedSlot, isBlocked: { [unowned self] in self.isBlocked($0) }) else { return }
        if let even = step.txEven { txOnEvenSlots = even }
        if step.logNow { logQSO() }
        txMessage = step.message
        seqStatus = step.status
        stopAfterThisTx = step.stopAfterTx
        txEnabled = true
    }

    private func logQSO() {
        guard !seq.workedCall.isEmpty else { return }
        onQSOComplete?(seq.workedCall, seq.workedGrid, FT4Engine.reportString(seq.reportOut),
                       seq.reportIn.map { FT4Engine.reportString($0) } ?? "")
    }

    private func endSequence() {
        seq.reset(); stopAfterThisTx = false
        if autoSequence { seqStatus = "" }
    }

    /// Called after the final 73 finishes transmitting: the QSO is logged, so stop
    /// auto-transmitting and reset the sequence (the operator can start another).
    private func completeSequence() {
        let last = seq.workedCall
        seq.complete(); stopAfterThisTx = false
        txEnabled = false; txMessage = ""
        seqStatus = last.isEmpty ? String(localized: "Sent 73") : String(localized: "Logged \(last) ✓")
    }

    nonisolated static func reportString(_ r: Int) -> String { String(format: "%+03d", r) }
    nonisolated static func parseReport(_ s: String) -> Int? { Int(s.hasPrefix("R") ? String(s.dropFirst()) : s) }
    /// A signal report: `-10`, `+05`, or a roger report `R-10` / `R+05`.
    nonisolated static func isReportToken(_ s: String) -> Bool {
        var t = s; if t.hasPrefix("R") { t.removeFirst() }
        guard t.count >= 2, t.hasPrefix("+") || t.hasPrefix("-") else { return false }
        return t.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }
    /// A 4- or 6-character Maidenhead locator (`FN42`, `FN42ab`). `RR73` matches the
    /// pattern but is the sign-off token in FT4/FT8, so it's never a grid.
    nonisolated static func isGrid(_ s: String) -> Bool {
        let c = Array(s.uppercased())
        guard c.count == 4 || c.count == 6, s.uppercased() != "RR73" else { return false }
        func inRange(_ ch: Character, _ lo: Character, _ hi: Character) -> Bool { ch >= lo && ch <= hi }
        guard inRange(c[0], "A", "R"), inRange(c[1], "A", "R"),
              inRange(c[2], "0", "9"), inRange(c[3], "0", "9") else { return false }
        return c.count == 4 || (inRange(c[4], "A", "X") && inRange(c[5], "A", "X"))
    }

    // MARK: Transmit

    /// Late start: TX requested (tap a decode, Call CQ, Enable TX, or an edited message) for
    /// the CURRENT slot's parity within the first `kFT4LateStartWindow` s of the slot goes
    /// out now instead of waiting a full slot pair. If a burst for this slot is already on
    /// the air and the message changed inside the window, the burst switches to the new
    /// message. Coalesced: the re-check runs once after the current main-actor turn, so
    /// several property changes (as `work()` makes) trigger one decision.
    private func requestLateStart() {
        guard isRunning, !lateStartPending else { return }
        lateStartPending = true
        Task { @MainActor in
            self.lateStartPending = false
            await self.lateStartIfWanted()
        }
    }

    /// The current slot index and seconds into it, if it's our TX parity and still inside
    /// the late-start window.
    private func lateStartSlot() -> Int? {
        let now = Date().timeIntervalSince1970
        let slot = Int((now / kFT4SlotSeconds).rounded(.down))
        let into = now - Double(slot) * kFT4SlotSeconds
        guard into <= kFT4LateStartWindow, (slot % 2 == 0) == txOnEvenSlots else { return nil }
        return slot
    }

    private func lateStartIfWanted() async {
        guard isRunning, txEnabled, !txMessage.isEmpty, let slot = lateStartSlot() else { return }
        if isTransmitting {
            if txSlotIndex == slot, txMessage != txOnAirMessage { switchTransmitMessage(slot: slot) }
            return
        }
        // Usual ordering: let any pre-arm / boundary dial step land, step the dial for this
        // slot if nothing has yet, THEN key PTT and play — never retune on the air.
        let generation = sessionGeneration
        await preArmTask?.value
        await dialStepTask?.value
        func stillWanted() -> Bool {
            sessionIsCurrent(generation) && !isTransmitting && txEnabled && !txMessage.isEmpty && lateStartSlot() == slot
        }
        guard stillWanted() else { return }
        if let rig, rig.holdDoppler, dialSteppedForSlot != slot {
            dialSteppedForSlot = slot
            let step = Task { @MainActor in await rig.stepDopplerNow() }
            dialStepTask = step
            await step.value
            guard stillWanted() else { return }
        }
        // A pre-arm for this slot (TX was already due) has PTT up — hand it over.
        let armed = armedSlotIndex == slot ? armedLease : nil
        if armed != nil { armedLease = nil }
        ODLog.shared.log("FT4 late start in slot \(slot)", category: "ft4")
        beginTransmit(slot: slot, preArmed: armed, lateStart: true)
    }

    /// Swap the on-air burst to the current `txMessage`, keeping the play position: both
    /// waveforms are laid on the same slot timeline, so the remaining symbols stay aligned.
    private func switchTransmitMessage(slot: Int) {
        guard let source else { return }
        guard let tones = FT4Engine.encodeTones(txMessage) else { errorText = String(localized: "Could not encode \"\(txMessage)\"."); return }
        let tx = makeTXWaveform(tones: tones, slot: slot, rate: source.sampleRate)
        let swapped = txLock.withLock { () -> Bool in
            guard !txDone, tx.count == txBuffer.count else { return false }
            txBuffer = tx
            return true
        }
        guard swapped else { return }
        txOnAirMessage = txMessage
        status = String(localized: "Transmitting: \(txMessage)")
        if let i = decodes.lastIndex(where: { $0.kind == .sent && $0.atSlot == slot }) {
            decodes[i] = FT4DecodedMessage(text: txMessage, snr: 0, freqHz: txAudioFreq, atSlot: slot, kind: .sent)
        }
        qso?.addFT4Traffic([FT4TrafficEntry(date: Date(timeIntervalSince1970: Double(slot) * kFT4SlotSeconds),
                                            sat: satName, text: txMessage, snr: 0, freqHz: Int(txAudioFreq), sent: true)])
        ODLog.shared.log("FT4 TX switched mid-window → \"\(txMessage)\"", category: "ft4")
    }

    /// Synthesize the burst for `slot`, with the uplink-Doppler pre-compensation.
    private func makeTXWaveform(tones: [UInt8], slot: Int, rate: Double) -> [Float] {
        let slotStart = Date(timeIntervalSince1970: Double(slot) * kFT4SlotSeconds)
        // Uplink-Doppler pre-compensation: `holdDoppler` freezes the CAT dial for the whole
        // slot, so we cancel the within-burst uplink drift in the audio domain — a smooth
        // chirp that keeps the emitted RF fixed in the transponder passband. Sample the
        // uplink Doppler at the slot START and one burst later for the drift rate (anchored
        // to the slot start, matching the dial that was stepped at the boundary — not the
        // late wall-clock, which would bias the burst by the launch latency). Linear over a
        // ~5 s burst is a good approximation.
        var offset: ((Double) -> Double)?
        if audioDopplerTX, let provider = dopplerProvider {
            let burst = Double(FT4_NN) * Double(FT4_SYMBOL_PERIOD)
            if let d0 = provider(slotStart), let d1 = provider(slotStart.addingTimeInterval(burst)) {
                let slope = (d1.ul - d0.ul) / burst      // Hz/s of uplink Doppler
                // USB uplink: RF = dial + audio, so cancel with -slope. LSB uplink
                // (inverting linear transponders): RF = dial - audio, so the sign flips —
                // otherwise the comp doubles the drift on the majority of linear birds.
                let sign: Double = uplinkAudioInverted ? 1.0 : -1.0
                offset = { elapsed in sign * slope * elapsed }  // cancel the drift
            }
        }
        return FT4Engine.synthesize(tones: tones, rate: rate, f0: txAudioFreq, offsetHz: offset)
    }

    /// Start the burst for `slot`. `lateStart` plays from the slot clock's current offset
    /// (the elapsed part of the waveform is skipped) so the symbols land where the other
    /// stations' decoders expect them; otherwise the burst plays from its start.
    /// `preArmed` is the pre-arm's key for this slot: it becomes the burst's, or is released
    /// on every path that doesn't transmit.
    private func beginTransmit(slot txSlot: Int, preArmed: PTTLease? = nil, lateStart: Bool = false) {
        guard isRunning, let source, !isTransmitting else { releaseLease(preArmed); return }
        // No uplink on the tracked transponder: don't key, and don't play TX audio either
        // (a radio on VOX would transmit it on the downlink).
        if let why = rig?.pttBlockedReason ?? fmOnlyBlock {
            errorText = why
            if fmOnlyBlock != nil { txEnabled = false }
            releaseLease(preArmed)
            return
        }
        // A manual message with the Transmit switch on is the one path that doesn't go
        // through Call CQ / work(), which already require a callsign.
        if myCallSeq.isEmpty {
            errorText = FT4Engine.noCallsignReason
            txEnabled = false
            releaseLease(preArmed)
            return
        }
        guard let tones = FT4Engine.encodeTones(txMessage) else {
            errorText = String(localized: "Could not encode \"\(txMessage)\".")
            releaseLease(preArmed)
            return
        }
        let rate = source.sampleRate
        let tx = makeTXWaveform(tones: tones, slot: txSlot, rate: rate)
        txLock.lock(); txBuffer = tx; txIndex = 0; txDone = false; txPeak = 0; txLock.unlock()
        isTransmitting = true
        txLease = preArmed
        burstID += 1
        let burst = burstID
        let generation = sessionGeneration
        let pttAlreadyKeyed = preArmed != nil
        let keyedEarlyAt = pttAlreadyKeyed ? armedKeyedAt : nil
        let audioDelay = Double(effectiveTxAudioDelayMs) / 1000
        txSlotIndex = txSlot
        txOnAirMessage = txMessage
        status = String(localized: "Transmitting: \(txMessage)")
        // Log our own transmission so it shows in the activity panel even when the
        // full-duplex receiver doesn't decode it back.
        decodes.append(FT4DecodedMessage(text: txMessage, snr: 0, freqHz: txAudioFreq, atSlot: txSlot, kind: .sent))
        if decodes.count > 100 { decodes.removeFirst(decodes.count - 100) }
        qso?.addFT4Traffic([FT4TrafficEntry(date: Date(timeIntervalSince1970: Double(txSlot) * kFT4SlotSeconds),
                                            sat: satName, text: txMessage, snr: 0, freqHz: Int(txAudioFreq), sent: true)])
        // The live TX meter (the peak the render callback actually emitted) is driven by
        // the 0.1 s analysis tick — see `analyze` — rather than a main-actor sleep loop.
        // Transmission is a fixed length; end it on a timer so PTT always unkeys and
        // the UI clears even if the audio output node never pulls the buffer dry.
        Task {
            // PTT is already up when the slot was pre-armed; otherwise key it now. If CAT
            // PTT refuses (the transponder changed to receive-only meanwhile), abort.
            if !pttAlreadyKeyed, let rig = self.rig {
                let lease = rig.confirmedPTT(await rig.acquirePTT(.ft4))
                // Stopped, restarted or ended while the key was in flight: give it back.
                guard self.sessionIsCurrent(generation), self.isTransmitting, self.burstID == burst else {
                    self.releaseLease(lease)
                    return
                }
                if lease == nil, self.pttOverCAT {
                    self.errorText = rig.pttRefusalReason(for: .ft4) ?? String(localized: "CAT PTT failed — burst not sent.")
                    await self.endTransmit()
                    return
                }
                self.txLease = lease
            }
            // TX audio start delay: give the radio (amplifier, sequencer) time to switch
            // to transmit after CAT keys it. A pre-armed key already had part of it.
            // Only when we keyed over CAT; with VOX the audio itself keys the radio.
            if audioDelay > 0, self.txLease != nil {
                let wait = audioDelay - Date().timeIntervalSince(keyedEarlyAt ?? Date())
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    guard self.sessionIsCurrent(generation), self.isTransmitting, self.burstID == burst else { return }
                }
            }
            // Diagnostic: how late the burst starts relative to the slot boundary. WSJT-X
            // stations see this as the decode's dT; aim for well under a few hundred ms.
            let dT = Date().timeIntervalSince1970 - Double(txSlot) * kFT4SlotSeconds
            // Late start: skip the part of the burst whose time has already passed (sampled
            // AFTER the PTT round-trip, right before playback), with a short fade-in at the
            // cut so it doesn't click.
            var skip = 0
            if lateStart, dT > 0 {
                skip = min(tx.count, Int(dT * rate))
                self.txLock.withLock {
                    self.txIndex = skip
                    let ramp = min(Int(rate * 0.005), self.txBuffer.count - skip)
                    for i in 0..<max(0, ramp) {
                        self.txBuffer[skip + i] *= Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(ramp)))
                    }
                }
            }
            let txDuration = Double(tx.count - skip) / rate + 0.4
            ODLog.shared.log(String(format: "FT4 TX dT=%+.2fs%@ · \"%@\"", dT,
                                    pttAlreadyKeyed ? " (pre-armed)" : (lateStart ? " (late start, aligned)" : ""),
                                    txMessage), category: "ft4")
            do {
                try source.startPlayback(pull: { [weak self] count in self?.pullTX(count) ?? [] })
            } catch { errorText = error.localizedDescription; await endTransmit(); return }
            try? await Task.sleep(nanoseconds: UInt64(txDuration * 1_000_000_000))
            // A tune or another burst started after this one owns the TX state now.
            if self.burstID == burst, !self.isTuning { await endTransmit() }
        }
    }

    private nonisolated func pullTX(_ count: Int) -> [Float] {
        txLock.lock()
        let remaining = txBuffer.count - txIndex
        if remaining <= 0 {
            // Buffer exhausted. The audio render callback fires every few ms, so
            // schedule the end-of-transmit exactly once (a Task per callback would
            // flood — and freeze — the main actor).
            let firstTime = !txDone
            txDone = true
            txLock.unlock()
            if firstTime { Task { @MainActor in await self.endTransmit() } }
            return []
        }
        let n = min(count, remaining)
        let out = Array(txBuffer[txIndex..<(txIndex + n)])
        txIndex += n
        var p: Float = 0; for s in out { let a = abs(s); if a > p { p = a } }
        if p > txPeak { txPeak = p }
        txLock.unlock()
        return out
    }
    private nonisolated(unsafe) var txDone = false
    private nonisolated(unsafe) var txPeak: Float = 0

    private func endTransmit() async {
        guard isTransmitting else { return }
        source?.stopPlayback()
        // Unkey (or cancel a key still in flight). The authority sends it before any later key.
        let lease = txLease
        txLease = nil
        releaseLease(lease)
        if lease == nil { rig?.releasePTT(owners: [.ft4, .tune]) }
        burstID += 1
        isTransmitting = false
        status = isRunning ? String(localized: "Listening…") : String(localized: "Idle")
        if isTuning { isTuning = false; return }
        // If this was the final 73 of a completed QSO, stop auto-transmitting now.
        if stopAfterThisTx { completeSequence() }
    }

    // MARK: Tune

    /// Longest tune carrier (s) — enough to set drive/ALC, short out of transponder courtesy.
    static let tuneSeconds = 10.0
    private var tuneGeneration = 0

    /// Why Tune can't key right now, or nil. The carrier goes on the air like a burst
    /// (CAT PTT, VOX or the speaker path), so it takes the same gates: the Transmit switch,
    /// a callsign, and no FM-only or receive-only block. Like Call CQ there's no horizon
    /// gate — levels are often set into a dummy load or before AOS.
    nonisolated static func tuneBlockedReason(txEnabled: Bool, myCall: String,
                                              fmOnly: String?, pttBlocked: String?) -> String? {
        if let fmOnly { return fmOnly }
        if let pttBlocked { return pttBlocked }
        if myCall.trimmingCharacters(in: .whitespaces).isEmpty { return FT4Engine.noCallsignReason }
        if !txEnabled { return String(localized: "Turn on Transmit to tune.") }
        return nil
    }

    /// The operator's callsign for FT4 and packet: My call in Log settings when set,
    /// otherwise the Settings → Operator identity callsign. Trimmed and uppercased.
    nonisolated static func operatorCallsign(logCall: String, settingsCall: String?) -> String {
        let fromLog = logCall.trimmingCharacters(in: .whitespaces)
        if !fromLog.isEmpty { return fromLog.uppercased() }
        return (settingsCall ?? "").trimmingCharacters(in: .whitespaces).uppercased()
    }

    /// Shown wherever transmitting needs the operator's callsign.
    nonisolated static let noCallsignReason = String(localized: "Set your callsign in Settings to transmit.")

    /// The live Tune gate (see `tuneBlockedReason`).
    var tuneBlocked: String? {
        FT4Engine.tuneBlockedReason(txEnabled: txEnabled, myCall: myCallSeq,
                                    fmOnly: fmOnlyBlock, pttBlocked: rig?.pttBlockedReason)
    }

    /// Start (or stop, if on) a steady tone at the TX audio frequency for up to
    /// `tuneSeconds`, through the normal PTT path, to set the drive level. Not while a
    /// burst is on the air; refused where transmitting is blocked (`tuneBlocked`).
    func toggleTune() {
        if isTuning { Task { await endTransmit() }; return }
        guard isRunning, !isTransmitting, let source else { return }
        if let why = tuneBlocked { errorText = why; return }
        // Tune keys PTT itself; drop any pre-armed slot (a key still in flight included) so
        // its PTT state isn't orphaned.
        preArmTask?.cancel(); preArmTask = nil; armedSlotIndex = -1
        releaseLease(armedLease); armedLease = nil
        rig?.releasePTT(owners: [.ft4])
        let rate = source.sampleRate
        let n = Int(Self.tuneSeconds * rate)
        let dphi = 2 * Double.pi * txAudioFreq / rate
        let ramp = max(1, Int(rate * 0.01))
        var tone = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var g = 0.5
            if i < ramp { g *= 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(ramp)) }
            if i >= n - ramp { g *= 0.5 - 0.5 * cos(Double.pi * Double(n - 1 - i) / Double(ramp)) }
            tone[i] = Float(g * sin(dphi * Double(i)))
        }
        txLock.lock(); txBuffer = tone; txIndex = 0; txDone = false; txPeak = 0; txLock.unlock()
        isTuning = true
        isTransmitting = true
        tuneGeneration += 1
        burstID += 1
        let generation = tuneGeneration
        let session = sessionGeneration
        status = String(localized: "Tuning \(Int(txAudioFreq)) Hz…")
        ODLog.shared.log("FT4 tune on at \(Int(txAudioFreq)) Hz", category: "ft4")
        let pull = makeTXPull()
        Task {
            if let rig = self.rig {
                let lease = rig.confirmedPTT(await rig.acquirePTT(.tune, maxKeySeconds: Self.tuneSeconds + 10))
                // Stop tapped (or FT4 stopped) while the key was still in flight: give it
                // back rather than leave a carrier up.
                guard self.isTuning, self.tuneGeneration == generation, self.sessionIsCurrent(session) else {
                    self.releaseLease(lease)
                    return
                }
                if lease == nil, self.pttOverCAT {
                    self.errorText = rig.pttRefusalReason(for: .tune) ?? String(localized: "CAT PTT failed — tune not sent.")
                    await self.endTransmit(); return
                }
                self.txLease = lease
            }
            guard self.isTuning, self.tuneGeneration == generation else { return }
            do {
                // The buffer running dry ends the tune (pullTX → endTransmit); the timer
                // below is the backstop so PTT always drops.
                try source.startPlayback(pull: pull)
            } catch { self.errorText = error.localizedDescription; await self.endTransmit(); return }
            self.scheduleTuneBackstop(after: Self.tuneSeconds + 0.5, generation: generation)
        }
    }

    /// The playback pull closure (weakly holding the engine).
    private nonisolated func makeTXPull() -> (Int) -> [Float] {
        { [weak self] count in self?.pullTX(count) ?? [] }
    }

    /// GCD backstop that ends a tune that outlived its buffer (nonisolated timer setup).
    private nonisolated func scheduleTuneBackstop(after seconds: Double, generation: Int) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
            Task { @MainActor in
                guard let self, self.isTuning, self.tuneGeneration == generation else { return }
                await self.endTransmit()
            }
        }
    }

    // MARK: ft8_lib interop (nonisolated — off the main actor)

    // Decoding (multi-pass, subtraction, deep, DT, SNR) lives in `FT4DSP` below.

    /// Encode a text message to FT4 tones (0…3), or nil if it can't be packed.
    /// Calls shown in brackets (`<PJ4/K1ABC>`, resolved from a hash) are sent as plain
    /// calls — ft8_lib can't pack the brackets and hashes non-standard calls itself; the
    /// hash interface records them so our own echo and the replies resolve. An unresolved
    /// `<...>` can't be sent.
    nonisolated static func encodeTones(_ text: String) -> [UInt8]? {
        let tokens = text.uppercased().split(separator: " ").map { normalizeCallToken(String($0)) }
        guard !tokens.contains("<...>") else { return nil }
        let packed = tokens.joined(separator: " ")
        var msg = ftx_message_t()
        var hashIF = FT4CallsignHashes.cInterface
        let rc = packed.withCString { ftx_message_encode(&msg, &hashIF, $0) }
        guard rc == FTX_MESSAGE_RC_OK else { return nil }
        var tones = [UInt8](repeating: 0, count: Int(FT4_NN))
        withUnsafeMutablePointer(to: &msg.payload) { pl in
            pl.withMemoryRebound(to: UInt8.self, capacity: Int(FTX_PAYLOAD_LENGTH_BYTES)) { plBytes in
                tones.withUnsafeMutableBufferPointer { tb in ft4_encode(plBytes, tb.baseAddress) }
            }
        }
        return tones
    }

    /// Continuous-phase 4-FSK synthesis of FT4 tones (approximate GFSK; decodes
    /// fine in practice). Tone spacing = 1/symbol period = 20.833 Hz.
    /// `offsetHz` (optional) returns an audio-frequency offset (Hz) as a function of
    /// elapsed seconds into the burst — used to pre-compensate uplink Doppler drift so
    /// the emitted RF stays constant across the transmission.
    nonisolated static func synthesize(tones: [UInt8], rate: Double, f0: Double,
                                       offsetHz: ((Double) -> Double)? = nil) -> [Float] {
        let symbolPeriod = Double(FT4_SYMBOL_PERIOD)
        let sps = max(1, Int(rate * symbolPeriod))
        let toneSpacing = 1.0 / symbolPeriod
        var out = [Float](); out.reserveCapacity(sps * tones.count)
        var phase = 0.0
        for (i, t) in tones.enumerated() {
            let f = f0 + Double(t) * toneSpacing + (offsetHz?(Double(i) * symbolPeriod) ?? 0)
            let dphi = 2.0 * Double.pi * f / rate
            for _ in 0..<sps {
                out.append(Float(0.5 * sin(phase)))
                phase += dphi
                if phase > 2 * Double.pi { phase -= 2 * Double.pi }
            }
        }
        // Short raised-cosine amplitude ramps to suppress key clicks.
        let ramp = min(sps, out.count / 2)
        for i in 0..<ramp {
            let g = Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(ramp)))
            out[i] *= g; out[out.count - 1 - i] *= g
        }
        return out
    }
}

// ===========================================================================
//  FT4Sequencer — the WSJT-style auto-sequence decision, as a pure state machine
//
//  FT4Engine feeds it each slot's decodes; it answers with the next message to send (or
//  nil to keep going as is). Kept free of audio/UI so the edge cases are unit-tested:
//   - grid → report, report → R+report, R+report → RR73 (logged), RR73/RRR/73 → one 73;
//   - a repeated R+report (they missed our RR73) gets RR73 again, without a second log;
//   - a plain report received while calling CQ (they skipped the grid) gets R+report;
//   - a repeat of their RR73/73 after we completed (they missed our 73) gets 73 once more;
//   - a bare sign-off from a station we never worked never starts (or logs) a QSO;
//   - messages not addressed to us, and our own echo, are ignored.
// ===========================================================================

struct FT4Sequencer: Sendable {
    var myCall = ""
    private(set) var workedCall = ""
    private(set) var workedGrid = ""
    /// The report we send (their decoded SNR when we engaged them).
    private(set) var reportOut = -10
    private(set) var reportIn: Int?
    private(set) var logged = false
    /// The station whose QSO we just completed, and whether we already resent our 73.
    private(set) var lastCompletedCall = ""
    private(set) var resent73 = false

    struct Step: Equatable, Sendable {
        var message: String
        var status: String
        /// Log the QSO now (first time only).
        var logNow = false
        /// Send this once, then stop transmitting.
        var stopAfterTx = false
        /// New station engaged while calling CQ: transmit on this parity (true = even).
        var txEven: Bool?
    }

    init(myCall: String = "") { self.myCall = myCall }

    mutating func reset() {
        workedCall = ""; workedGrid = ""; reportIn = nil; logged = false; reportOut = -10
    }

    /// Start working `call` (a tapped decode or a pounce).
    mutating func engage(_ call: String, grid: String = "", report: Int) {
        reset()
        workedCall = call; workedGrid = grid; reportOut = report
        lastCompletedCall = ""; resent73 = false
    }

    /// Our final 73 went out: remember the station so a repeated RR73 gets one more 73.
    mutating func complete() {
        if !workedCall.isEmpty { lastCompletedCall = workedCall; resent73 = false }
        reset()
    }

    /// Decide the reply to this slot's decodes, or nil for no change.
    mutating func step(_ decodes: [(text: String, snr: Int)], endedSlot: Int,
                       isBlocked: (String) -> Bool = { _ in false }) -> Step? {
        guard !myCall.isEmpty else { return nil }
        for d in decodes {
            guard let f = FT4Engine.parse(d.text), !f.isCQ, f.to == myCall,
                  !f.de.isEmpty, f.de != "<...>", f.de != myCall else { continue }
            let extra = f.extra
            let signoff = FT4Engine.isSignoffToken(extra)
            var txEven: Bool?
            if workedCall.isEmpty {
                if signoff {
                    // They repeat their sign-off after we completed: they missed our 73.
                    // Resend it once (no second log); anything else unsolicited is ignored.
                    guard f.de == lastCompletedCall, !resent73 else { continue }
                    resent73 = true
                    return Step(message: "\(f.de) \(myCall) 73", status: "Resending 73 to \(f.de)", stopAfterTx: true)
                }
                // Calling CQ: engage the first answering station — unless it's on the
                // block list (a manual tap on its decode still works it).
                if isBlocked(f.de) { continue }
                engage(f.de, report: d.snr)
                txEven = (endedSlot % 2 != 0)          // transmit opposite to their slot
            }
            guard f.de == workedCall else { continue }

            if signoff {
                // They consider the QSO complete. Log it, send ONE courtesy 73, then stop.
                let first = !logged
                logged = true
                return Step(message: "\(workedCall) \(myCall) 73", status: String(localized: "Logged \(workedCall) — sending 73"),
                            logNow: first, stopAfterTx: true, txEven: txEven)
            }
            if FT4Engine.isReportToken(extra) {
                reportIn = FT4Engine.parseReport(extra)
                if extra.hasPrefix("R") {
                    // They rogered our report — send RR73 (repeated while they keep sending
                    // R+report; completes when they send 73/RR73). Logged the first time.
                    let first = !logged
                    logged = true
                    return Step(message: "\(workedCall) \(myCall) RR73", status: String(localized: "Sending RR73 to \(workedCall)"),
                                logNow: first, txEven: txEven)
                }
                // They sent a report (also when they skipped the grid) — roger it with ours.
                return Step(message: "\(workedCall) \(myCall) R\(FT4Engine.reportString(reportOut))",
                            status: String(localized: "Rogered \(workedCall)"), txEven: txEven)
            }
            if FT4Engine.isGrid(extra) {
                workedGrid = extra
                return Step(message: "\(workedCall) \(myCall) \(FT4Engine.reportString(reportOut))",
                            status: String(localized: "Reporting \(workedCall)"), txEven: txEven)
            }
        }
        return nil
    }
}

// ===========================================================================
//  FT4DSP — multi-pass FT4 decoding with signal subtraction, deep re-decode and DT
//
//  Pure, nonisolated helpers around ft8_lib's monitor/candidate/LDPC API (MIT):
//   - `decode` runs a normal decode pass, then (optionally) subtracts every decoded
//     signal from the slot audio and decodes again to find weaker stations underneath.
//   - Subtraction rebuilds each decode's exact FT4 waveform (ft8_lib tone sequence →
//     GFSK, BT = 1) at its decoded frequency and start, refines the start (±⅓ symbol)
//     and frequency (per-symbol phase slope), estimates the complex amplitude by local
//     least squares (a one-symbol moving average of the mixed-down signal — the LS fit
//     of a constant-envelope reference over that window), and subtracts it.
//   - `deepDecode` re-decodes a kept slot with more candidates, more LDPC iterations
//     and a small grid of linear de-chirp slopes (stations whose uplink slides).
// ===========================================================================

enum FT4DSP {
    /// WSJT-X's FT4 DT convention: decodes report their start relative to 0.5 s into the slot.
    static let nominalStart = 0.5

    struct Decode: Sendable {
        let text: String
        let snr: Int
        /// Audio frequency of tone 0 (Hz).
        let freq: Double
        /// WSJT-X-style DT (s): start relative to the nominal start (`nominalStart`).
        let dt: Double
        /// Slot-relative start of symbol 0 (s), used to rebuild the waveform.
        let start: Double
        let tones: [UInt8]
        let hash: UInt16
        /// 1 = first pass; 2+ = found after subtracting earlier decodes.
        var pass = 1
    }

    struct Options: Sendable {
        var maxCandidates = 200
        var minScore = 8
        var ldpcIterations = 25
        /// Decode passes after subtracting the decodes so far (0 = no subtraction).
        var subtractPasses = 0
        /// Cap on signals subtracted per pass (bounds CPU on a crowded slot).
        var maxSubtractPerPass = 40
    }

    struct Result: Sendable {
        var decodes: [Decode] = []
        var blocks = 0        // waterfall blocks accumulated (≈156 for a full slot)
        var candidates = 0    // sync candidates found (first pass)
    }

    /// Decode a slot; with `subtractPasses > 0`, subtract and decode again.
    static func decode(_ samples: [Float], rate: Double, options: Options,
                       hashIF: ftx_callsign_hash_interface_t, seen: inout Set<UInt16>) -> Result {
        var result = singlePass(samples, rate: rate, options: options, hashIF: hashIF, seen: &seen, pass: 1)
        if options.subtractPasses > 0 {
            result.decodes += decodeAfterSubtracting(samples, rate: rate, prior: result.decodes, options: options,
                                                     hashIF: hashIF, seen: &seen)
        }
        return result
    }

    /// Passes 2…(1 + `subtractPasses`): subtract the previous pass's decodes from the slot
    /// (cumulatively) and decode the residual. Stops early when a pass finds nothing new.
    static func decodeAfterSubtracting(_ samples: [Float], rate: Double, prior: [Decode], options: Options,
                                       hashIF: ftx_callsign_hash_interface_t, seen: inout Set<UInt16>) -> [Decode] {
        var buf = samples
        var toSubtract = prior
        var found: [Decode] = []
        for pass in 0..<max(0, options.subtractPasses) {
            guard !toSubtract.isEmpty else { break }
            for d in toSubtract.prefix(options.maxSubtractPerPass) {
                subtract(&buf, rate: rate, tones: d.tones, f0: d.freq, start: d.start)
            }
            let r = singlePass(buf, rate: rate, options: options, hashIF: hashIF, seen: &seen, pass: pass + 2)
            found += r.decodes
            toSubtract = r.decodes
        }
        return found
    }

    /// Deep re-decode of a kept slot: more candidates, more LDPC iterations, lower sync
    /// threshold, one subtraction pass, and linear de-chirps of `slopes` (Hz/s) to catch
    /// a station whose uplink slides across the slot. `seen` holds hashes already shown.
    static func deepDecode(_ samples: [Float], rate: Double, slopes: [Double] = [0, 2, -2, 4, -4],
                           hashIF: ftx_callsign_hash_interface_t, seen: inout Set<UInt16>) -> [Decode] {
        var opts = Options()
        opts.maxCandidates = 300; opts.minScore = 4; opts.ldpcIterations = 50; opts.subtractPasses = 1
        var found: [Decode] = []
        let dechirp = HilbertDeDoppler()
        for slope in slopes {
            let x = slope == 0 ? samples : dechirp.removeLinearDrift(samples, rate: rate, slopeHzPerSec: slope)
            found += decode(x, rate: rate, options: opts, hashIF: hashIF, seen: &seen).decodes
        }
        return found
    }

    // MARK: One pass

    private static func singlePass(_ samples: [Float], rate: Double, options: Options,
                                   hashIF: ftx_callsign_hash_interface_t, seen: inout Set<UInt16>, pass: Int) -> Result {
        var cfg = monitor_config_t(f_min: 100, f_max: 3600, sample_rate: Int32(rate),
                                   time_osr: 2, freq_osr: 2, protocol: FTX_PROTOCOL_FT4)
        var mon = monitor_t()
        monitor_init(&mon, &cfg)
        defer { monitor_free(&mon) }
        let block = Int(mon.block_size)
        guard block > 0 else { return Result() }

        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var i = 0
            while i + block <= buf.count { monitor_process(&mon, base + i); i += block }
        }

        let maxC = max(1, options.maxCandidates)
        var cands = [ftx_candidate_t](repeating: ftx_candidate_t(), count: maxC)
        let n = ftx_find_candidates(&mon.wf, Int32(maxC), &cands, Int32(options.minScore))

        // Noise floor from the waterfall ft8_lib already built (computed once, reused
        // for every candidate) — no extra FFT, so measuring SNR is essentially free.
        let noiseDb = waterfallNoiseFloorDb(mon.wf, minBin: Int(mon.min_bin), symbolPeriod: Double(mon.symbol_period))

        var result = Result(blocks: Int(mon.wf.num_blocks), candidates: Int(n))
        let timeOSR = Double(max(1, mon.wf.time_osr)), freqOSR = Double(max(1, mon.wf.freq_osr))
        let symbol = Double(mon.symbol_period)
        for idx in 0..<Int(n) {
            var msg = ftx_message_t()
            var st = ftx_decode_status_t()
            let ok = ftx_decode_candidate(&mon.wf, &cands[idx], Int32(options.ldpcIterations), &msg, &st)
            guard ok, !seen.contains(msg.hash) else { continue }
            seen.insert(msg.hash)
            var text = [CChar](repeating: 0, count: 64)
            // ftx_message_decode dereferences `offsets` unconditionally — never pass nil.
            var offsets = ftx_message_offsets_t()
            var hif = hashIF
            _ = ftx_message_decode(&msg, &hif, &text, &offsets)
            let s = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard !s.isEmpty else { continue }
            let c = cands[idx]
            // ftx_decode_candidate leaves status.freq at 0 — Hz from the candidate bin.
            let hz = (Double(mon.min_bin) + Double(c.freq_offset) + Double(c.freq_sub) / freqOSR) / symbol
            // Start of symbol 0: the candidate block plus its sub-block. Each STFT frame is
            // two symbols long (freq_osr 2) and ends at the block's sub-block boundary, so a
            // frame is centered one symbol earlier than its end — the symbol it matches
            // starts `startCorrection` symbols before the block index.
            let start = (Double(c.time_offset) + Double(c.time_sub) / timeOSR - startCorrection) * symbol
            var tones = [UInt8](repeating: 0, count: Int(FT4_NN))
            withUnsafeMutablePointer(to: &msg.payload) { pl in
                pl.withMemoryRebound(to: UInt8.self, capacity: Int(FTX_PAYLOAD_LENGTH_BYTES)) { bytes in
                    tones.withUnsafeMutableBufferPointer { tb in ft4_encode(bytes, tb.baseAddress) }
                }
            }
            let report = measuredSNR(mon.wf, c, noiseFloorDb: noiseDb)
            result.decodes.append(Decode(text: s, snr: report, freq: hz, dt: start - nominalStart,
                                         start: start, tones: tones, hash: msg.hash, pass: pass))
        }
        return result
    }

    /// Symbols between a candidate's block index and its true start (see `singlePass`);
    /// verified offline against synthesized FT4 at known starts (error < 5 ms).
    static let startCorrection = 1.0

    // MARK: Waveform rebuild + subtraction

    /// FT4 GFSK instantaneous phase (radians, wrapped) for `tones` at `f0`, one value per
    /// sample over the whole message. BT = 1.0 Gaussian frequency pulse spanning three
    /// symbols, with the first/last tone extended past the ends (as FT4 transmitters do).
    static func gfskPhase(tones: [UInt8], rate: Double, f0: Double, extraHz: Double = 0) -> [Float] {
        let symbol = Double(FT4_SYMBOL_PERIOD)
        let sps = max(1, Int((rate * symbol).rounded()))
        let nsym = tones.count
        guard nsym > 0 else { return [] }
        // Frequency pulse sampled over 3 symbols (centered on the middle one).
        let bt = 1.0
        let c = Double.pi * (2.0 / log(2.0)).squareRoot()
        var pulse = [Double](repeating: 0, count: 3 * sps)
        for i in 0..<(3 * sps) {
            let t = Double(i) / Double(sps) - 1.5
            pulse[i] = 0.5 * (erf(c * bt * (t + 0.5)) - erf(c * bt * (t - 0.5)))
        }
        // Frequency deviation (in tone-spacing units) per sample.
        let total = nsym * sps
        var dev = [Double](repeating: 0, count: total)
        for k in -1...nsym {
            let tone = Double(tones[min(nsym - 1, max(0, k))])
            guard tone != 0 else { continue }
            let first = (k - 1) * sps           // pulse starts one symbol before symbol k
            for j in 0..<(3 * sps) {
                let n = first + j
                if n >= 0 && n < total { dev[n] += tone * pulse[j] }
            }
        }
        let spacing = 1.0 / symbol
        var out = [Float](repeating: 0, count: total)
        var phase = 0.0
        let k = 2.0 * Double.pi / rate
        for n in 0..<total {
            out[n] = Float(phase)
            phase += k * (f0 + extraHz + spacing * dev[n])
            if phase > Double.pi { phase -= 2 * Double.pi }
        }
        return out
    }

    /// Subtract one decoded FT4 signal from `x` (see the file header for the method).
    static func subtract(_ x: inout [Float], rate: Double, tones: [UInt8], f0: Double, start: Double) {
        let sps = max(1, Int((rate * Double(FT4_SYMBOL_PERIOD)).rounded()))
        let phase = gfskPhase(tones: tones, rate: rate, f0: f0)
        let total = phase.count
        guard total > 0 else { return }
        var re = [Float](repeating: 0, count: total), im = [Float](repeating: 0, count: total)
        sincos(phase, &im, &re)
        let n0 = Int((start * rate).rounded())

        // Per-symbol complex correlation of x with the reference at start offset d.
        func symbolSums(_ d: Int, stride: Int) -> [(Double, Double)] {
            var sums = [(Double, Double)](repeating: (0, 0), count: tones.count)
            x.withUnsafeBufferPointer { xp in
                for k in 0..<tones.count {
                    var sr = 0.0, si = 0.0
                    var i = k * sps
                    let end = (k + 1) * sps
                    while i < end {
                        let n = n0 + d + i
                        if n >= 0 && n < xp.count {
                            let v = Double(xp[n])
                            sr += v * Double(re[i]); si -= v * Double(im[i])
                        }
                        i += stride
                    }
                    sums[k] = (sr, si)
                }
            }
            return sums
        }
        // Start refinement: the candidate grid is half a symbol, so search ±⅓ symbol for
        // the offset with the most per-symbol (noncoherent) energy.
        let reach = sps / 3, step = max(1, sps / 48), stride = max(1, Int(rate / 12_000))
        var bestD = 0, bestE = -1.0
        var d = -reach
        while d <= reach {
            let e = symbolSums(d, stride: stride).reduce(0) { $0 + $1.0 * $1.0 + $1.1 * $1.1 }
            if e > bestE { bestE = e; bestD = d }
            d += step
        }
        // Frequency refinement from the symbol-to-symbol phase advance (unambiguous within
        // ±½ tone spacing; the decode's frequency grid is ¼ tone).
        let s = symbolSums(bestD, stride: stride)
        var ar = 0.0, ai = 0.0
        for k in 1..<s.count {
            let (r1, i1) = s[k], (r0, i0) = s[k - 1]
            ar += r1 * r0 + i1 * i0; ai += i1 * r0 - r1 * i0
        }
        let df = atan2(ai, ar) / (2 * Double.pi * Double(sps) / rate)
        let refined = abs(df) > 0.05 && df.isFinite ? gfskPhase(tones: tones, rate: rate, f0: f0, extraHz: df) : phase
        if refined.count == total, abs(df) > 0.05 { sincos(refined, &im, &re) }

        // Mix down: z = x·e^{-jφ}; moving-average over one symbol = local LS amplitude.
        let base = n0 + bestD
        var zr = [Double](repeating: 0, count: total + 1), zi = [Double](repeating: 0, count: total + 1)
        var cnt = [Int](repeating: 0, count: total + 1)
        for i in 0..<total {
            let n = base + i
            var r = 0.0, q = 0.0, c = 0
            if n >= 0 && n < x.count {
                let v = Double(x[n]); r = v * Double(re[i]); q = -v * Double(im[i]); c = 1
            }
            zr[i + 1] = zr[i] + r; zi[i + 1] = zi[i] + q; cnt[i + 1] = cnt[i] + c
        }
        let half = sps / 2
        for i in 0..<total {
            let n = base + i
            guard n >= 0 && n < x.count else { continue }
            let lo = max(0, i - half), hi = min(total, i + half + 1)
            let m = cnt[hi] - cnt[lo]
            guard m > 0 else { continue }
            let cr = (zr[hi] - zr[lo]) / Double(m), ci = (zi[hi] - zi[lo]) / Double(m)
            // s = 2·Re{c·e^{jφ}}
            x[n] -= Float(2 * (cr * Double(re[i]) - ci * Double(im[i])))
        }
    }

    /// Vectorized sin/cos of a phase array (Accelerate vForce).
    private static func sincos(_ phase: [Float], _ s: inout [Float], _ c: inout [Float]) {
        var n = Int32(phase.count)
        phase.withUnsafeBufferPointer { p in
            s.withUnsafeMutableBufferPointer { sp in
                c.withUnsafeMutableBufferPointer { cp in
                    vvsincosf(sp.baseAddress!, cp.baseAddress!, p.baseAddress!, &n)
                }
            }
        }
    }

    // MARK: SNR

    /// Noise floor (dB), a low percentile of the waterfall magnitudes — but computed ONLY
    /// over the SSB audio passband (~300–2700 Hz), not the full 100–3600 Hz monitor range.
    /// The filter skirts outside the passband are near-silent; including them dragged a
    /// whole-spectrum percentile ~10–20 dB below the true floor, which inflated every SNR
    /// (the "reports read high" bug). Restricting to the passband tracks the real floor, so
    /// the 2500 Hz-referenced report lands close to WSJT-X. The innermost mag dimension is
    /// the frequency bin (width `num_bins`), so `index % num_bins` recovers the bin.
    static func waterfallNoiseFloorDb(_ wf: ftx_waterfall_t, minBin: Int, symbolPeriod: Double) -> Float {
        guard let mag = wf.mag, wf.num_blocks > 0, wf.block_stride > 0, wf.num_bins > 0, symbolPeriod > 0 else { return -110 }
        let numBins = Int(wf.num_bins)
        let total = Int(wf.num_blocks) * Int(wf.block_stride)
        // bin = freq·symbolPeriod − minBin (inverse of the decode's freq formula).
        let kLo = max(0, Int(300.0 * symbolPeriod) - minBin)
        let kHi = min(numBins - 1, Int(2700.0 * symbolPeriod) - minBin)
        var hist = [Int](repeating: 0, count: 256)
        var counted = 0
        if kHi > kLo {
            var i = 0
            while i < total {
                let bin = i % numBins
                if bin >= kLo && bin <= kHi { hist[Int(mag[i])] += 1; counted += 1 }
                i += 1
            }
        }
        // Fallback to the whole array if the band came out empty (unexpected geometry).
        if counted == 0 { for i in 0..<total { hist[Int(mag[i])] += 1 }; counted = total }
        let target = Int(Double(counted) * 0.30)
        var cum = 0, floorByte = 0
        for v in 0..<256 { cum += hist[v]; if cum >= target { floorByte = v; break } }
        return Float(floorByte) * 0.5 - 120.0        // ft8_lib byte → dB
    }

    /// Real per-candidate SNR from the existing waterfall (no extra FFT): the median
    /// over symbols of the strongest tone-bin magnitude near the candidate, minus the
    /// noise floor, referenced to the standard 2500 Hz noise bandwidth.
    static func measuredSNR(_ wf: ftx_waterfall_t, _ cand: ftx_candidate_t, noiseFloorDb: Float) -> Int {
        guard let mag = wf.mag else { return 0 }
        let nb = Int(wf.num_blocks), bins = Int(wf.num_bins), stride = Int(wf.block_stride)
        let fsub = Int(cand.freq_sub), foff = Int(cand.freq_offset)
        let lo = max(0, foff - 1), hi = min(bins - 1, foff + 7)   // spans FT4's 4 tones
        guard nb > 0, hi >= lo else { return 0 }
        var sig = [Float](); sig.reserveCapacity(nb)
        for b in 0..<nb {
            let base = b * stride + fsub * bins                    // time_sub 0
            var m: UInt8 = 0
            var bin = lo
            while bin <= hi { let v = mag[base + bin]; if v > m { m = v }; bin += 1 }
            sig.append(Float(m) * 0.5 - 120.0)
        }
        sig.sort()
        let sigDb = sig[sig.count / 2]
        // Bin BW ≈ 1/(symbol_period·freq_osr) ≈ 10.4 Hz for FT4 → 10·log10(2500/10.4) ≈ 24 dB.
        return max(-24, min(30, Int((sigDb - noiseFloorDb - 24.0).rounded())))
    }
}

// ===========================================================================
//  FT4CallsignHashes — ft8_lib callsign-hash memory
//
//  FT4/FT8 send non-standard and compound calls (PJ4/K1ABC, SM/R1CR) as 22/12/10-bit
//  hashes in most messages; the receiver shows them as `<...>` unless it has seen the
//  full call before. ft8_lib asks the host through `ftx_callsign_hash_interface_t`:
//  `save_hash` for every call it packs or unpacks, `lookup_hash` to resolve a hash.
//
//  The C callbacks are plain function pointers (no captured context), so they reach a
//  single global store guarded by a lock — decodes run on the slot queue while encodes
//  run on the main actor. Remembered: up to 150 non-standard/compound calls (persisted
//  between sessions), a session-only ring of recent standard calls (a type-4 message
//  hashes the standard partner call), our own call, and up to 50 recent log calls.
// ===========================================================================

final class FT4CallsignHashes: @unchecked Sendable {
    static let shared = FT4CallsignHashes()

    static let nonStandardCap = 150
    static let standardCap = 150
    static let logCap = 50

    private let lock = NSLock()
    private var nonStandard: [String] = []     // persisted, newest last
    private var standard: [String] = []        // session only, newest last
    private var logCalls: [String] = []        // preloaded from the QSO log
    private var myCall = ""
    private var byHash: [UInt32: String] = [:] // n22 → call (rebuilt lazily after a change)
    /// The lists changed since `byHash` was built. ft8_lib saves every call it unpacks, so
    /// rebuilding eagerly re-hashed ~350 calls per decoded message; now it's once per lookup
    /// burst at most.
    private var hashesStale = false

    init(persist: Bool = true) {
        self.persist = persist
        if persist {
            nonStandard = Array((UserDefaults.standard.stringArray(forKey: FT4Settings.hashedCallsKey) ?? [])
                .compactMap(Self.clean).suffix(Self.nonStandardCap))
        }
        rebuild()
    }
    private let persist: Bool

    /// The C interface handed to `ftx_message_decode` / `ftx_message_encode`. The closures
    /// capture nothing (required for `@convention(c)`); they reach `shared`.
    static let cInterface = ftx_callsign_hash_interface_t(
        lookup_hash: { type, hash, out in
            guard let out, let call = FT4CallsignHashes.shared.lookup(type: type, hash: hash) else { return false }
            // ft8_lib's buffer is char[12]: at most 11 characters + NUL.
            let bytes = Array(call.utf8.prefix(11))
            for (i, b) in bytes.enumerated() { out[i] = CChar(bitPattern: b) }
            out[bytes.count] = 0
            return true
        },
        save_hash: { callsign, n22 in
            guard let callsign else { return }
            FT4CallsignHashes.shared.save(String(cString: callsign), n22: n22)
        }
    )

    /// Resolve a 22/12/10-bit hash. Priority: our call, recent non-standard, recent
    /// standard, then log calls — newest first within each, so a short-hash collision
    /// picks the most recently heard station.
    func lookup(type: ftx_callsign_hash_type_t, hash: UInt32) -> String? {
        lock.lock(); defer { lock.unlock() }
        switch type {
        case FTX_CALLSIGN_HASH_22_BITS:
            if hashesStale { rebuild() }
            return byHash[hash & 0x3F_FFFF]
        default:
            let shift: UInt32 = type == FTX_CALLSIGN_HASH_12_BITS ? 10 : 12
            for call in priorityOrder() {
                if let h = Self.hash22(call), h >> shift == hash { return call }
            }
            return nil
        }
    }

    /// Record a call ft8_lib packed/unpacked (from the C callback).
    func save(_ raw: String, n22: UInt32? = nil) {
        guard let call = Self.clean(raw) else { return }
        var snapshot: [String]?
        lock.lock()
        if Self.isStandard(call) {
            if standard.last != call {
                standard.removeAll { $0 == call }; standard.append(call)
                if standard.count > Self.standardCap { standard.removeFirst(standard.count - Self.standardCap) }
                hashesStale = true
            }
        } else if nonStandard.last != call {
            nonStandard.removeAll { $0 == call }; nonStandard.append(call)
            if nonStandard.count > Self.nonStandardCap { nonStandard.removeFirst(nonStandard.count - Self.nonStandardCap) }
            hashesStale = true
            snapshot = nonStandard
        }
        lock.unlock()
        if persist, let snapshot { UserDefaults.standard.set(snapshot, forKey: FT4Settings.hashedCallsKey) }
    }

    /// Our own call (so a station replying with `<OURCALL>` resolves) and the most recent
    /// distinct log calls (newest first in `logCalls`).
    func preload(myCall: String, logCalls calls: [String]) {
        var seen = Set<String>(), picked: [String] = []
        for c in calls {
            guard let call = Self.clean(c), !seen.contains(call) else { continue }
            seen.insert(call); picked.append(call)
            if picked.count == Self.logCap { break }
        }
        lock.lock()
        self.myCall = Self.clean(myCall) ?? ""
        logCalls = picked.reversed()            // newest last, like the other lists
        rebuild()
        lock.unlock()
    }

    /// Every remembered call, highest priority first. Caller holds the lock.
    private func priorityOrder() -> [String] {
        (myCall.isEmpty ? [] : [myCall]) + nonStandard.reversed() + standard.reversed() + logCalls.reversed()
    }

    /// Caller holds the lock. Lower-priority entries are inserted first so higher ones win.
    private func rebuild() {
        var map: [UInt32: String] = [:]
        for call in priorityOrder().reversed() { if let h = Self.hash22(call) { map[h] = call } }
        byHash = map
        hashesStale = false
    }

    /// Uppercased, bracket-free call in ft8_lib's hash alphabet (A–Z 0–9 /), 3–11 chars.
    static func clean(_ raw: String) -> String? {
        var s = raw.uppercased().trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("<") && s.hasSuffix(">") { s = String(s.dropFirst().dropLast()) }
        guard (3...11).contains(s.count), s != "...",
              s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "/") }) else { return nil }
        return s
    }

    /// A standard call (ft8_lib's basecall: 1–2 char prefix, a digit, 1–3 letter suffix;
    /// /P and /R suffixes allowed) — everything else is "non-standard/compound".
    static func isStandard(_ call: String) -> Bool {
        var base = call
        if base.hasSuffix("/P") || base.hasSuffix("/R") { base.removeLast(2) }
        guard !base.contains("/") else { return false }
        let c = Array(base)
        guard (3...6).contains(c.count) else { return false }
        // The area digit is the last digit (position 2 or 3); the 1–2 character prefix
        // before it needs a letter, and the suffix after it is 1–3 letters.
        guard let d = c.lastIndex(where: { $0.isNumber }), d >= 1, d <= 2 else { return false }
        let suffix = c[(d + 1)...]
        return (1...3).contains(suffix.count) && suffix.allSatisfy { $0.isLetter }
            && c[..<d].contains { $0.isLetter }
    }

    /// ft8_lib's 22-bit callsign hash (message.c `save_callsign`): the call as base-38
    /// digits over " 0-9A-Z/", right-padded with spaces to 11, times 47055833459, top 22
    /// bits of the 64-bit product.
    static func hash22(_ call: String) -> UInt32? {
        var n58: UInt64 = 0
        var count = 0
        for ch in call.utf8.prefix(11) {
            let j: UInt64
            switch ch {
            case 0x20: j = 0
            case 0x30...0x39: j = UInt64(ch - 0x30) + 1
            case 0x41...0x5A: j = UInt64(ch - 0x41) + 11
            case 0x2F: j = 37
            default: return nil
            }
            n58 = n58 &* 38 &+ j
            count += 1
        }
        while count < 11 { n58 = n58 &* 38; count += 1 }
        return UInt32((47_055_833_459 &* n58) >> (64 - 22)) & 0x3F_FFFF
    }
}

// ===========================================================================
//  PSKReporter — reception-report upload (opt-in)
//
//  Sends FT4 reception reports (spots) to PSKReporter over UDP using its IPFIX wire
//  format, byte-compatible with WSJT-X's implementation. Each datagram carries the
//  receiver (options) template + the sender template + one receiver-info record + a
//  batch of sender spots. Templates are included in every datagram so the message is
//  self-contained (PSKReporter tolerates repeated templates).
//
//  Reporting is OPT-IN (Settings → PSKReporter). We only upload when the operator has
//  turned it on and set their callsign + grid. The reported frequency is the absolute
//  downlink RF (Doppler-corrected downlink dial from CAT, or the transponder downlink
//  center) plus the decode's audio offset.
//
//  Wire format reference: pskreporter.info/pskdev.html and WSJT-X Network/PSKReporter.cpp.
// ===========================================================================

/// Settings keys for PSKReporter (opt-in).
enum PSKReporterSettings {
    static let enabledKey = "orbitdeck.pskreporter.enabled"
}

/// Rate limit for the FT4 call alert: at most one alert per slot (the main decode and the
/// subtraction pass report the same slot twice), and the same caller at most once every
/// `partnerCooldown` seconds, so a running exchange (report, RR73, 73) doesn't chime on
/// every reply. Pure and unit-tested.
struct FT4CallAlertLimiter: Sendable {
    static let partnerCooldown: TimeInterval = 120
    private var lastSlot = Int.min
    private var lastByCaller: [String: Date] = [:]

    /// Whether to alert for `callers` heard in `slot` (records the alert when true).
    mutating func shouldAlert(callers: [String], slot: Int, now: Date) -> Bool {
        guard slot != lastSlot else { return false }
        let fresh = Set(callers.map { $0.uppercased() }).filter { call in
            lastByCaller[call].map { now.timeIntervalSince($0) >= Self.partnerCooldown } ?? true
        }
        guard !fresh.isEmpty else { return false }
        lastSlot = slot
        for call in fresh { lastByCaller[call] = now }
        lastByCaller = lastByCaller.filter { now.timeIntervalSince($0.value) < Self.partnerCooldown }
        return true
    }
}

/// FT4 settings.
enum FT4Settings {
    /// Command the rig's DATA sub-mode (USB-D/LSB-D) while FT4 runs so audio uses the
    /// ACC/USB data port. Default on; operators feeding audio via the mic/headphone jack
    /// can turn it off. Only affects data-capable CI-V rigs.
    static let dataModeKey = "orbitdeck.ft4.dataMode"
    /// Automatically refine the per-satellite transponder calibration from our own decoded
    /// FT4 signal (full duplex). Opt-in — it edits the saved calibration for the satellite.
    static let autoCalibrateKey = "orbitdeck.ft4.autoCalibrate"
    /// Wait-and-pounce targets (free text: calls/grids) and whether pounce is armed.
    static let pounceTargetsKey = "orbitdeck.ft4.pounceTargets"
    /// Callsigns never auto-answered while calling CQ ([String]).
    static let cqBlockListKey = "orbitdeck.ft4.cqBlockList"
    /// Remembered non-standard/compound callsigns for ft8_lib hash resolution ([String]).
    static let hashedCallsKey = "orbitdeck.ft4.hashedCalls"
    /// TX watchdog on/off (Bool, default on) and its time in minutes (Int 2–15, default 6).
    static let watchdogKey = "orbitdeck.ft4.txWatchdog"
    static let watchdogMinutesKey = "orbitdeck.ft4.txWatchdogMinutes"
    /// Waterfall slot-boundary lines with UTC labels (Bool, default on).
    static let waterfallSlotLinesKey = "orbitdeck.ft4.waterfallSlotLines"
    /// Waterfall visible history in seconds (Int: 12 / 24 / 48, default 12).
    static let waterfallSecondsKey = "orbitdeck.ft4.waterfallSeconds"
    /// Drop decodes with |DT| > 1.5 s (Bool, default on).
    static let dtFilterKey = "orbitdeck.ft4.dtFilter"
    /// Signal subtraction + extra decode passes (Bool, default on).
    static let subtractionKey = "orbitdeck.ft4.subtraction"
    /// Band Activity filter (String: "all" / "me").
    static let decodeFilterKey = "orbitdeck.ft4.decodeFilter"
    /// Mark stations already in the log (String: `WorkedIndex.Scope` raw value, default "off").
    static let workedBeforeKey = "orbitdeck.ft4.workedBefore"
    /// Play a short sound when a decode calls my callsign (Bool, default off).
    static let callAlertKey = "orbitdeck.ft4.callAlert"
    /// Wait after CAT PTT keys before the TX audio starts (Int ms 0–1000, default 0).
    static let txAudioDelayKey = "orbitdeck.ft4.txAudioDelayMs"

    /// A stored Bool, or `default` when the key was never written.
    static func bool(_ key: String, default def: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? def
    }
    /// A stored Int clamped to `range`, or `default` when missing.
    static func int(_ key: String, default def: Int, in range: ClosedRange<Int>) -> Int {
        guard let v = UserDefaults.standard.object(forKey: key) as? Int else { return def }
        return min(range.upperBound, max(range.lowerBound, v))
    }
}

/// One reception report.
struct PSKSpot {
    let call: String        // decoded sender callsign (their DE)
    let grid: String        // their grid, if the message carried one ("" otherwise)
    let freqHz: Int64       // absolute RF of the received signal (downlink RF + audio offset)
    let snr: Int            // measured SNR (dB)
    let mode: String        // "FT4"
    let when: Date          // slot start (UTC)
}

@MainActor
final class PSKReporter {
    static let host = "report.pskreporter.info"
    static let port: UInt16 = 4739
    private static let enterprise: UInt32 = 30351   // PSKReporter IANA enterprise number

    private let receiverCall: String
    private let receiverGrid: String
    private let software: String
    private let antenna: String

    private var queued: [PSKSpot] = []
    private var sequence: UInt32 = 0
    private let observationID: UInt32

    /// True only when we have the minimum required receiver identity.
    var isConfigured: Bool { !receiverCall.isEmpty && !receiverGrid.isEmpty }

    init(receiverCall: String, receiverGrid: String, software: String, antenna: String = "") {
        self.receiverCall = receiverCall.uppercased()
        self.receiverGrid = receiverGrid
        self.software = software
        self.antenna = antenna
        self.observationID = UInt32.random(in: 1...UInt32.max)
    }

    /// Queue a spot for the next flush. Ignores empty/own calls and unknown frequency.
    func enqueue(_ spot: PSKSpot) {
        guard isConfigured, !spot.call.isEmpty, spot.freqHz > 0 else { return }
        queued.append(spot)
    }

    /// Build one datagram from the queued spots and send it, then clear the queue.
    func flush() {
        guard isConfigured, !queued.isEmpty else { return }
        let spots = queued
        queued.removeAll(keepingCapacity: true)
        sequence &+= 1
        let datagram = buildDatagram(spots: spots, sequence: sequence)
        ODLog.shared.log("pskreporter: sending \(spots.count) spot(s), \(datagram.count) bytes", category: "psk")
        send(datagram)
    }

    /// Flush anything remaining (call when FT4 stops).
    func stop() { flush() }

    // MARK: Datagram assembly

    private func buildDatagram(spots: [PSKSpot], sequence: UInt32) -> Data {
        var body = [UInt8]()
        body.append(contentsOf: receiverTemplate())
        body.append(contentsOf: senderTemplate())
        body.append(contentsOf: receiverDataSet())
        body.append(contentsOf: senderDataSet(spots))

        // 16-byte IPFIX message header, with the total length back-patched.
        var msg = [UInt8]()
        appendU16(&msg, 0x000A)                       // version
        appendU16(&msg, 0)                            // length placeholder
        appendU32(&msg, UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))  // export time
        appendU32(&msg, sequence)                     // sequence number
        appendU32(&msg, observationID)                // random observation domain id
        msg.append(contentsOf: body)
        let total = UInt16(truncatingIfNeeded: msg.count)
        msg[2] = UInt8(total >> 8); msg[3] = UInt8(total & 0xFF)
        return Data(msg)
    }

    /// Receiver (options) template: set id 3, template 0x50E2, 4 enterprise fields.
    private func receiverTemplate() -> [UInt8] {
        var s = [UInt8]()
        appendU16(&s, 0x0003)          // options template set id
        appendU16(&s, 0)               // length placeholder
        appendU16(&s, 0x50E2)          // template id
        appendU16(&s, 4)               // field count
        appendU16(&s, 0)               // scope field count
        appendField(&s, 0x8002, 0xFFFF)   // receiverCallsign (variable)
        appendField(&s, 0x8004, 0xFFFF)   // receiverLocator
        appendField(&s, 0x8008, 0xFFFF)   // decodingSoftware
        appendField(&s, 0x8009, 0xFFFF)   // antennaInformation
        return finalizeSet(&s)
    }

    /// Sender template: set id 2, template 0x50E3, 7 fields.
    private func senderTemplate() -> [UInt8] {
        var s = [UInt8]()
        appendU16(&s, 0x0002)          // template set id
        appendU16(&s, 0)               // length placeholder
        appendU16(&s, 0x50E3)          // template id
        appendU16(&s, 7)               // field count
        appendField(&s, 0x8001, 0xFFFF)   // senderCallsign (variable)
        appendField(&s, 0x8005, 5)        // frequency, 5 bytes
        appendField(&s, 0x8006, 1)        // sNR, 1 byte
        appendField(&s, 0x800A, 0xFFFF)   // mode (variable)
        appendField(&s, 0x8003, 0xFFFF)   // senderLocator (variable)
        appendField(&s, 0x800B, 1)        // informationSource, 1 byte
        appendU16(&s, 150)                // dateTimeSeconds (standard element)
        appendU16(&s, 4)                  //   length 4
        return finalizeSet(&s)
    }

    private func receiverDataSet() -> [UInt8] {
        var s = [UInt8]()
        appendU16(&s, 0x50E2)          // set id = receiver template id
        appendU16(&s, 0)               // length placeholder
        appendString(&s, receiverCall)
        appendString(&s, receiverGrid)
        appendString(&s, software)
        appendString(&s, antenna)
        return finalizeSet(&s)
    }

    private func senderDataSet(_ spots: [PSKSpot]) -> [UInt8] {
        var s = [UInt8]()
        appendU16(&s, 0x50E3)          // set id = sender template id
        appendU16(&s, 0)               // length placeholder
        for spot in spots {
            appendString(&s, spot.call)
            appendU40(&s, UInt64(max(0, spot.freqHz)))
            s.append(UInt8(bitPattern: Int8(clamping: spot.snr)))
            appendString(&s, spot.mode)
            appendString(&s, spot.grid)
            s.append(1)                // informationSource = 1 (automatically extracted)
            appendU32(&s, UInt32(truncatingIfNeeded: Int(spot.when.timeIntervalSince1970)))
        }
        return finalizeSet(&s)
    }

    // MARK: byte helpers

    private func appendU16(_ b: inout [UInt8], _ v: UInt16) {
        b.append(UInt8(v >> 8)); b.append(UInt8(v & 0xFF))
    }
    private func appendU32(_ b: inout [UInt8], _ v: UInt32) {
        b.append(UInt8((v >> 24) & 0xFF)); b.append(UInt8((v >> 16) & 0xFF))
        b.append(UInt8((v >> 8) & 0xFF)); b.append(UInt8(v & 0xFF))
    }
    /// 5-byte big-endian (the PSKReporter frequency field width).
    private func appendU40(_ b: inout [UInt8], _ v: UInt64) {
        b.append(UInt8((v >> 32) & 0xFF)); b.append(UInt8((v >> 24) & 0xFF))
        b.append(UInt8((v >> 16) & 0xFF)); b.append(UInt8((v >> 8) & 0xFF)); b.append(UInt8(v & 0xFF))
    }
    /// IPFIX enterprise field specifier: id (enterprise bit already set) + length + enterprise number.
    private func appendField(_ b: inout [UInt8], _ id: UInt16, _ length: UInt16) {
        appendU16(&b, id); appendU16(&b, length); appendU32(&b, Self.enterprise)
    }
    /// Length-prefixed UTF-8 string (1-byte length, max 254 bytes).
    private func appendString(_ b: inout [UInt8], _ s: String) {
        let bytes = Array(s.utf8.prefix(254))
        b.append(UInt8(bytes.count))
        b.append(contentsOf: bytes)
    }
    /// Back-patch the set's length field and pad the set to a 4-byte boundary
    /// (padding is counted in the length, per IPFIX).
    private func finalizeSet(_ s: inout [UInt8]) -> [UInt8] {
        let pad = (4 - s.count % 4) % 4
        for _ in 0..<pad { s.append(0) }
        let len = UInt16(truncatingIfNeeded: s.count)
        s[2] = UInt8(len >> 8); s[3] = UInt8(len & 0xFF)
        return s
    }

    // MARK: UDP send

    private func send(_ data: Data) {
        let conn = NWConnection(host: NWEndpoint.Host(Self.host),
                                port: NWEndpoint.Port(rawValue: Self.port)!,
                                using: .udp)
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                conn.send(content: data, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            case .failed, .cancelled:
                conn.cancel()
            default:
                break
            }
        }
        conn.start(queue: DispatchQueue.global(qos: .utility))
    }
}

// ###########################################################################
//  PACKET / APRS (protocol, modem and engine)
//
//  Kept in this file (rather than its own) because new source files have to be
//  added to the Xcode target by hand; this file is already in the target.
// ###########################################################################

// ===========================================================================
//  AX25.swift — AX.25 UI framing, FCS, KISS and APRS (pure, testable)
//
//  Written from the public specifications: AX.25 Link Access Protocol v2.2,
//  the KISS TNC protocol (Chepponis & Karn, 1987) and the APRS Protocol
//  Reference 1.0.1 (+ the Mic-E chapter). OscarWatch (AGPL) was consulted only as
//  a behavioral reference; no code was taken from it.
// ===========================================================================

// MARK: - FCS (CRC-16/X.25)

enum AX25FCS {
    /// CRC-16/X.25: reflected polynomial 0x8408, init 0xFFFF, final XOR 0xFFFF.
    /// Sent low byte first after the frame. ("123456789" → 0x906E.)
    nonisolated static func compute<S: Sequence>(_ bytes: S) -> UInt16 where S.Element == UInt8 {
        var crc: UInt16 = 0xFFFF
        for b in bytes {
            crc ^= UInt16(b)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x8408 : crc >> 1
            }
        }
        return crc ^ 0xFFFF
    }
}

// MARK: - Address

/// One AX.25 address (callsign + SSID). `repeated` is the H bit on a digipeater
/// field ("has been repeated", shown as `*`).
struct AX25Address: Equatable, Hashable, Sendable, CustomStringConvertible {
    var call: String
    var ssid: Int
    var repeated = false

    init(call: String, ssid: Int = 0, repeated: Bool = false) {
        self.call = String(call.uppercased().prefix(6))
        self.ssid = max(0, min(15, ssid))
        self.repeated = repeated
    }

    /// Parse "N8HM", "N8HM-7" or "WIDE2-1*".
    init?(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespaces).uppercased()
        var rep = false
        if t.hasSuffix("*") { rep = true; t.removeLast() }
        let parts = t.split(separator: "-", maxSplits: 1).map(String.init)
        guard let call = parts.first, !call.isEmpty, call.count <= 6,
              call.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        var ssid = 0
        if parts.count == 2 {
            guard let s = Int(parts[1]), (0...15).contains(s) else { return nil }
            ssid = s
        }
        self.init(call: call, ssid: ssid, repeated: rep)
    }

    var description: String { ssid == 0 ? call : "\(call)-\(ssid)" }

    /// 7-byte address field: callsign shifted left one bit, space padded; then the
    /// SSID byte `C/H 1 1 S S S S last`.
    nonisolated func encoded(last: Bool, highBit: Bool) -> [UInt8] {
        var out = [UInt8](repeating: 0x40, count: 6)           // ' ' << 1
        for (i, ch) in call.utf8.prefix(6).enumerated() { out[i] = ch << 1 }
        var s: UInt8 = 0x60 | UInt8(ssid & 0x0F) << 1
        if highBit { s |= 0x80 }
        if last { s |= 0x01 }
        out.append(s)
        return out
    }

    nonisolated static func decode(_ b: ArraySlice<UInt8>) -> (address: AX25Address, highBit: Bool, last: Bool)? {
        guard b.count >= 7 else { return nil }
        let s = b.startIndex
        var call = ""
        for i in 0..<6 {
            let c = b[s + i] >> 1
            guard c >= 0x20, c < 0x7F else { return nil }
            if c != 0x20 { call.append(Character(UnicodeScalar(c))) }
        }
        guard !call.isEmpty else { return nil }
        let ssidByte = b[s + 6]
        let high = ssidByte & 0x80 != 0
        return (AX25Address(call: call, ssid: Int((ssidByte >> 1) & 0x0F), repeated: high), high, ssidByte & 0x01 != 0)
    }
}

// MARK: - Frame

/// An AX.25 frame (UI frames are what APRS and satellite digipeaters use).
struct AX25Frame: Equatable, Sendable {
    var destination: AX25Address
    var source: AX25Address
    var digipeaters: [AX25Address] = []
    var control: UInt8 = 0x03          // UI
    var pid: UInt8? = 0xF0             // no layer 3
    var info: [UInt8] = []

    var isUI: Bool { control & 0xEF == 0x03 }
    var infoText: String { String(decoding: info, as: UTF8.self) }

    /// Address + control + PID + info (no FCS). Destination carries the command C bit
    /// (AX.25 v2 command frame); digipeaters carry their H bit.
    nonisolated func encoded() -> [UInt8] {
        var out: [UInt8] = []
        out += destination.encoded(last: false, highBit: true)
        out += source.encoded(last: digipeaters.isEmpty, highBit: false)
        for (i, d) in digipeaters.enumerated() {
            out += d.encoded(last: i == digipeaters.count - 1, highBit: d.repeated)
        }
        out.append(control)
        if let pid { out.append(pid) }
        out += info
        return out
    }

    /// Parse address + control + PID + info (FCS already stripped).
    nonisolated static func decode(_ bytes: [UInt8]) -> AX25Frame? {
        guard bytes.count >= 15 else { return nil }
        var addresses: [AX25Address] = []
        var i = 0
        while true {
            guard i + 7 <= bytes.count, addresses.count < 10,
                  let a = AX25Address.decode(bytes[i..<(i + 7)]) else { return nil }
            addresses.append(a.address)
            i += 7
            if a.last { break }
        }
        guard addresses.count >= 2, i < bytes.count else { return nil }
        let control = bytes[i]; i += 1
        // I frames and UI frames carry a PID; S/U (other than UI) frames don't.
        var pid: UInt8?
        if control & 0x01 == 0 || control & 0xEF == 0x03 {
            guard i < bytes.count else { return nil }
            pid = bytes[i]; i += 1
        }
        var dest = addresses[0], src = addresses[1]
        dest.repeated = false; src.repeated = false       // C bits, not "repeated"
        return AX25Frame(destination: dest, source: src, digipeaters: Array(addresses.dropFirst(2)),
                         control: control, pid: pid, info: Array(bytes[i...]))
    }

    /// TNC2 monitor format: `SRC>DST,DIGI1,DIGI2*:info`, the `*` on the last digipeater
    /// that has repeated the frame.
    var monitorText: String {
        let printable = String(info.map { (0x20..<0x7F).contains($0) || $0 >= 0x80 ? Character(UnicodeScalar($0)) : "." })
        let text = String(data: Data(info), encoding: .utf8) ?? printable
        return "\(tnc2Header):\(text.replacingOccurrences(of: "\r", with: " "))"
    }

    /// The digipeater that repeated the frame last (where TNC2 puts the `*`).
    var repeatingDigiIndex: Int? { digipeaters.lastIndex { $0.repeated } }

    /// The via path as TNC2 writes it: `*` after the last digipeater that repeated it.
    var pathText: [String] {
        let last = repeatingDigiIndex
        return digipeaters.enumerated().map { i, d in d.description + (i == last ? "*" : "") }
    }

    /// `SRC>DEST,DIGI1,DIGI2*`.
    var tnc2Header: String {
        "\(source)>" + ([destination.description] + pathText).joined(separator: ",")
    }

    /// True when a digipeater has repeated this frame (it came back through the bird).
    var wasDigipeated: Bool { digipeaters.contains { $0.repeated } }
}

// MARK: - KISS

/// KISS TNC framing: `FEND <type> <escaped data> FEND`, type = port << 4 | command.
enum KISS {
    static let fend: UInt8 = 0xC0, fesc: UInt8 = 0xDB, tfend: UInt8 = 0xDC, tfesc: UInt8 = 0xDD

    nonisolated static func encode(_ payload: [UInt8], port: UInt8 = 0, command: UInt8 = 0) -> [UInt8] {
        var out: [UInt8] = [fend, (port & 0x0F) << 4 | (command & 0x0F)]
        for b in payload {
            switch b {
            case fend: out += [fesc, tfend]
            case fesc: out += [fesc, tfesc]
            default: out.append(b)
            }
        }
        out.append(fend)
        return out
    }

    /// Streaming decoder: feed bytes as they arrive, get complete frames out.
    struct Decoder {
        private var buffer: [UInt8] = []
        private var inFrame = false
        private var escaped = false

        init() {}

        mutating func feed(_ bytes: [UInt8]) -> [(port: UInt8, command: UInt8, data: [UInt8])] {
            var frames: [(UInt8, UInt8, [UInt8])] = []
            for b in bytes {
                if b == KISS.fend {
                    if inFrame, let type = buffer.first {
                        frames.append((type >> 4, type & 0x0F, Array(buffer.dropFirst())))
                    }
                    buffer.removeAll(keepingCapacity: true); inFrame = true; escaped = false
                    continue
                }
                guard inFrame else { continue }
                if escaped {
                    buffer.append(b == KISS.tfend ? KISS.fend : (b == KISS.tfesc ? KISS.fesc : b))
                    escaped = false
                } else if b == KISS.fesc {
                    escaped = true
                } else {
                    buffer.append(b)
                }
                if buffer.count > 1024 { buffer.removeAll(); inFrame = false }   // runaway guard
            }
            // An empty frame (FEND FEND) carries no type byte and is skipped above.
            return frames.filter { !$0.2.isEmpty || $0.1 != 0 }.map { (port: $0.0, command: $0.1, data: $0.2) }
        }
    }
}

// MARK: - APRS

/// A parsed APRS information field.
struct APRSPacket: Equatable, Sendable {
    enum Kind: String, Sendable { case position, message, ack, reject, status, micE, telemetry, object, item, weather, other }
    var kind: Kind
    var latitude: Double?
    var longitude: Double?
    var symbolTable: Character?
    var symbolCode: Character?
    var comment = ""
    var addressee = ""
    var text = ""
    var messageID: String?
    /// `/A=nnnnnn` altitude in feet, when present in the comment.
    var altitudeFeet: Int?
    /// Maidenhead grid when the station sent one (`[FM18]` beacons).
    var grid: String?
    /// `;` object or `)` item name.
    var objectName: String?
    /// The object or item was killed (`_` in place of `*` / `!`).
    var killed = false
    /// Positionless (`_`) weather, or the weather in a weather-station position.
    var weather: APRSWeather?
    /// Third-party traffic (`}`): the inner packet's source, destination and path.
    /// The rest of this packet describes the inner packet.
    var thirdPartySource: String?
    var thirdPartyDestination: String?
    var thirdPartyPath: [String] = []

    /// A bulletin or announcement (`:BLNx     :`).
    var isBulletin: Bool { kind == .message && addressee.uppercased().hasPrefix("BLN") }
}

/// An APRS weather report (APRS 1.0.1 ch. 12). Missing fields (`...` or spaces) are nil.
struct APRSWeather: Equatable, Sendable {
    var windDirection: Int?
    var windSpeedMph: Int?
    var gustMph: Int?
    var temperatureF: Int?
    /// Rain in hundredths of an inch: last hour, last 24 hours, since midnight.
    var rain1h: Int?
    var rain24h: Int?
    var rainMidnight: Int?
    /// Percent (h00 = 100 %).
    var humidity: Int?
    /// Barometric pressure in tenths of a millibar (hPa).
    var pressureTenths: Int?
    /// Solar radiation, W/m².
    var luminosity: Int?
    /// Text after the weather fields (weather-station software, comment).
    var remainder = ""

    var isEmpty: Bool {
        [windDirection, windSpeedMph, gustMph, temperatureF, rain1h, rain24h, rainMidnight,
         humidity, pressureTenths, luminosity].allSatisfy { $0 == nil }
    }

    /// Parse weather fields. Positions carry the wind as a leading `DDD/SSS`; the
    /// positionless form uses `cDDD sSSS` (in positions `s` is snowfall, ignored).
    nonisolated static func parse(_ text: String, positionless: Bool) -> APRSWeather? {
        let c = Array(text)
        var w = APRSWeather()
        var i = 0
        func number(_ s: ArraySlice<Character>) -> Int? {
            let t = String(s).trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, t.allSatisfy({ $0.isNumber || $0 == "-" }) else { return nil }
            return Int(t)
        }
        if !positionless, c.count >= 7, c[3] == "/" {
            let dirOK = c[0..<3].allSatisfy { $0.isNumber || $0 == "." || $0 == " " }
            let spdOK = c[4..<7].allSatisfy { $0.isNumber || $0 == "." || $0 == " " }
            guard dirOK && spdOK else { return nil }
            w.windDirection = number(c[0..<3]); w.windSpeedMph = number(c[4..<7])
            i = 7
        }
        let widths: [Character: Int] = ["c": 3, "s": 3, "g": 3, "t": 3, "r": 3, "p": 3, "P": 3,
                                        "h": 2, "b": 5, "L": 3, "l": 3, "#": 3]
        while i < c.count, let width = widths[c[i]], i + width < c.count {
            let field = c[(i + 1)...(i + width)]
            // A field must be digits, a sign, or the "missing" fillers.
            guard field.allSatisfy({ $0.isNumber || $0 == "-" || $0 == "." || $0 == " " }) else { break }
            let v = number(field)
            switch c[i] {
            case "c": w.windDirection = v
            case "s": if positionless { w.windSpeedMph = v }
            case "g": w.gustMph = v
            case "t": w.temperatureF = v
            case "r": w.rain1h = v
            case "p": w.rain24h = v
            case "P": w.rainMidnight = v
            case "h": w.humidity = v.map { $0 == 0 ? 100 : $0 }
            case "b": w.pressureTenths = v
            case "L": w.luminosity = v
            case "l": w.luminosity = v.map { $0 + 1000 }
            default: break
            }
            i += width + 1
        }
        w.remainder = String(c[min(i, c.count)...]).trimmingCharacters(in: .whitespaces)
        return w.isEmpty ? nil : w
    }

    /// "Wind 270° 5 mph G 12 · 72 °F (22.2 °C) · 45 % · 1013.2 hPa · rain 0.12 in/1 h".
    var summary: String {
        var parts: [String] = []
        if windDirection != nil || windSpeedMph != nil {
            var s = String(localized: "Wind")
            if let d = windDirection { s += " \(d)°" }
            if let v = windSpeedMph { s += " \(v) mph" }
            if let g = gustMph { s += " G \(g)" }
            parts.append(s)
        } else if let g = gustMph {
            parts.append(String(localized: "Gust \(g) mph"))
        }
        if let t = temperatureF { parts.append(String(format: "%d °F (%.1f °C)", t, (Double(t) - 32) * 5 / 9)) }
        if let h = humidity { parts.append("\(h) %") }
        if let p = pressureTenths { parts.append(String(format: "%.1f hPa", Double(p) / 10)) }
        if let r = rain1h { parts.append(String(format: String(localized: "rain %.2f in/1 h"), Double(r) / 100)) }
        else if let r = rain24h { parts.append(String(format: String(localized: "rain %.2f in/24 h"), Double(r) / 100)) }
        else if let r = rainMidnight { parts.append(String(format: String(localized: "rain %.2f in today"), Double(r) / 100)) }
        if let l = luminosity { parts.append("\(l) W/m²") }
        return parts.joined(separator: " · ")
    }
}

enum APRS {
    /// Uncompressed position, no timestamp, messaging capable (`=`):
    /// `=DDMM.mmN/DDDMM.mmW`code comment.
    /// `ambiguity` (0–4) blanks that many trailing minute digits with spaces, per the
    /// APRS spec: 1 ≈ 185 m, 2 ≈ 1.85 km, 3 ≈ 18.5 km, 4 ≈ 111 km. Truncated, not rounded.
    nonisolated static func position(latitude: Double, longitude: Double, symbolTable: Character = "/",
                                     symbolCode: Character = "`", comment: String = "", ambiguity: Int = 0) -> String {
        let lat = abs(latitude), lon = abs(longitude)
        let latDeg = Int(lat), lonDeg = Int(lon)
        let latMin = (lat - Double(latDeg)) * 60, lonMin = (lon - Double(lonDeg)) * 60
        // Hundredths of a minute: rounded for an exact position; truncated when digits
        // are blanked (so ambiguity never rounds into the next square), with a small
        // tolerance for floating-point error (38.9° must give 54.00', not 53.99').
        func hundredths(_ m: Double) -> Int {
            min(5999, ambiguity > 0 ? Int(m * 100 + 1e-6) : Int((m * 100).rounded()))
        }
        let latH = hundredths(latMin), lonH = hundredths(lonMin)
        var latStr = String(format: "%02d%02d.%02d", latDeg, latH / 100, latH % 100)
        var lonStr = String(format: "%03d%02d.%02d", lonDeg, lonH / 100, lonH % 100)
        let blank = max(0, min(4, ambiguity))
        if blank > 0 {
            func mask(_ s: String) -> String {
                var chars = Array(s), remaining = blank, i = chars.count - 1
                while remaining > 0, i >= 0 {
                    if chars[i] != "." { chars[i] = " "; remaining -= 1 }
                    i -= 1
                }
                return String(chars)
            }
            latStr = mask(latStr); lonStr = mask(lonStr)
        }
        return "=\(latStr)\(latitude >= 0 ? "N" : "S")\(symbolTable)\(lonStr)\(longitude >= 0 ? "E" : "W")\(symbolCode)\(comment)"
    }

    /// Message: `:ADDRESSEE:text{id` (addressee padded to 9, text ≤ 67 characters).
    nonisolated static func message(to addressee: String, text: String, id: String? = nil) -> String {
        let addr = String(addressee.uppercased().prefix(9)).padding(toLength: 9, withPad: " ", startingAt: 0)
        // `{`, `|` and `~` are reserved in message text.
        let clean = String(text.filter { $0 != "{" && $0 != "|" && $0 != "~" }.prefix(67))
        return ":\(addr):\(clean)" + (id.map { "{\($0)" } ?? "")
    }

    nonisolated static func ack(to addressee: String, id: String) -> String {
        let addr = String(addressee.uppercased().prefix(9)).padding(toLength: 9, withPad: " ", startingAt: 0)
        return ":\(addr):ack\(id)"
    }

    nonisolated static func status(_ text: String) -> String { ">\(text.prefix(62))" }

    /// Parse an information field. `destination` is needed for Mic-E (the latitude
    /// rides in the destination callsign).
    nonisolated static func parse(_ info: String, destination: String = "", depth: Int = 0) -> APRSPacket {
        guard let dti = info.first else { return APRSPacket(kind: .other) }
        let body = Array(info.dropFirst())
        switch dti {
        case ";":
            return parseObject(body) ?? APRSPacket(kind: .other, comment: info)
        case ")":
            return parseItem(body) ?? APRSPacket(kind: .other, comment: info)
        case "_":
            // Positionless weather: `_MMDDHHMM` timestamp, then the fields.
            guard body.count > 8, let wx = APRSWeather.parse(String(body.dropFirst(8)), positionless: true) else {
                return APRSPacket(kind: .other, comment: info)
            }
            return APRSPacket(kind: .weather, comment: wx.remainder, weather: wx)
        case "}":
            return parseThirdParty(String(body), depth: depth) ?? APRSPacket(kind: .other, comment: info)
        case "!", "=":
            return parsePosition(body) ?? APRSPacket(kind: .other, comment: info)
        case "/", "@":
            // 7-character timestamp, then a position.
            guard body.count > 7 else { return APRSPacket(kind: .other, comment: info) }
            return parsePosition(Array(body.dropFirst(7))) ?? APRSPacket(kind: .other, comment: info)
        case ":":
            return parseMessage(body) ?? APRSPacket(kind: .other, comment: info)
        case ">":
            return APRSPacket(kind: .status, comment: String(body))
        case "`", "'":
            return parseMicE(body, destination: destination) ?? APRSPacket(kind: .other, comment: info)
        case "[":
            // Maidenhead beacon: [FM18]comment
            if let close = info.firstIndex(of: "]") {
                let grid = String(info[info.index(after: info.startIndex)..<close]).uppercased()
                if PacketText.isGrid(grid), let ll = PacketText.gridCenter(grid) {
                    return APRSPacket(kind: .position, latitude: ll.latitude, longitude: ll.longitude,
                                      comment: String(info[info.index(after: close)...]), grid: grid)
                }
            }
            return APRSPacket(kind: .other, comment: info)
        case "T" where info.hasPrefix("T#"):
            return APRSPacket(kind: .telemetry, comment: info)
        default:
            // APRS allows a '!' position up to 40 characters into the field.
            if let bang = info.prefix(41).firstIndex(of: "!"), bang != info.startIndex,
               var p = parsePosition(Array(info[info.index(after: bang)...])) {
                p.comment = String(info[..<bang]) + " " + p.comment
                return p
            }
            return APRSPacket(kind: .other, comment: info)
        }
    }

    /// `/A=001234` (feet) anywhere in a comment.
    nonisolated static func altitudeFeet(in comment: String) -> Int? {
        guard let r = comment.range(of: "/A=") else { return nil }
        let digits = comment[r.upperBound...].prefix(7).prefix { $0.isNumber || $0 == "-" }
        return Int(digits)
    }

    /// Object: `NAME_____*DDHHMMz<position>` (9-character name; `_` instead of `*` = killed).
    private nonisolated static func parseObject(_ c: [Character]) -> APRSPacket? {
        guard c.count >= 17 + 13, c[9] == "*" || c[9] == "_" else { return nil }
        let name = String(c[0..<9]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, var p = parsePosition(Array(c.dropFirst(17))) else { return nil }
        p.kind = .object; p.objectName = name; p.killed = c[9] == "_"
        return p
    }

    /// Item: `NAME!<position>` (3–9 character name ended by `!`, or `_` when killed).
    private nonisolated static func parseItem(_ c: [Character]) -> APRSPacket? {
        guard c.count >= 4,
              let end = (3..<min(c.count, 10)).first(where: { c[$0] == "!" || c[$0] == "_" }) else { return nil }
        let name = String(c[0..<end]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, var p = parsePosition(Array(c.dropFirst(end + 1))) else { return nil }
        p.kind = .item; p.objectName = name; p.killed = c[end] == "_"
        return p
    }

    /// Third-party traffic `}SRC>DEST,PATH:info`: the inner packet, parsed, with its
    /// header kept. Nested third-party headers aren't unwrapped again.
    private nonisolated static func parseThirdParty(_ s: String, depth: Int) -> APRSPacket? {
        guard depth == 0, let colon = s.firstIndex(of: ":") else { return nil }
        let header = s[..<colon]
        guard let gt = header.firstIndex(of: ">") else { return nil }
        let source = String(header[..<gt]).uppercased()
        let fields = header[header.index(after: gt)...].split(separator: ",").map(String.init)
        guard AX25Address(source) != nil, let dest = fields.first, !dest.isEmpty else { return nil }
        var p = parse(String(s[s.index(after: colon)...]), destination: dest, depth: depth + 1)
        p.thirdPartySource = source
        p.thirdPartyDestination = dest
        p.thirdPartyPath = Array(fields.dropFirst())
        return p
    }

    private nonisolated static func parsePosition(_ c: [Character]) -> APRSPacket? {
        guard var p = parseBarePosition(c) else { return nil }
        // Weather station symbol: the comment starts with the weather fields.
        if p.symbolCode == "_", let wx = APRSWeather.parse(p.comment, positionless: false) {
            p.weather = wx
            p.comment = wx.remainder
        }
        return p
    }

    private nonisolated static func parseBarePosition(_ c: [Character]) -> APRSPacket? {
        // Uncompressed: DDMM.mmN T DDDMM.mmW C (19 characters).
        if c.count >= 19, c[0].isNumber {
            guard let lat = dm(String(c[0..<7]), degDigits: 2, hemi: c[7], pos: "N", neg: "S"),
                  let lon = dm(String(c[9..<17]), degDigits: 3, hemi: c[17], pos: "E", neg: "W") else { return nil }
            let comment = String(c.dropFirst(19))
            return APRSPacket(kind: .position, latitude: lat, longitude: lon, symbolTable: c[8],
                              symbolCode: c[18], comment: comment, altitudeFeet: altitudeFeet(in: comment))
        }
        // Compressed: T YYYY XXXX C cs T (13 characters, base-91).
        if c.count >= 13 {
            func b91(_ s: ArraySlice<Character>) -> Double? {
                var v = 0
                for ch in s {
                    guard let a = ch.asciiValue, (33...124).contains(a) else { return nil }
                    v = v * 91 + Int(a) - 33
                }
                return Double(v)
            }
            guard let y = b91(c[1..<5]), let x = b91(c[5..<9]) else { return nil }
            return APRSPacket(kind: .position, latitude: 90 - y / 380926, longitude: -180 + x / 190463,
                              symbolTable: c[0], symbolCode: c[9], comment: String(c.dropFirst(13)))
        }
        return nil
    }

    /// "DDMM.mm" + hemisphere → signed degrees (spaces = position ambiguity → 0).
    private nonisolated static func dm(_ s: String, degDigits: Int, hemi: Character, pos: Character, neg: Character) -> Double? {
        let t = s.replacingOccurrences(of: " ", with: "0")
        guard t.count == degDigits + 5, let deg = Double(t.prefix(degDigits)), let min = Double(t.dropFirst(degDigits)),
              hemi == pos || hemi == neg, min < 60 else { return nil }
        let v = deg + min / 60
        return hemi == neg ? -v : v
    }

    private nonisolated static func parseMessage(_ c: [Character]) -> APRSPacket? {
        guard c.count >= 10, c[9] == ":" else { return nil }
        let addressee = String(c[0..<9]).trimmingCharacters(in: .whitespaces)
        var text = String(c.dropFirst(10))
        if text.hasPrefix("ack") { return APRSPacket(kind: .ack, addressee: addressee, messageID: String(text.dropFirst(3))) }
        if text.hasPrefix("rej") { return APRSPacket(kind: .reject, addressee: addressee, messageID: String(text.dropFirst(3))) }
        var id: String?
        if let brace = text.lastIndex(of: "{") {
            // "{id" or the reply-ack form "{id}ackid".
            let raw = text[text.index(after: brace)...]
            id = String(raw.split(separator: "}").first ?? "")
            text = String(text[..<brace])
        }
        return APRSPacket(kind: .message, addressee: addressee, text: text, messageID: (id?.isEmpty ?? true) ? nil : id)
    }

    /// Mic-E (APRS 1.0.1 ch. 10): latitude digits + N/S, longitude offset and E/W in
    /// the destination callsign; longitude degrees/minutes in the info bytes.
    private nonisolated static func parseMicE(_ c: [Character], destination: String) -> APRSPacket? {
        let dest = Array(destination.uppercased().prefix(6))
        guard dest.count == 6, c.count >= 8 else { return nil }
        var digits: [Int] = []
        for ch in dest {
            switch ch {
            case "0"..."9": digits.append(Int(String(ch))!)
            case "A"..."J": digits.append(Int(ch.asciiValue! - 65))
            case "P"..."Y": digits.append(Int(ch.asciiValue! - 80))
            case "K", "L", "Z": digits.append(0)     // ambiguity / space
            default: return nil
            }
        }
        let north = ("P"..."Z").contains(dest[3])
        let lonOffset = ("P"..."Z").contains(dest[4]) ? 100 : 0
        let west = ("P"..."Z").contains(dest[5])
        let latDeg = Double(digits[0] * 10 + digits[1])
        let latMin = Double(digits[2] * 10 + digits[3]) + Double(digits[4] * 10 + digits[5]) / 100
        var lat = latDeg + latMin / 60
        if !north { lat = -lat }

        func v(_ i: Int) -> Int? { c[i].asciiValue.map { Int($0) - 28 } }
        guard var d = v(0), var m = v(1), let h = v(2) else { return nil }
        d += lonOffset
        if (180...189).contains(d) { d -= 80 } else if (190...199).contains(d) { d -= 190 }
        if m >= 60 { m -= 60 }
        var lon = Double(d) + (Double(m) + Double(h) / 100) / 60
        if west { lon = -lon }
        guard abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return APRSPacket(kind: .micE, latitude: lat, longitude: lon, symbolTable: c[7], symbolCode: c[6],
                          comment: String(c.dropFirst(8)))
    }
}

// ===========================================================================
//  AFSKModem.swift — Bell 202 1200-baud AFSK modem + HDLC (pure, testable)
//
//  The classic AX.25 packet physical layer: HDLC frames (0x7E flags, zero-bit
//  stuffing, FCS) sent LSB first, NRZI encoded (a 0 bit toggles the tone, a 1 bit
//  keeps it), as Bell 202 tones: mark 1200 Hz, space 2200 Hz, 1200 baud.
//
//  Receiver: one-bit-long quadrature correlators at mark and space give tone
//  energies; a bank of slicers compares them with different space-tone weights
//  (FM de-emphasis tilts the two tones by several dB depending on the radio, so a
//  single fixed comparison misses frames), each with its own digital PLL clock
//  recovery and HDLC decoder. Duplicate frames from the bank are dropped. Written
//  from the Bell 202 / AX.25 specifications.
// ===========================================================================

// MARK: - Text heuristics (UISS-style free text)

/// Pulls grids, signal reports and QSO tokens out of free text such as
/// "CQ FM18", "N8HM FM18 599" or "R73" — what plain-text (UISS) operators send.
enum PacketText {
    nonisolated static func isGrid(_ s: String) -> Bool {
        let c = Array(s.uppercased())
        guard c.count == 4 || c.count == 6 else { return false }
        guard ("A"..."R").contains(c[0]), ("A"..."R").contains(c[1]), c[2].isNumber, c[3].isNumber else { return false }
        if c.count == 6 { return ("A"..."X").contains(c[4]) && ("A"..."X").contains(c[5]) }
        return s.uppercased() != "RR73"
    }

    /// Center of a 4- or 6-character Maidenhead locator.
    nonisolated static func gridCenter(_ grid: String) -> (latitude: Double, longitude: Double)? {
        let c = Array(grid.uppercased()).compactMap(\.asciiValue).map(Int.init)
        guard isGrid(grid), c.count >= 4 else { return nil }
        var lon = Double(c[0] - 65) * 20 - 180 + Double(c[2] - 48) * 2
        var lat = Double(c[1] - 65) * 10 - 90 + Double(c[3] - 48)
        if c.count == 6 {
            lon += Double(c[4] - 65) * (2.0 / 24) + 1.0 / 24
            lat += Double(c[5] - 65) * (1.0 / 24) + 0.5 / 24
        } else {
            lon += 1; lat += 0.5
        }
        return (lat, lon)
    }

    nonisolated static func words(_ text: String) -> [String] {
        text.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "/" && $0 != "-" }).map(String.init)
    }

    /// First grid in the text (4 or 6 characters, not "RR73").
    nonisolated static func grid(in text: String) -> String? { words(text).first { isGrid($0) } }

    /// A signal report (5x / 5xx), with a leading roger "R" stripped ("R599" → "599").
    nonisolated static func report(in text: String) -> String? {
        for w in words(text) {
            let t = w.hasPrefix("R") && w.count >= 3 ? String(w.dropFirst()) : w
            if t.count == 2 || t.count == 3, t.first == "5", t.dropFirst().allSatisfy({ ("1"..."9").contains($0) }) { return t }
        }
        return nil
    }

    nonisolated static func isRoger(_ text: String) -> Bool {
        words(text).contains { ["R", "RR", "RRR", "R73", "RR73", "ROGER", "QSL"].contains($0) || ($0.hasPrefix("R") && report(in: String($0.dropFirst())) != nil) }
    }

    nonisolated static func isSignOff(_ text: String) -> Bool {
        words(text).contains { ["73", "R73", "RR73", "TU", "TNX", "TKS", "LOGGED"].contains($0) }
    }

    nonisolated static func isCQ(_ text: String) -> Bool { words(text).first == "CQ" }

    /// "W1AW-6" → "W1AW".
    nonisolated static func baseCall(_ call: String) -> String {
        String(call.uppercased().split(separator: "-").first ?? "")
    }

    /// Whether the text names the station (with or without an SSID).
    nonisolated static func mentions(_ call: String, in text: String) -> Bool {
        let base = baseCall(call)
        return !base.isEmpty && words(text).contains { baseCall($0) == base }
    }
}

// MARK: - QSO detection

/// Detects a completed two-way packet exchange, for automatic logging. A QSO
/// is complete when we've sent a station something that names it (an APRS
/// message or ack to it, a UISS frame addressed to it, or its call in our
/// text), it has sent something that names us, and each side evidently copied
/// the other: its frame came after ours, or ours came back digipeated after its.
/// Both halves must fall within `window` (one pass).
struct PacketQSOTracker {
    struct Contact {
        var heardMeAt: Date?
        var sentToAt: Date?
        var digipeatedAt: Date?
        /// The report it sent us, and the one we sent it (plain-text QSOs).
        var reportReceived: String?
        var reportSent: String?
        var completed = false
    }

    var window: TimeInterval = 20 * 60
    private(set) var contacts: [String: Contact] = [:]   // keyed by base call

    /// A frame from `station`. Returns the contact when this completes the QSO.
    mutating func heard(from station: String, mentioningMe: Bool, text: String, at date: Date) -> Contact? {
        guard mentioningMe else { return nil }
        let key = PacketText.baseCall(station)
        var c = fresh(key, at: date)
        c.heardMeAt = date
        if let r = PacketText.report(in: text) { c.reportReceived = r }
        contacts[key] = c
        return complete(key)
    }

    /// We sent a frame naming `station`.
    mutating func sent(to station: String, text: String, at date: Date) {
        let key = PacketText.baseCall(station)
        guard !key.isEmpty else { return }
        var c = fresh(key, at: date)
        c.sentToAt = date
        if let r = PacketText.report(in: text) { c.reportSent = r }
        contacts[key] = c
    }

    /// Our frame naming `station` came back through the digipeater.
    mutating func digipeated(to station: String, at date: Date) -> Contact? {
        let key = PacketText.baseCall(station)
        guard var c = contacts[key], c.sentToAt != nil else { return nil }
        c.digipeatedAt = date
        contacts[key] = c
        return complete(key)
    }

    /// The contact, restarted if its last activity is older than the window (so the
    /// same station can be worked again on a later pass).
    private func fresh(_ key: String, at date: Date) -> Contact {
        guard let c = contacts[key] else { return Contact() }
        let last = [c.heardMeAt, c.sentToAt, c.digipeatedAt].compactMap { $0 }.max() ?? date
        return date.timeIntervalSince(last) > window ? Contact() : c
    }

    private mutating func complete(_ key: String) -> Contact? {
        guard var c = contacts[key], !c.completed,
              let heard = c.heardMeAt, let sent = c.sentToAt,
              abs(heard.timeIntervalSince(sent)) <= window else { return nil }
        // They named us after our send, or our send reached the satellite after
        // they had named us.
        let confirmed = heard > sent || (c.digipeatedAt.map { $0 >= sent && $0 >= heard } ?? false)
        guard confirmed else { return nil }
        c.completed = true
        contacts[key] = c
        return c
    }
}

// MARK: - HDLC

enum HDLC {
    /// Frame bytes (without FCS) → the NRZI tone sequence (true = mark) including
    /// `preambleFlags` leading flags and `postambleFlags` trailing ones.
    nonisolated static func encode(_ frame: [UInt8], preambleFlags: Int, postambleFlags: Int = 3) -> [Bool] {
        let fcs = AX25FCS.compute(frame)
        let body = frame + [UInt8(fcs & 0xFF), UInt8(fcs >> 8)]
        var bits: [Bool] = []
        bits.reserveCapacity((body.count + preambleFlags + postambleFlags) * 10)
        func flag() { for i in 0..<8 { bits.append((0x7E >> i) & 1 == 1) } }
        for _ in 0..<max(1, preambleFlags) { flag() }
        var ones = 0
        for byte in body {
            for i in 0..<8 {
                let bit = (byte >> i) & 1 == 1
                bits.append(bit)
                if bit {
                    ones += 1
                    if ones == 5 { bits.append(false); ones = 0 }   // zero-bit stuffing
                } else {
                    ones = 0
                }
            }
        }
        for _ in 0..<max(1, postambleFlags) { flag() }
        // NRZI: 0 → change tone, 1 → keep.
        var level = true
        return bits.map { bit in
            if !bit { level.toggle() }
            return level
        }
    }

    /// Streaming HDLC receiver: feed one demodulated tone decision per bit (true =
    /// mark); complete frames with a good FCS come out without the FCS.
    struct Decoder {
        private var lastLevel = false
        private var history: UInt32 = 0       // recent raw (NRZI-decoded) bits, newest in bit 0
        private var collecting = false
        private var byteAcc: UInt16 = 0x80
        private var bytes: [UInt8] = []
        /// True while inside a frame (after a flag, before abort/end) — used for DCD.
        private(set) var inFrame = false

        init() {}

        mutating func push(level: Bool) -> [UInt8]? {
            let bit: UInt32 = level == lastLevel ? 1 : 0
            lastLevel = level
            history = (history << 1) | bit
            var out: [UInt8]?
            if history & 0xFF == 0x7E {                    // flag 01111110
                if collecting, bytes.count >= 17, Self.fcsOK(bytes) {
                    out = Array(bytes.dropLast(2))
                }
                collecting = true; inFrame = true
                bytes.removeAll(keepingCapacity: true); byteAcc = 0x80
                return out
            }
            if history & 0x7F == 0x7F {                    // seven ones: abort / idle
                collecting = false; inFrame = false
                return nil
            }
            guard collecting else { return nil }
            if history & 0x3F == 0x3E { return nil }       // stuffed zero after five ones
            if bit == 1 { byteAcc |= 0x100 }
            let complete = byteAcc & 1 == 1
            byteAcc >>= 1
            if complete {
                bytes.append(UInt8(truncatingIfNeeded: byteAcc))
                byteAcc = 0x80
                if bytes.count > 400 { collecting = false; inFrame = false }   // runaway
            }
            return nil
        }

        private static func fcsOK(_ b: [UInt8]) -> Bool {
            let n = b.count
            let fcs = AX25FCS.compute(b[0..<(n - 2)])
            return b[n - 2] == UInt8(fcs & 0xFF) && b[n - 1] == UInt8(fcs >> 8)
        }
    }
}

// MARK: - Modulator

enum AFSKModulator {
    static let markHz = 1200.0, spaceHz = 2200.0, baud = 1200.0

    /// Phase-continuous Bell 202 audio for an NRZI tone sequence.
    nonisolated static func modulate(_ tones: [Bool], sampleRate: Double, amplitude: Float = 0.5) -> [Float] {
        let samplesPerBit = sampleRate / baud
        var out: [Float] = []
        out.reserveCapacity(Int(Double(tones.count) * samplesPerBit) + 2)
        var phase = 0.0
        var clock = 0.0
        for tone in tones {
            let step = 2 * Double.pi * (tone ? markHz : spaceHz) / sampleRate
            clock += samplesPerBit
            while clock >= 1 {
                out.append(Float(sin(phase)) * amplitude)
                phase += step
                if phase > 2 * Double.pi { phase -= 2 * Double.pi }
                clock -= 1
            }
        }
        return out
    }

    /// A complete transmission: TX-delay flags, frame, tail flags, as audio.
    nonisolated static func transmission(_ frame: AX25Frame, sampleRate: Double, txDelayMs: Int, amplitude: Float = 0.5) -> [Float] {
        let flags = max(4, Int((Double(txDelayMs) / 1000 * baud / 8).rounded()))
        return modulate(HDLC.encode(frame.encoded(), preambleFlags: flags), sampleRate: sampleRate, amplitude: amplitude)
    }
}

// MARK: - Demodulator

/// Streaming Bell 202 demodulator. Not thread-safe: feed it from one queue.
///
/// Front end: band-pass (900 Hz high-pass, 2700 Hz low-pass), then decimation to
/// ~12–16 kHz so the decoder bank stays cheap. Bank: one-bit quadrature
/// correlators for mark/space at the nominal tones and, optionally, at tone
/// offsets of ±175/±350 Hz (a mistuned or Doppler-shifted FM receiver moves both
/// tones), each feeding slicers with different space-tone weights (FM de-emphasis
/// tilts the tones by several dB), each slicer with its own DPLL and HDLC decoder.
/// Duplicate frames from the bank are dropped.
final class AFSKDemodulator {
    let inputRate: Double
    private let rate: Double          // after decimation
    private let decimation: Int
    private var decimPhase = 0
    private var hp: Biquad, lp: Biquad, lp2: Biquad

    private final class Correlator {
        let window: Int
        var markPhasor = (re: 1.0, im: 0.0), spacePhasor = (re: 1.0, im: 0.0)
        let markStep: (re: Double, im: Double), spaceStep: (re: Double, im: Double)
        var ring: [(mi: Double, mq: Double, si: Double, sq: Double)]
        var index = 0
        var sum = (mi: 0.0, mq: 0.0, si: 0.0, sq: 0.0)
        var renorm = 0
        init(rate: Double, offset: Double) {
            window = max(4, Int((rate / 1200).rounded()))
            ring = Array(repeating: (0, 0, 0, 0), count: window)
            let wm = 2 * Double.pi * (1200 + offset) / rate, ws = 2 * Double.pi * (2200 + offset) / rate
            markStep = (cos(wm), sin(wm)); spaceStep = (cos(ws), sin(ws))
        }
        /// Feed one sample; returns (mark energy, space energy) over the last bit.
        func push(_ x: Double) -> (Double, Double) {
            let mi = x * markPhasor.re, mq = x * markPhasor.im
            let si = x * spacePhasor.re, sq = x * spacePhasor.im
            let old = ring[index]
            ring[index] = (mi, mq, si, sq)
            index = (index + 1) % window
            sum.mi += mi - old.mi; sum.mq += mq - old.mq; sum.si += si - old.si; sum.sq += sq - old.sq
            markPhasor = Self.rotate(markPhasor, markStep); spacePhasor = Self.rotate(spacePhasor, spaceStep)
            renorm += 1
            if renorm >= 512 {
                renorm = 0
                markPhasor = Self.normalize(markPhasor); spacePhasor = Self.normalize(spacePhasor)
                sum = ring.reduce(into: (0.0, 0.0, 0.0, 0.0)) { $0.0 += $1.mi; $0.1 += $1.mq; $0.2 += $1.si; $0.3 += $1.sq }
            }
            return (sum.mi * sum.mi + sum.mq * sum.mq, sum.si * sum.si + sum.sq * sum.sq)
        }
        static func rotate(_ a: (re: Double, im: Double), _ b: (re: Double, im: Double)) -> (re: Double, im: Double) {
            (a.re * b.re - a.im * b.im, a.re * b.im + a.im * b.re)
        }
        static func normalize(_ a: (re: Double, im: Double)) -> (re: Double, im: Double) {
            let m = (a.re * a.re + a.im * a.im).squareRoot()
            return m > 0 ? (a.re / m, a.im / m) : (1, 0)
        }
    }

    private struct Slicer {
        let correlator: Int
        let spaceGain2: Double
        var pll = 0.0
        var lastSign = false
        var hdlc = HDLC.Decoder()
    }

    private var correlators: [Correlator]
    private var slicers: [Slicer]
    private let pllStep: Double
    private var recent: [(fcs: UInt16, at: Int)] = []
    private var sampleCount = 0            // at the decimated rate
    private var lastInFrameSample = -1_000_000

    /// Space-tone weights for the slicer bank (covers roughly −6…+6 dB of tilt).
    static let defaultGains: [Double] = [0.5, 0.7, 1.0, 1.4, 2.0]
    /// Tone offsets (Hz) for the optional off-frequency banks.
    static let offsetBanks: [Double] = [-350, -175, 175, 350]

    init(sampleRate: Double, spaceGains: [Double] = AFSKDemodulator.defaultGains, offsetDecoders: Bool = true) {
        inputRate = sampleRate
        let decim = max(1, Int(sampleRate / 12_000))
        let r = sampleRate / Double(decim)
        decimation = decim
        rate = r
        hp = Biquad.highPass(fc: 900, fs: sampleRate)
        lp = Biquad.lowPass(fc: 2700, fs: sampleRate)
        lp2 = Biquad.lowPass(fc: 3000, fs: sampleRate)      // second stage: anti-alias before decimating
        pllStep = 1200 / r
        var offsets: [Double] = [0]
        if offsetDecoders { offsets += Self.offsetBanks }
        let bankCorrelators = offsets.map { Correlator(rate: r, offset: $0) }
        correlators = bankCorrelators
        var bank: [Slicer] = []
        for c in bankCorrelators.indices {
            // The nominal bank gets every gain; offset banks the three central ones.
            let gains = c == 0 ? spaceGains : [0.7, 1.0, 1.4]
            bank += gains.map { Slicer(correlator: c, spaceGain2: $0 * $0) }
        }
        slicers = bank
    }

    /// True if a frame has been in progress within the last ~250 ms (carrier detect,
    /// for half-duplex channel-busy checks).
    var channelBusy: Bool { sampleCount - lastInFrameSample < Int(rate * 0.25) }

    /// Feed audio; returns frames (address…info, FCS checked and removed).
    func process(_ samples: [Float]) -> [AX25Frame] {
        var frames: [AX25Frame] = []
        var energies = [(Double, Double)](repeating: (0, 0), count: correlators.count)
        for s in samples {
            let x = lp2.process(lp.process(hp.process(Double(s))))
            decimPhase += 1
            if decimPhase < decimation { continue }
            decimPhase = 0
            sampleCount += 1
            for c in correlators.indices { energies[c] = correlators[c].push(x) }

            var anyInFrame = false
            for k in slicers.indices {
                let (markE, spaceE) = energies[slicers[k].correlator]
                let mark = markE > spaceE * slicers[k].spaceGain2
                // Digital PLL: sample each bit when the phase wraps; nudge the phase so
                // tone transitions fall halfway between samples.
                if mark != slicers[k].lastSign {
                    slicers[k].lastSign = mark
                    let p = slicers[k].pll
                    slicers[k].pll += (0.5 - p) * (slicers[k].hdlc.inFrame ? 0.15 : 0.4)
                }
                slicers[k].pll += pllStep
                if slicers[k].pll >= 1 {
                    slicers[k].pll -= 1
                    if let bytes = slicers[k].hdlc.push(level: mark), let frame = AX25Frame.decode(bytes) {
                        let fcs = AX25FCS.compute(bytes)
                        recent.removeAll { sampleCount - $0.at > Int(rate) }
                        if !recent.contains(where: { $0.fcs == fcs }) {
                            recent.append((fcs, sampleCount))
                            frames.append(frame)
                        }
                    }
                }
                if slicers[k].hdlc.inFrame { anyInFrame = true }
            }
            if anyInFrame { lastInFrameSample = sampleCount }
        }
        return frames
    }
}

/// Direct-form-I biquad (RBJ cookbook coefficients).
struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    static func highPass(fc: Double, fs: Double, q: Double = 0.707) -> Biquad {
        let w = 2 * Double.pi * fc / fs, alpha = sin(w) / (2 * q), c = cos(w), a0 = 1 + alpha
        var f = Biquad()
        f.b0 = (1 + c) / 2 / a0; f.b1 = -(1 + c) / a0; f.b2 = (1 + c) / 2 / a0
        f.a1 = -2 * c / a0; f.a2 = (1 - alpha) / a0
        return f
    }
    static func lowPass(fc: Double, fs: Double, q: Double = 0.707) -> Biquad {
        let w = 2 * Double.pi * min(fc, fs * 0.45) / fs, alpha = sin(w) / (2 * q), c = cos(w), a0 = 1 + alpha
        var f = Biquad()
        f.b0 = (1 - c) / 2 / a0; f.b1 = (1 - c) / a0; f.b2 = (1 - c) / 2 / a0
        f.a1 = -2 * c / a0; f.a2 = (1 - alpha) / a0
        return f
    }
    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

/// What the packet engine needs from a built-in demodulator (AFSK 1200 or G3RUH 9600).
protocol PacketDemodulator: AnyObject {
    /// True if a frame has been in progress within the last ~250 ms.
    var channelBusy: Bool { get }
    /// Feed audio; returns frames (address…info, FCS checked and removed).
    func process(_ samples: [Float]) -> [AX25Frame]
}

extension AFSKDemodulator: PacketDemodulator {}

// ===========================================================================
//  G3RUH 9600 — K9NG/G3RUH 9600 bps FSK modem (pure, testable)
//
//  Baseband FSK: the HDLC/NRZI bit stream is scrambled with the self-
//  synchronizing polynomial 1 + x^12 + x^17 and sent as a shaped ±1 level that
//  directly frequency-modulates the transmitter (no audio tones). It needs the
//  radio's 9600 data port (flat, DC-coupled-ish discriminator audio in and a
//  direct modulator input out); speaker/mic audio is too filtered to decode.
//
//  Receiver: low-pass, then a bank of slicers whose thresholds track the
//  discriminator's DC offset in different ways (a mistuned FM receiver, e.g.
//  between CAT Doppler steps, shifts the whole baseband up or down), each with
//  its own interpolating DPLL clock recovery, descrambler and HDLC decoder.
//  Duplicate frames from the bank are dropped. The receive path should reach
//  down to ~50 Hz: a steeper or higher high-pass (some sound-card inputs) makes
//  the baseline wander enough to close the eye. Written from the G3RUH/K9NG
//  modem description and the AX.25 specification.
// ===========================================================================

/// K9NG/G3RUH self-synchronizing scrambler, polynomial 1 + x^12 + x^17. Applied to
/// the NRZI line levels (after NRZI on transmit, before NRZI decoding on receive).
/// The descrambler resynchronizes by itself 17 bits into any stream, and an
/// inverted channel only inverts the output — which NRZI ignores — so the
/// receiver doesn't care about the radio's discriminator polarity.
struct G3RUHScrambler {
    private var state: UInt32 = 0          // recent line bits, newest in bit 0

    init() {}

    /// TX: out = in ⊕ out(n−12) ⊕ out(n−17).
    nonisolated mutating func scramble(_ bit: Bool) -> Bool {
        let out = (bit ? 1 : 0) ^ (state >> 11 & 1) ^ (state >> 16 & 1)
        state = state << 1 | out
        return out == 1
    }

    /// RX: out = in ⊕ in(n−12) ⊕ in(n−17).
    nonisolated mutating func descramble(_ bit: Bool) -> Bool {
        let b: UInt32 = bit ? 1 : 0
        let out = b ^ (state >> 11 & 1) ^ (state >> 16 & 1)
        state = state << 1 | b
        return out == 1
    }
}

// MARK: - G3RUH modulator

enum G3RUHModulator {
    static let baud = 9600.0
    /// Raised-cosine roll-off: 50% keeps the occupied audio bandwidth to 7.2 kHz,
    /// inside a 16 kHz (Icom network audio) path's Nyquist limit.
    static let rollOff = 0.5
    /// Pulse length each side of the bit center, in bits.
    static let span = 4

    /// Raised-cosine pulse at `x` bit periods from its center (1 at 0, 0 at other
    /// integer offsets: no intersymbol interference at the bit centers).
    nonisolated static func pulse(_ x: Double) -> Double {
        let sinc = x == 0 ? 1 : sin(Double.pi * x) / (Double.pi * x)
        let d = 1 - (2 * rollOff * x) * (2 * rollOff * x)
        if abs(d) < 1e-9 { return Double.pi / 4 * sin(Double.pi / (2 * rollOff)) / (Double.pi / (2 * rollOff)) }
        return sinc * cos(Double.pi * rollOff * x) / d
    }

    /// Scrambled, pulse-shaped baseband for an NRZI line-level sequence (from
    /// `HDLC.encode`). Random data peaks up to ~1.5 × `amplitude`; clamped to ±1.
    nonisolated static func modulate(_ levels: [Bool], sampleRate: Double, amplitude: Float = 0.5) -> [Float] {
        var scrambler = G3RUHScrambler()
        let symbols = levels.map { scrambler.scramble($0) ? 1.0 : -1.0 }
        let n = Int(Double(symbols.count) * sampleRate / baud)
        var out = [Float](repeating: 0, count: n)
        let bitsPerSample = baud / sampleRate
        for i in 0..<n {
            let t = Double(i) * bitsPerSample            // time in bits; bit k is centered at k + 0.5
            let k0 = Int(t)
            var v = 0.0
            for k in max(0, k0 - span)...min(symbols.count - 1, k0 + span) {
                v += symbols[k] * pulse(t - (Double(k) + 0.5))
            }
            out[i] = max(-1, min(1, Float(v) * amplitude))
        }
        return out
    }

    /// A complete transmission: TX-delay flags, frame, tail flags, as baseband audio.
    nonisolated static func transmission(_ frame: AX25Frame, sampleRate: Double, txDelayMs: Int, amplitude: Float = 0.5) -> [Float] {
        let flags = max(16, Int((Double(txDelayMs) / 1000 * baud / 8).rounded()))
        // A longer tail than AFSK: the receive filters and DPLL need a few bits to
        // push the closing flag through.
        return modulate(HDLC.encode(frame.encoded(), preambleFlags: flags, postambleFlags: 8),
                        sampleRate: sampleRate, amplitude: amplitude)
    }

    /// Scrambled flags for `seconds` — the 9600 test signal for setting deviation.
    nonisolated static func idle(seconds: Double, sampleRate: Double, amplitude: Float = 0.5) -> [Float] {
        let flags = max(1, Int(seconds * baud / 8))
        var bits: [Bool] = []
        bits.reserveCapacity(flags * 8)
        var level = true
        for _ in 0..<flags {
            for i in 0..<8 {
                if (0x7E >> i) & 1 == 0 { level.toggle() }      // NRZI
                bits.append(level)
            }
        }
        return modulate(bits, sampleRate: sampleRate, amplitude: amplitude)
    }
}

// MARK: - G3RUH demodulator

/// Streaming G3RUH 9600 demodulator. Not thread-safe: feed it from one queue.
///
/// Rates below 38.4 kHz (Icom network audio is 16 kHz, under 2 samples per bit)
/// are first interpolated by an integer factor with a windowed-sinc FIR, so the
/// clock recovery has ≥ 4 samples per bit (48 kHz gives 5, 44.1 kHz a non-integer
/// 4.59 — the DPLL doesn't care). The audio then goes to several receive
/// branches, one per `Equalizer`: flat, a high-frequency lift for a data port with
/// a soft top end (or leftover de-emphasis), and a low-frequency restore for an
/// AC-coupled input that sags on long runs. Each branch has a 4-pole low-pass at
/// 6.5 kHz and a slicer bank:
///  • two exponential DC trackers (≈ 8 and ≈ 32 bits), for a slowly drifting offset;
///  • a peak/valley midpoint, which follows a DC step (a CAT Doppler retune) in a
///    few bits, plus the midpoint ± 15% of the eye height for asymmetric eyes.
/// Each slicer's DPLL locates zero crossings by linear interpolation between
/// samples and nudges its phase so crossings fall on bit boundaries; it samples
/// at mid-bit (interpolated), then descrambles and feeds its HDLC decoder.
/// Polarity needs no search: an inverted discriminator inverts the descrambler
/// output, which NRZI decoding ignores. Duplicate frames from the bank are dropped.
final class G3RUHDemodulator: PacketDemodulator {
    /// A receive branch's equalizer.
    enum Equalizer: Equatable, Sendable {
        case flat
        /// Undoes a one-pole low-pass at `hz`: a data port that rolls off early,
        /// or the residual tilt of audio taken after (partial) de-emphasis.
        case lift(hz: Double)
        /// Puts back the low frequencies a one-pole high-pass at `hz` removed (an
        /// AC-coupled input), leaky so a DC offset can't run away.
        case lowRestore(hz: Double)
    }

    static let defaultEqualizers: [Equalizer] = [.flat, .lift(hz: 3000), .lift(hz: 1500), .lowRestore(hz: 150)]

    let inputRate: Double
    private let rate: Double                  // after interpolation
    private let factor: Int
    private let interpTaps: [Double]          // polyphase: tap p + j·factor for phase p
    private var interpHistory: [Double]
    private var interpIndex = 0

    private enum Threshold { case fastMean, slowMean, envelope(Double) }

    private struct Slicer {
        let threshold: Threshold
        var phase = 0.0
        var prev = 0.0
        var scrambler = G3RUHScrambler()
        var hdlc = HDLC.Decoder()
    }

    private final class Branch {
        let equalizer: Equalizer
        // Equalizer coefficients/state.
        let liftPole: Double                  // lift: z-plane pole of the low-pass being undone
        let restoreAlpha: Double, restoreLeak: Double
        var lastInput = 0.0, restoreState = 0.0
        var lp1: Biquad, lp2: Biquad
        var meanFast = 0.0, meanSlow = 0.0
        var hi = 0.0, lo = 0.0
        var slicers: [Slicer]

        init(_ eq: Equalizer, rate: Double) {
            equalizer = eq
            switch eq {
            case .flat:
                liftPole = 0; restoreAlpha = 0; restoreLeak = 0
            case .lift(let hz):
                liftPole = exp(-2 * Double.pi * hz / rate); restoreAlpha = 0; restoreLeak = 0
            case .lowRestore(let hz):
                liftPole = 0
                restoreAlpha = 1 - exp(-2 * Double.pi * hz / rate)
                restoreLeak = restoreAlpha / 8              // DC gain ≈ 9, settles in ~80 bits at 150 Hz
            }
            lp1 = Biquad.lowPass(fc: 6500, fs: rate)
            lp2 = Biquad.lowPass(fc: 6500, fs: rate, q: 0.54)
            slicers = [Threshold.fastMean, .slowMean, .envelope(0), .envelope(0.15), .envelope(-0.15)]
                .map { Slicer(threshold: $0) }
        }

        func equalize(_ x: Double) -> Double {
            switch equalizer {
            case .flat:
                return x
            case .lift:
                // Inverse of y[n] = (1 − p)·x[n] + p·y[n−1].
                let y = (x - liftPole * lastInput) / (1 - liftPole)
                lastInput = x
                return y
            case .lowRestore:
                // Inverse of a one-pole high-pass y = (1 − a)(x − L[n−1]), L tracking x.
                let y = x / (1 - restoreAlpha) + restoreState
                restoreState += (y - restoreState) * restoreAlpha - restoreState * restoreLeak
                return y
            }
        }
    }

    private let branches: [Branch]
    private let step: Double                  // bits per (interpolated) sample
    private let fastDC: Double, slowDC: Double, release: Double
    private var recent: [(fcs: UInt16, at: Int)] = []
    private var sampleCount = 0
    private var lastInFrameSample = -1_000_000

    init(sampleRate: Double, equalizers: [Equalizer] = G3RUHDemodulator.defaultEqualizers) {
        inputRate = sampleRate
        let f = sampleRate < 38_400 ? Int((38_400 / sampleRate).rounded(.up)) : 1
        factor = f
        rate = sampleRate * Double(f)
        // Windowed-sinc interpolator (Blackman, 16 input samples long), cutoff at
        // 0.45 × the input rate, gain `factor` to make up for the zero stuffing.
        let length = 16 * f
        let wc = 0.45 / Double(f)                 // cycles per output sample
        let center = Double(length - 1) / 2
        interpTaps = (0..<length).map { i in
            let x = Double(i) - center
            let sinc = x == 0 ? 2 * wc : sin(2 * Double.pi * wc * x) / (Double.pi * x)
            let w = 0.42 - 0.5 * cos(2 * Double.pi * Double(i) / Double(length - 1))
                + 0.08 * cos(4 * Double.pi * Double(i) / Double(length - 1))
            return sinc * w * Double(f)
        }
        interpHistory = Array(repeating: 0, count: 16)
        step = G3RUHModulator.baud / rate
        let samplesPerBit = rate / G3RUHModulator.baud
        fastDC = 1 / (8 * samplesPerBit)
        slowDC = 1 / (32 * samplesPerBit)
        release = 1 / (24 * samplesPerBit)
        let r = rate
        branches = (equalizers.isEmpty ? [.flat] : equalizers).map { Branch($0, rate: r) }
    }

    var channelBusy: Bool { sampleCount - lastInFrameSample < Int(rate * 0.25) }

    func process(_ samples: [Float]) -> [AX25Frame] {
        var frames: [AX25Frame] = []
        let n = interpHistory.count
        for s in samples {
            if factor == 1 {
                demodulate(Double(s), into: &frames)
                continue
            }
            interpHistory[interpIndex] = Double(s)
            for p in 0..<factor {
                var y = 0.0
                for j in 0..<n {
                    y += interpTaps[p + j * factor] * interpHistory[(interpIndex - j + n) % n]
                }
                demodulate(y, into: &frames)
            }
            interpIndex = (interpIndex + 1) % n
        }
        return frames
    }

    private func demodulate(_ input: Double, into frames: inout [AX25Frame]) {
        sampleCount += 1
        var anyInFrame = false
        for branch in branches {
            if run(branch, input, into: &frames) { anyInFrame = true }
        }
        if anyInFrame { lastInFrameSample = sampleCount }
    }

    /// One sample through one branch; true if any of its slicers is inside a frame.
    private func run(_ b: Branch, _ input: Double, into frames: inout [AX25Frame]) -> Bool {
        let x = b.lp2.process(b.lp1.process(b.equalize(input)))
        b.meanFast += (x - b.meanFast) * fastDC
        b.meanSlow += (x - b.meanSlow) * slowDC
        // Peak/valley: jump out to new extremes, relax toward the signal otherwise.
        b.hi += (x - b.hi) * (x > b.hi ? 0.5 : release)
        b.lo += (x - b.lo) * (x < b.lo ? 0.5 : release)
        let mid = (b.hi + b.lo) / 2, eye = b.hi - b.lo

        var anyInFrame = false
        for k in b.slicers.indices {
            let thr: Double
            switch b.slicers[k].threshold {
            case .fastMean: thr = b.meanFast
            case .slowMean: thr = b.meanSlow
            case .envelope(let bias): thr = mid + bias * eye
            }
            let d = x - thr, prev = b.slicers[k].prev
            let prevPhase = b.slicers[k].phase
            b.slicers[k].phase += step
            if (d >= 0) != (prev >= 0), prev != d {
                // Crossing between the previous and this sample, at fraction f.
                let f = prev / (prev - d)
                var cross = prevPhase + f * step
                cross -= cross.rounded(.down)
                let gain = b.slicers[k].hdlc.inFrame ? 0.12 : 0.3
                b.slicers[k].phase = max(0, b.slicers[k].phase - (cross - 0.5) * gain)
            }
            if b.slicers[k].phase >= 1 {
                b.slicers[k].phase -= 1
                // Mid-bit fell (phase / step) samples ago: interpolate the decision.
                let back = min(1, max(0, b.slicers[k].phase / step))
                let v = d + (prev - d) * back
                let level = b.slicers[k].scrambler.descramble(v >= 0)
                if let bytes = b.slicers[k].hdlc.push(level: level), let frame = AX25Frame.decode(bytes) {
                    let fcs = AX25FCS.compute(bytes)
                    recent.removeAll { sampleCount - $0.at > Int(rate) }
                    if !recent.contains(where: { $0.fcs == fcs }) {
                        recent.append((fcs, sampleCount))
                        frames.append(frame)
                    }
                }
            }
            b.slicers[k].prev = d
            if b.slicers[k].hdlc.inFrame { anyInFrame = true }
        }
        return anyInFrame
    }
}

// ===========================================================================
//  PacketEngine.swift — AX.25 / APRS packet terminal for satellite digipeaters
//
//  Two ways to reach the radio:
//   • Built-in modem: Bell 202 AFSK 1200 over the shared AudioHub capture (USB
//     interface, Icom network audio, or the phone mic as a last resort), keyed by
//     CAT PTT when the radio supports it (VOX otherwise). Half duplex by default:
//     it waits for a clear channel before keying.
//   • KISS TNC over BLE: the BLE KISS TNC API (hessu/aprs-specs), as exposed by the
//     B.B. Link adapter for the Kenwood TH-D74/D75's built-in TNC (the radio itself
//     only speaks Bluetooth Classic, which iOS apps can't open).
//
//  CAT Doppler keeps running underneath: in split-VFO / same-band-hold mode the
//  rig controller holds uplink writes while keyed, so frames go out on frequency.
// ===========================================================================

/// How the compose box's text goes out.
enum PacketMessageFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    /// APRS: CQ/blank "To" → `>status`; a callsign → `:ADDRESSEE:message`.
    case aprs
    /// UISS-style unproto text: AX.25 destination = "To" (CQ by default), info =
    /// the typed text (`N8HM-6>CQ,ARISS:CQ FM18`).
    case plainText
    var id: String { rawValue }
    var label: String { self == .aprs ? "APRS" : "Plain text (UISS)" }
}

/// Which built-in modem a satellite uses.
enum PacketModem: String, Codable, CaseIterable, Identifiable, Sendable {
    /// From the satellite's packet transponder (≥ 4800 baud or "G3RUH"/"9600" → 9600).
    case automatic
    case afsk1200
    case g3ruh9600
    var id: String { rawValue }
    var label: String {
        switch self { case .automatic: "Auto"; case .afsk1200: "1200 AFSK"; case .g3ruh9600: "9600 G3RUH" }
    }
}

/// Per-satellite packet setup (path, message format, modem and minimum elevation).
struct PacketSatelliteProfile: Codable, Equatable, Sendable {
    var path: String
    var format: PacketMessageFormat
    var modem: PacketModem = .automatic
    /// Minimum elevation for sending and beacons on this satellite; nil = the global setting.
    var minElevationDeg: Double?
}

extension PacketSatelliteProfile {
    /// Tolerant: profiles saved before `modem` / `minElevationDeg` existed decode with defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = (try? c.decodeIfPresent(String.self, forKey: .path)) ?? "ARISS"
        format = (try? c.decodeIfPresent(PacketMessageFormat.self, forKey: .format)) ?? .aprs
        modem = (try? c.decodeIfPresent(PacketModem.self, forKey: .modem)) ?? .automatic
        minElevationDeg = (try? c.decodeIfPresent(Double.self, forKey: .minElevationDeg)) ?? nil
    }
}

/// What the timed beacon sends.
enum PacketBeaconContent: String, Codable, CaseIterable, Identifiable, Sendable {
    case position, status, alternate
    var id: String { rawValue }
    var label: String {
        switch self { case .position: "Position"; case .status: "Status text"; case .alternate: "Alternate" }
    }
}

/// How precisely our position is sent (APRS position ambiguity).
enum PacketPositionPrecision: String, Codable, CaseIterable, Identifiable, Sendable {
    case exact, ambiguity1, ambiguity2, ambiguity3, gridCenter
    var id: String { rawValue }
    var label: String {
        switch self {
        case .exact: "Exact"
        case .ambiguity1: "≈ 200 m"
        case .ambiguity2: "≈ 2 km"
        case .ambiguity3: "≈ 20 km"
        case .gridCenter: "Grid square center"
        }
    }
    var ambiguity: Int {
        switch self { case .ambiguity1: 1; case .ambiguity2: 2; case .ambiguity3: 3; default: 0 }
    }
}

enum PacketDuplex: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic, half, full
    var id: String { rawValue }
    var label: String { switch self { case .automatic: "Automatic"; case .half: "Half duplex"; case .full: "Full duplex" } }
}

struct PacketSettings: Codable, Equatable, Sendable {
    enum Transport: String, Codable, CaseIterable, Identifiable, Sendable {
        case builtInModem, bleKISS, tcpKISS
        var id: String { rawValue }
        var label: String {
            switch self { case .builtInModem: "Built-in modem"; case .bleKISS: "BLE KISS"; case .tcpKISS: "KISS TCP" }
        }
        /// A KISS TNC (BLE or TCP): the TNC keys the radio; the phone's audio isn't involved.
        var isKISS: Bool { self != .builtInModem }
    }
    var transport: Transport = .builtInModem
    var ssid = 6                    // -6 is the common SSID for satellite operation
    var path = "ARISS"              // default path; per-satellite profiles override it
    var format: PacketMessageFormat = .aprs
    var profiles: [String: PacketSatelliteProfile] = [:]   // keyed by NORAD
    var txDelayMs = 300
    var symbolTable = "/"
    var symbolCode = "`"            // primary table "`" = dish antenna
    var beaconComment = ""
    var positionPrecision: PacketPositionPrecision = .ambiguity2
    /// Acknowledge numbered messages addressed to us. Off by default: on a busy pass
    /// every ack costs everyone digipeater time.
    var autoAck = false
    /// Number our messages so the other station can ack them.
    var requestAcks = false
    /// Log a QSO (mode PKT) automatically once a two-way exchange is complete.
    var autoLogQSOs = true
    /// Quick messages. Placeholders: {MYCALL} {MYGRID} {MYGRID4} {CALL} {HEARD};
    /// a macro of exactly {POSITION} sends a position report.
    var macros: [String] = PacketSettings.defaultMacros
    var blockBelowHorizon = true
    var pttWatchdogSeconds = 10
    var persistence = 63            // p-persistence 0–255 (send when random ≤ p)
    var slotTimeMs = 100
    var maxChannelWaitSeconds = 5
    var duplex: PacketDuplex = .automatic
    /// Timed position beacon while the satellite is up; 0 = off (minimum 1 minute).
    var beaconMinutes = 0
    var offsetDecoders = true
    var bleIdentifier = ""
    var bleName = ""
    /// B.B. Link only: let OrbitDeck put the radio on the satellite's packet frequency.
    var bbLinkTune = true
    var outputLevel: Float = 0.5
    var inputGain: Float = 1
    /// Built-in modem with CAT connected: put the radio in its data sub-mode (e.g.
    /// Icom FM-D / USB-D) so audio goes through the data port while packet runs.
    var useDataMode = true
    /// KISS over TCP (Direwolf, UZ7HO soundmodem, a LAN TNC).
    var kissHost = ""
    var kissPort = 8001
    /// Sending and beacons need the satellite at least this high (per-satellite override
    /// in the profile).
    var minElevationDeg = 0.0
    /// Send one position as soon as the first digipeated frame of a pass is heard.
    var beaconOnFirstHeard = false
    var beaconContent: PacketBeaconContent = .position
    /// Status beacon text (placeholders as in the quick messages).
    var statusText = ""
    /// Resend an unacknowledged numbered message (up to 2 times, 30 s apart).
    var retryMessages = true
    var monitorFilter = PacketMonitorFilter()
    /// Alerts: a message/frame to me, a watched callsign or word, my frame digipeated.
    var alertToMe = false
    var alertWatch = false
    var alertDigipeated = false
    var watchList: [String] = []
    /// Read messages to me (and optionally bulletins) aloud.
    var speakMessages = false
    var speakBulletins = false
    /// Receive-only satgate (RF → APRS-IS). The passcode is in the Keychain.
    var satgateEnabled = false
    var satgateHost = APRSISGate.defaultHost
    var satgatePort = APRSISGate.defaultPort
    var satgateSSID = 10

    static let defaultMacros = ["CQ {MYGRID4}", "{CALL} {MYGRID4} 599", "R 599 {MYGRID4}", "73 TU", "{HEARD}", "{POSITION}"]

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PacketSettings()
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? def }
        transport = v(.transport, d.transport); ssid = v(.ssid, d.ssid); path = v(.path, d.path)
        format = v(.format, d.format); profiles = v(.profiles, d.profiles)
        txDelayMs = v(.txDelayMs, d.txDelayMs); symbolTable = v(.symbolTable, d.symbolTable)
        symbolCode = v(.symbolCode, d.symbolCode); beaconComment = v(.beaconComment, d.beaconComment)
        positionPrecision = v(.positionPrecision, d.positionPrecision)
        autoAck = v(.autoAck, d.autoAck); requestAcks = v(.requestAcks, d.requestAcks)
        autoLogQSOs = v(.autoLogQSOs, d.autoLogQSOs)
        macros = v(.macros, d.macros); blockBelowHorizon = v(.blockBelowHorizon, d.blockBelowHorizon)
        pttWatchdogSeconds = v(.pttWatchdogSeconds, d.pttWatchdogSeconds); persistence = v(.persistence, d.persistence)
        slotTimeMs = v(.slotTimeMs, d.slotTimeMs); maxChannelWaitSeconds = v(.maxChannelWaitSeconds, d.maxChannelWaitSeconds)
        duplex = v(.duplex, d.duplex); beaconMinutes = v(.beaconMinutes, d.beaconMinutes)
        offsetDecoders = v(.offsetDecoders, d.offsetDecoders)
        bleIdentifier = v(.bleIdentifier, d.bleIdentifier); bleName = v(.bleName, d.bleName)
        bbLinkTune = v(.bbLinkTune, d.bbLinkTune)
        outputLevel = v(.outputLevel, d.outputLevel); inputGain = v(.inputGain, d.inputGain)
        useDataMode = v(.useDataMode, d.useDataMode)
        kissHost = v(.kissHost, d.kissHost); kissPort = v(.kissPort, d.kissPort)
        minElevationDeg = v(.minElevationDeg, d.minElevationDeg)
        beaconOnFirstHeard = v(.beaconOnFirstHeard, d.beaconOnFirstHeard)
        beaconContent = v(.beaconContent, d.beaconContent); statusText = v(.statusText, d.statusText)
        retryMessages = v(.retryMessages, d.retryMessages); monitorFilter = v(.monitorFilter, d.monitorFilter)
        alertToMe = v(.alertToMe, d.alertToMe); alertWatch = v(.alertWatch, d.alertWatch)
        alertDigipeated = v(.alertDigipeated, d.alertDigipeated); watchList = v(.watchList, d.watchList)
        speakMessages = v(.speakMessages, d.speakMessages); speakBulletins = v(.speakBulletins, d.speakBulletins)
        satgateEnabled = v(.satgateEnabled, d.satgateEnabled); satgateHost = v(.satgateHost, d.satgateHost)
        satgatePort = v(.satgatePort, d.satgatePort); satgateSSID = v(.satgateSSID, d.satgateSSID)
    }
}

struct PacketLogEntry: Identifiable, Sendable {
    enum Direction: Sendable { case received, sent }
    let id = UUID()
    let date: Date
    let direction: Direction
    let frame: AX25Frame
    let aprs: APRSPacket
    /// Our own frame heard back after a digipeater repeated it.
    var ownDigipeated = false
    /// Sent frames: seconds until the digipeated copy came back.
    var digipeatDelay: TimeInterval?
    /// A message (APRS or plain text) addressed to us.
    var toMe = false
    var acked = false
    /// Numbered message: times it was resent for lack of an ack, and whether we gave up.
    var retries = 0
    var ackFailed = false
    var awaitingAck = false
    var isCQ = false
    var isTelemetry = false
    var isBeacon = false
    var isStatus = false
    /// The text to show: the APRS message/status/comment, or the plain-text info.
    var text: String
}

/// A station heard this session.
struct PacketHeardStation: Identifiable, Sendable {
    var id: String { call }
    let call: String
    var firstHeard: Date
    var lastHeard: Date
    var frames = 1
    var cqs = 0
    var grid: String?
    var latitude: Double?
    var longitude: Double?
    /// Heard through a digipeater (i.e. via the satellite).
    var viaDigipeater = false
    var logged = false
    /// APRS symbol (table `/`, `\` or an overlay character, and code), when sent.
    var symbolTable: Character?
    var symbolCode: Character?
    /// The station's latest weather report.
    var weather: APRSWeather?
}

/// An APRS object (`;`) or item (`)`) heard this session, for the map.
struct PacketObject: Identifiable, Sendable {
    var id: String { name }
    let name: String
    var owner: String
    var latitude: Double
    var longitude: Double
    var symbolTable: Character?
    var symbolCode: Character?
    var comment: String
    var weather: APRSWeather?
    var isItem: Bool
    var lastHeard: Date
}

@MainActor
final class PacketEngine: ObservableObject {
    static let settingsKey = "orbitdeck.packet"
    /// APRS "tocall" for experimental software (APZ…).
    static let tocall = "APZODK"
    static let maxLog = 300
    /// The timed beacon's floor (the accepted minimum on a shared satellite channel).
    static let minBeaconInterval: TimeInterval = 60

    @Published var settings: PacketSettings { didSet { if settings != oldValue { save(); settingsChanged(oldValue) } } }
    @Published private(set) var isRunning = false
    @Published private(set) var isTransmitting = false
    @Published private(set) var status = String(localized: "Idle")
    @Published var errorText = ""
    @Published private(set) var log: [PacketLogEntry] = []
    @Published private(set) var heard: [PacketHeardStation] = []
    @Published private(set) var objects: [PacketObject] = []
    @Published private(set) var channelBusy = false
    /// Live RX input level (0…1) for the meter.
    let meters = LiveMeters()
    @Published private(set) var heardSelfViaSatellite = false
    @Published private(set) var stats = (sent: 0, digipeated: 0, medianDelay: 0.0)
    /// The last automatically logged QSO, for the card ("Logged W1AW at 14:05").
    @Published private(set) var lastAutoLogged: (call: String, date: Date)?
    /// The pass/session being recorded to the pass log.
    @Published private(set) var currentSession: PacketSession?
    /// Receive-only RF → APRS-IS gateway (opt-in).
    let satgate = PacketSatgate()

    private weak var rig: RigController?
    private weak var audio: AudioHub?
    private weak var store: OrbitStore?
    private weak var qso: QSOStore?

    // Built-in modem
    private var source: AudioSource?
    private let demodQueue = DispatchQueue(label: "org.orbitdeck.packet.demod")
    private nonisolated(unsafe) var demod: (any PacketDemodulator)?
    /// The modem the built-in path is running (resolved from the satellite profile).
    @Published private(set) var runningModem: PacketModem = .afsk1200
    /// We put the radio in its data sub-mode at start (undone at stop).
    private var engagedDataMode = false
    /// RX peak since the last meter tick, kept under `peakLock` (written on the audio
    /// thread) so the main-thread meter never waits on a busy demodulator queue.
    private nonisolated(unsafe) var peak: Float = 0
    private nonisolated let peakLock = NSLock()
    private let txLock = NSLock()
    private nonisolated(unsafe) var txBuffer: [Float] = []
    private nonisolated(unsafe) var txIndex = 0
    private var meterTimer: DispatchSourceTimer?
    private var transmissionID = 0
    /// The CAT PTT key of the frame on the air (nil = not keyed over CAT).
    private var pttLease: PTTLease?
    /// Half duplex: decodes are ignored until this time (our own transmission and the
    /// receiver turnaround guard).
    private var rxBlankedUntil = Date.distantPast

    // KISS TNC (BLE or TCP)
    private var kissLink: (any CATTransport)?
    private var kissDecoder = KISS.Decoder()
    private var kissReader: Task<Void, Never>?
    private var tunedForSatellite: UInt?
    private var kissRetry = 0

    private var txQueue: [AX25Frame] = []
    private var txRunning = false
    private var messageNumber = Int.random(in: 1...99)
    /// Numbered messages waiting for an ack (message id → retry state).
    private var pendingMessages: [String: PacketMessageRetry] = [:]
    /// Our recent transmissions, for matching the digipeated copy (info text → when).
    private var recentSends: [(info: [UInt8], date: Date, logID: UUID)] = []
    private var delays: [TimeInterval] = []
    private var beaconTimer: DispatchSourceTimer?
    private var housekeepingTimer: DispatchSourceTimer?
    private var lastBeaconAt = Date.distantPast
    private var alternateNextIsStatus = false
    private var firstHeardBeaconSent = false
    private var qsoTracker = PacketQSOTracker()
    private var lastAlertAt: [String: Date] = [:]
    private var lastAnyAlertAt = Date.distantPast
    private lazy var speech = AVSpeechSynthesizer()
    private let sessionQueue = DispatchQueue(label: "org.orbitdeck.packet.sessions")
    private var sessionSaveScheduled = false
    /// A session ends after this long without a frame (the next pass starts a new one).
    static let sessionGap: TimeInterval = 20 * 60

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let s = try? JSONDecoder().decode(PacketSettings.self, from: data) {
            settings = s
        } else {
            settings = PacketSettings()
        }
    }

    func attach(rig: RigController, audio: AudioHub, store: OrbitStore, qso: QSOStore) {
        self.rig = rig; self.audio = audio; self.store = store; self.qso = qso
        // The PTT authority took the key away (max key time, CAT disconnect or link drop,
        // Stop all): stop the frame's audio so a VOX radio can't carry on.
        rig.onPTTForcedRelease(.packet) { [weak self] lease, reason in
            guard let self, self.pttLease == lease else { return }
            self.pttLease = nil
            self.transmissionID += 1
            self.source?.stopPlayback()
            self.isTransmitting = false
            self.errorText = String(localized: "Transmit stopped: \(reason).")
            if self.isRunning { self.status = self.listeningStatus }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: Self.settingsKey) }
    }

    private func settingsChanged(_ old: PacketSettings) {
        if settings.beaconMinutes != old.beaconMinutes { restartBeacon() }
        // Host/port/SSID edits apply at the next connect (Start or Reconnect), so typing
        // doesn't log in to APRS-IS on every keystroke.
        if settings.satgateEnabled != old.satgateEnabled { restartSatgate() }
        if !settings.speakMessages && !settings.speakBulletins, speech.isSpeaking { speech.stopSpeaking(at: .immediate) }
    }

    /// The operator's callsign (station setup in the log, else Settings).
    var myCall: String {
        FT4Engine.operatorCallsign(logCall: qso?.config.myCall ?? "", settingsCall: store?.preferences.callsign)
    }
    var myAddress: AX25Address? {
        guard let base = AX25Address(myCall.split(separator: "-").first.map(String.init) ?? "") else { return nil }
        return AX25Address(call: base.call, ssid: settings.ssid)
    }
    private var myGrid: String { store?.operatorGrid6 ?? "" }

    /// The satgate's APRS-IS login (base call plus the satgate SSID).
    var satgateCall: String {
        guard let me = myAddress else { return "" }
        return settings.satgateSSID > 0 ? "\(me.call)-\(settings.satgateSSID)" : me.call
    }

    // MARK: Satellite profiles

    /// Built-in defaults (ISS: APRS via ARISS); per-satellite edits are stored.
    func profile(for norad: UInt?) -> PacketSatelliteProfile {
        if let norad, let p = settings.profiles[String(norad)] { return p }
        return PacketSatelliteProfile(path: settings.path, format: settings.format)
    }

    func setProfile(_ profile: PacketSatelliteProfile, for norad: UInt) {
        settings.profiles[String(norad)] = profile
    }

    /// The minimum elevation for sending on this satellite (profile override, else global).
    func minElevation(for norad: UInt?) -> Double {
        profile(for: norad).minElevationDeg ?? settings.minElevationDeg
    }

    /// The TXD in force: the selected satellite's override, else the global setting.
    var effectiveTxDelayMs: Int {
        store?.packetTxDelayMs(global: settings.txDelayMs) ?? settings.txDelayMs
    }

    /// A transponder suited to packet on this satellite (AFSK/APRS/packet digipeater),
    /// else whatever CAT is tracking. 1200-baud transponders come first unless the
    /// satellite's profile asks for 9600.
    func packetTransponder(for sat: SatelliteRecord, preferring: PacketModem? = nil) -> TransponderRecord? {
        let packetWords = ["APRS", "AFSK", "PACKET", "DIGI", "AX.25", "AX25", "G3RUH"]
        let packetish = sat.transponders.filter { tp in
            let h = "\(tp.mode) \(tp.description)".uppercased()
            return tp.isActive && packetWords.contains { h.contains($0) }
        }
        let fast = packetish.filter(Self.is9600)
        let slow = packetish.filter { !Self.is9600($0) && ($0.baud == 0 || $0.baud <= 1200) }
        let ordered = (preferring ?? profile(for: sat.id).modem) == .g3ruh9600 ? fast + slow : slow + fast
        return ordered.first { $0.isTwoWay } ?? ordered.first ?? rig?.transponder(for: sat)
    }

    /// A 9600-baud (G3RUH-family) packet transponder: named G3RUH/9600/9k6, or listed
    /// at 9600 baud. Other rates (4800, 19200 GMSK, …) aren't the built-in modem's.
    nonisolated static func is9600(_ tp: TransponderRecord) -> Bool {
        let h = "\(tp.mode) \(tp.description)".uppercased()
        if h.contains("G3RUH") { return true }
        if tp.baud > 0 { return tp.baud == 9600 }
        return h.contains("9600") || h.contains("9K6")
    }

    /// GMSK/GFSK listed without "G3RUH": the built-in modem decodes it only if the
    /// satellite scrambles G3RUH-style (most 9600 AX.25 birds do; not all).
    nonisolated static func g3ruhUncertain(_ tp: TransponderRecord) -> Bool {
        let h = "\(tp.mode) \(tp.description)".uppercased()
        return is9600(tp) && !h.contains("G3RUH") && (h.contains("GMSK") || h.contains("GFSK"))
    }

    /// The built-in modem for this satellite: the profile's choice, or Auto from its
    /// packet transponder's baud rate (1200 AFSK when nothing says otherwise).
    func modem(for sat: SatelliteRecord?) -> PacketModem {
        guard let sat else { return .afsk1200 }
        let chosen = profile(for: sat.id).modem
        return chosen != .automatic ? chosen : autoModem(for: sat)
    }

    /// What Auto picks for this satellite (1200 unless its packet transponder is 9600).
    func autoModem(for sat: SatelliteRecord) -> PacketModem {
        packetTransponder(for: sat, preferring: .afsk1200).map(Self.is9600) == true ? .g3ruh9600 : .afsk1200
    }

    /// Full duplex only on a crossband transponder (we can hear our own downlink);
    /// same-band/simplex packet is half duplex.
    func isFullDuplex(for sat: SatelliteRecord?) -> Bool {
        switch settings.duplex {
        case .half: return false
        case .full: return true
        case .automatic:
            guard let sat, let tp = packetTransponder(for: sat), tp.uplinkCenter > 0 else { return false }
            return abs(tp.uplinkCenter - tp.downlinkCenter) >= 10_000_000 && !(rig?.isSplitVFO ?? false)
        }
    }

    /// The selected satellite's elevation now (nil without a satellite).
    private func satelliteElevation() -> Double? {
        guard let store, let sat = store.selectedSatellite else { return nil }
        return try? OrbitPredictor.look(sat, observer: store.preferences.observer).elevation
    }

    /// The selected satellite is at or above its minimum elevation (true without one).
    private var satelliteUp: Bool {
        guard let el = satelliteElevation() else { return true }
        return el >= minElevation(for: store?.selectedSatellite?.id)
    }

    /// Timed/automatic transmissions need a known satellite above its minimum elevation.
    private var satelliteUpForBeacon: Bool {
        guard let el = satelliteElevation() else { return false }
        return el >= minElevation(for: store?.selectedSatellite?.id)
    }

    /// The phone's own audio output isn't the radio's TX audio, so a sound or speech
    /// can't be transmitted: a KISS TNC (BLE or TCP), or the built-in modem on Icom
    /// network audio. With a USB interface or the phone-mic fallback the phone's
    /// output IS the TX path (VOX would key on it), so nothing is played.
    var phoneAudioIsSafe: Bool {
        // A connected USB interface takes the app's output route even when packet itself
        // runs on KISS (FT4/SSTV/voice on another radio), so nothing plays then.
        guard !(audio?.usbConnected ?? true) else { return false }
        return settings.transport.isKISS || rig?.icomAudioTransport != nil
    }

    // MARK: Start / stop

    func start(satellite: SatelliteRecord?) {
        guard !isRunning else { return }
        errorText = ""
        // Monitoring needs no callsign; every transmit path checks for one itself (`send`,
        // the beacons, the test signal, the satgate login).
        guard AudioActivity.claimMode("Packet") else {
            errorText = String(localized: "Audio is in use by \(AudioActivity.modeHolder ?? String(localized: "another feature")). Stop it first.")
            return
        }
        heardSelfViaSatellite = false
        switch settings.transport {
        case .builtInModem: startModem(satellite: satellite)
        case .bleKISS, .tcpKISS: startKISS(satellite: satellite)
        }
        if isRunning {
            restartBeacon()
            startHousekeeping()
            restartSatgate()
        } else {
            AudioActivity.releaseMode("Packet")
        }
    }

    func stop() {
        guard isRunning else { return }
        txQueue.removeAll()
        beaconTimer?.cancel(); beaconTimer = nil
        housekeepingTimer?.cancel(); housekeepingTimer = nil
        meterTimer?.cancel(); meterTimer = nil
        if speech.isSpeaking { speech.stopSpeaking(at: .immediate) }
        // A transmission in progress (or still keying) is no longer current: its watchdog
        // and end-of-frame paths just release their key.
        transmissionID += 1
        source?.stopPlayback(); source?.stop()
        // Unkey whatever the source: our lease (a key still in flight too) and, mid-frame,
        // a plain PTT-off when nobody else holds the transmitter (also sent whenever a key
        // frame is still unanswered — see `RigController.releasePTT(owners:)`).
        let wasKeyed = pttLease != nil
        rig?.releasePTT(pttLease); pttLease = nil
        rig?.releasePTT(owners: [.packet], unkeyIfIdle: wasKeyed || isTransmitting)
        source = nil
        demodQueue.sync { demod = nil }
        if engagedDataMode { rig?.setDigitalDataMode(false, client: "packet"); engagedDataMode = false }
        kissReader?.cancel(); kissReader = nil
        if let link = kissLink {
            let restore = settings.transport == .bleKISS && settings.bbLinkTune && tunedForSatellite != nil
            Task {
                if restore { try? await link.send(KISS.encode([0xEB], command: 0x06)) }   // B.B. Link: restore frequency
                await link.disconnect()
            }
        }
        kissLink = nil; tunedForSatellite = nil; kissRetry = 0
        for p in pendingMessages.values {
            if let i = log.firstIndex(where: { $0.id == p.logID }) { log[i].awaitingAck = false }
        }
        pendingMessages.removeAll()
        satgate.stop()
        endSession()
        isTransmitting = false; isRunning = false; channelBusy = false; meters.setLevel(0)
        status = String(localized: "Idle")
        AudioActivity.end()
        AudioActivity.releaseMode("Packet")
    }

    private func startModem(satellite: SatelliteRecord?) {
        guard let audio, let src = audio.makeSource(allowMicFallback: true) else {
            errorText = String(localized: "No audio input. Connect a USB audio interface or an Icom network radio.")
            return
        }
        src.inputGain = settings.inputGain
        src.outputGain = 1
        src.onError = { [weak self] m in Task { @MainActor in self?.errorText = m } }
        do {
            try src.start(onFrames: { [weak self] frames in self?.ingest(frames) })
        } catch {
            errorText = error.localizedDescription
            return
        }
        source = src
        let rate = src.sampleRate
        let offsets = settings.offsetDecoders
        let chosen = modem(for: satellite)
        runningModem = chosen
        if chosen == .g3ruh9600, !audio.audioAvailable {
            errorText = String(localized: "9600 baud needs the radio's 9600/data port through a USB audio interface or Icom network audio. The phone's mic and Bluetooth audio are too filtered to carry it.")
        }
        demodQueue.sync {
            demod = chosen == .g3ruh9600 ? G3RUHDemodulator(sampleRate: rate)
                : AFSKDemodulator(sampleRate: rate, offsetDecoders: offsets)
        }
        isRunning = true
        AudioActivity.begin()
        status = listeningStatus
        // Radio audio under CAT control: ask for the data sub-mode so the modem uses
        // the data port (9600 needs its flat path). Never for the phone-mic fallback,
        // and never on the KISS path (the radio's own TNC).
        if settings.useDataMode, let rig, rig.connected,
           audio.usbConnected || rig.icomAudioTransport != nil {
            rig.setDigitalDataMode(true, client: "packet")
            engagedDataMode = true
        }
        // Stuck-PTT recovery: make sure the radio isn't left keyed from a previous run
        // (never touching another owner's key).
        rig?.releasePTT(owners: [.packet], unkeyIfIdle: true)
        startMeter()
    }

    private nonisolated func ingest(_ frames: [Float]) {
        var p: Float = 0
        if !frames.isEmpty { vDSP_maxmgv(frames, 1, &p, vDSP_Length(frames.count)) }
        peakLock.withLock { if p > peak { peak = p } }
        demodQueue.async { [weak self] in
            guard let self, let demod = self.demod else { return }
            let decoded = demod.process(frames)
            let busy = demod.channelBusy
            // Hop to the main actor only when something changed: a Task per audio buffer
            // (~100/s) would flood it (the FT4 engine hit exactly that).
            guard !decoded.isEmpty || busy != self.lastBusy else { return }
            self.lastBusy = busy
            Task { @MainActor in
                if self.channelBusy != busy { self.channelBusy = busy }
                for f in decoded { self.received(f) }
            }
        }
    }
    private nonisolated(unsafe) var lastBusy = false   // demodQueue only

    private func startMeter() {
        meterTimer = Self.mainTimer(every: 0.1) { [weak self] in
            guard let self else { return }
            let p = self.peakLock.withLock { () -> Float in let v = self.peak; self.peak = 0; return v }
            self.meters.decayLevel(peak: p)
        }
    }

    /// A repeating main-queue timer. Built in a nonisolated context so the handler
    /// isn't inferred main-actor isolated by the caller; it hops in explicitly.
    nonisolated static func mainTimer(every seconds: Double, first: Double? = nil,
                                      _ handler: @escaping @MainActor () -> Void) -> DispatchSourceTimer {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + (first ?? seconds), repeating: seconds)
        t.setEventHandler { MainActor.assumeIsolated { handler() } }
        t.resume()
        return t
    }

    /// One-shot main-queue callback (see `mainTimer`).
    nonisolated static func mainAfter(_ seconds: Double, _ handler: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { handler() } }
    }

    private func startKISS(satellite: SatelliteRecord?) {
        let link: any CATTransport
        let name: String
        switch settings.transport {
        case .bleKISS:
            guard let uuid = UUID(uuidString: settings.bleIdentifier) else {
                errorText = String(localized: "Choose the BLE KISS adapter (e.g. B.B. Link) in Setup.")
                return
            }
            link = BLESerialTransport(identifier: uuid, binding: .bleKISS)
            name = settings.bleName.isEmpty ? "adapter" : settings.bleName
        case .tcpKISS:
            let host = settings.kissHost.trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty, (1...65535).contains(settings.kissPort) else {
                errorText = String(localized: "Enter the KISS TCP host and port (Direwolf: 8001) in Setup.")
                return
            }
            link = KISSTCPTransport(host: host, port: UInt16(settings.kissPort))
            name = "\(host):\(settings.kissPort)"
        case .builtInModem:
            return
        }
        isRunning = true
        AudioActivity.begin()
        kissRetry = 0
        connectKISS(link, name: name, satellite: satellite)
    }

    /// Connect (or reconnect) a KISS link, set the TNC parameters and start reading.
    private func connectKISS(_ link: any CATTransport, name: String, satellite: SatelliteRecord?) {
        link.onDisconnect = { [weak self] in
            Task { @MainActor in self?.kissLinkDropped(link, name: name) }
        }
        kissLink = link
        kissDecoder = KISS.Decoder()
        status = String(localized: "Connecting to \(name)…")
        Task {
            do {
                try await link.connect()
            } catch {
                guard isRunning, kissLink === link else { return }
                if settings.transport == .tcpKISS && kissRetry > 0 {
                    scheduleKISSReconnect(name: name, reason: error.localizedDescription)
                } else {
                    errorText = String(localized: "Couldn't connect to the KISS TNC: \(error.localizedDescription)")
                    stop()
                }
                return
            }
            guard isRunning, kissLink === link else { await link.disconnect(); return }
            kissRetry = 0
            status = settings.transport == .tcpKISS ? String(localized: "Connected — KISS TCP \(name)") : String(localized: "Connected — radio TNC (KISS)")
            // KISS parameters: TXDELAY (10 ms units), persistence, slot time.
            try? await link.send(KISS.encode([UInt8(clamping: effectiveTxDelayMs / 10)], command: 0x01))
            try? await link.send(KISS.encode([UInt8(clamping: settings.persistence)], command: 0x02))
            try? await link.send(KISS.encode([UInt8(clamping: settings.slotTimeMs / 10)], command: 0x03))
            if settings.transport == .bleKISS { await tuneBBLink(for: satellite) }
            // Runs until stop() or a drop cancels it (that also releases its hold on self).
            kissReader?.cancel()
            kissReader = Task {
                while !Task.isCancelled {
                    let bytes = await link.readAvailable(maxWait: 0.5)
                    guard !bytes.isEmpty, !Task.isCancelled else { continue }
                    for f in self.kissDecoder.feed(bytes) where f.command == 0 {
                        if let frame = AX25Frame.decode(f.data) { self.received(frame) }
                    }
                }
            }
        }
    }

    /// The KISS link dropped: TCP reconnects with backoff; BLE stops (as before).
    private func kissLinkDropped(_ link: any CATTransport, name: String) {
        guard isRunning, let current = kissLink, current === link else { return }
        kissReader?.cancel(); kissReader = nil
        if settings.transport == .tcpKISS {
            scheduleKISSReconnect(name: name, reason: String(localized: "Connection lost"))
        } else {
            errorText = String(localized: "The KISS adapter disconnected.")
            stop()
        }
    }

    private func scheduleKISSReconnect(name: String, reason: String) {
        let delays: [Double] = [2, 5, 10, 30]
        let delay = delays[min(kissRetry, delays.count - 1)]
        kissRetry += 1
        status = String(localized: "\(reason) — reconnecting to \(name) in \(Int(delay)) s")
        let host = settings.kissHost.trimmingCharacters(in: .whitespaces), port = settings.kissPort
        let attempt = kissRetry
        Self.mainAfter(delay) { [weak self] in
            guard let self, self.isRunning, self.settings.transport == .tcpKISS, self.kissRetry == attempt,
                  (1...65535).contains(port) else { return }
            self.connectKISS(KISSTCPTransport(host: host, port: UInt16(port)), name: name,
                             satellite: self.store?.selectedSatellite)
        }
    }

    /// B.B. Link extended hardware command: set the radio's frequency (KISS command 6,
    /// `EA` + 32-bit big-endian Hz). The adapter leaves KISS, sets FM + frequency on the
    /// data VFO and re-enters KISS, so this is for occasional moves only.
    func tuneBBLink(for satellite: SatelliteRecord?) async {
        guard settings.transport == .bleKISS, settings.bbLinkTune, let link = kissLink, let satellite,
              tunedForSatellite != satellite.id, let tp = packetTransponder(for: satellite) else { return }
        let hz = UInt32(clamping: tp.downlinkCenter)
        guard hz > 0 else { return }
        let cmd: [UInt8] = [0xEA, UInt8(hz >> 24), UInt8((hz >> 16) & 0xFF), UInt8((hz >> 8) & 0xFF), UInt8(hz & 0xFF)]
        try? await link.send(KISS.encode(cmd, command: 0x06))
        tunedForSatellite = satellite.id
        status = String(localized: "Connected — radio on \(ODFormat.frequency(tp.downlinkCenter))")
    }

    // MARK: Receive

    /// Other receivers of every decoded frame, from any modem or the KISS TNC (the
    /// SSDV picture receiver).
    private var frameObservers: [(AX25Frame) -> Void] = []

    func addFrameObserver(_ observer: @escaping (AX25Frame) -> Void) { frameObservers.append(observer) }

    private func received(_ frame: AX25Frame) {
        // Half duplex: ignore what the receiver picks up while we transmit (a phone
        // mic or a monitoring radio hears our own audio) and during turnaround.
        if Date() < rxBlankedUntil, !isFullDuplex(for: store?.selectedSatellite) { return }
        for observer in frameObservers { observer(frame) }
        let aprs = APRS.parse(frame.infoText, destination: frame.destination.call)
        var entry = PacketLogEntry(date: Date(), direction: .received, frame: frame, aprs: aprs,
                                   text: Self.displayText(frame: frame, aprs: aprs))
        classify(&entry)
        var ownFrame = false
        if let me = myAddress, frame.source == me {
            ownFrame = true
            // Our own frame came back. Match it to the send it copies.
            recentSends.removeAll { Date().timeIntervalSince($0.date) > 120 }
            if let i = recentSends.lastIndex(where: { $0.info == frame.info }) {
                let delay = Date().timeIntervalSince(recentSends[i].date)
                if frame.wasDigipeated || delay >= 0.5 {
                    entry.ownDigipeated = true
                    heardSelfViaSatellite = true
                    let logID = recentSends[i].logID
                    if let j = log.firstIndex(where: { $0.id == logID }), log[j].digipeatDelay == nil {
                        log[j].digipeatDelay = delay
                        delays.append(delay)
                        updateStats()
                        updateSessionRecord(logID) { $0.digipeatDelay = delay }
                        for station in stationsNamed(by: log[j]) {
                            if let done = qsoTracker.digipeated(to: station, at: Date()) { autoLog(station, done) }
                        }
                        if settings.alertDigipeated {
                            alert(key: "digi", title: String(localized: "Digipeated"),
                                  body: String(format: String(localized: "Your frame came back through %@ after %.1f s."),
                                               frame.repeatingDigiIndex.map { frame.digipeaters[$0].call }
                                                   ?? frame.digipeaters.first?.call ?? String(localized: "the satellite"), delay))
                        }
                    }
                } else {
                    return      // our own audio echoing straight back, not the satellite
                }
            } else if frame.wasDigipeated {
                entry.ownDigipeated = true; heardSelfViaSatellite = true
            }
        } else {
            noteHeard(frame, aprs: aprs, isCQ: entry.isCQ)
            noteObject(frame, aprs: aprs)
            let namesMe = entry.toMe || myAddress.map { PacketText.mentions($0.call, in: entry.text) } ?? false
            if let done = qsoTracker.heard(from: frame.source.description, mentioningMe: namesMe,
                                           text: entry.text, at: Date()) {
                autoLog(frame.source.description, done)
            }
            gateToAPRSIS(frame)
        }
        if entry.toMe {
            if aprs.kind == .ack, let id = aprs.messageID, let pending = pendingMessages.removeValue(forKey: id),
               let i = log.firstIndex(where: { $0.id == pending.logID }) {
                log[i].acked = true; log[i].awaitingAck = false; log[i].ackFailed = false
            }
            if aprs.kind == .message, settings.autoAck, let id = aprs.messageID {
                send(info: APRS.ack(to: frame.source.description, id: id))
            }
        }
        append(entry)
        if !ownFrame { alertsAndSpeech(for: entry) }
        // Beacon when the satellite is first heard: one position on the first frame of
        // the pass that came through a digipeater, then the timed beacon carries on.
        if !ownFrame, frame.wasDigipeated, settings.beaconOnFirstHeard, !firstHeardBeaconSent, isRunning,
           myAddress != nil {
            firstHeardBeaconSent = true
            if satelliteUpForBeacon, Date().timeIntervalSince(lastBeaconAt) >= Self.minBeaconInterval {
                lastBeaconAt = Date()
                sendPosition()
                restartBeacon()
            }
        }
    }

    /// Tag a log entry: to me, CQ, telemetry, beacon, status.
    private func classify(_ entry: inout PacketLogEntry) {
        let frame = entry.frame, aprs = entry.aprs
        let text = entry.text
        if let me = myAddress {
            let to = aprs.addressee.uppercased()
            let addressedAPRS = (aprs.kind == .message || aprs.kind == .ack || aprs.kind == .reject)
                && (to == me.description || to == me.call)
            let addressedPlain = frame.destination.call == me.call      // UISS text to our call
            entry.toMe = addressedAPRS || addressedPlain
        }
        entry.isCQ = frame.destination.call == "CQ" || PacketText.isCQ(text)
        entry.isTelemetry = aprs.kind == .telemetry || frame.infoText.contains("[TLM")
        entry.isStatus = aprs.kind == .status
        entry.isBeacon = !entry.toMe && !entry.isCQ
            && [.position, .micE, .object, .item, .weather].contains(aprs.kind)
    }

    /// What a frame says, for the log: APRS message/status/comment, else the text.
    static func displayText(frame: AX25Frame, aprs: APRSPacket) -> String {
        var text: String
        switch aprs.kind {
        case .message: text = aprs.text
        case .ack: text = "ack \(aprs.messageID ?? "")"
        case .reject: text = "rej \(aprs.messageID ?? "")"
        case .object, .item:
            let comment = aprs.comment.trimmingCharacters(in: .whitespaces)
            text = "\(aprs.kind == .object ? "Object" : "Item") \(aprs.objectName ?? "")\(aprs.killed ? " (killed)" : "")"
                + (comment.isEmpty ? "" : ": \(comment)")
        case .weather, .status, .telemetry, .position, .micE:
            text = aprs.comment.trimmingCharacters(in: .whitespaces)
        case .other:
            text = frame.infoText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let wx = aprs.weather, !wx.summary.isEmpty {
            text = text.isEmpty ? wx.summary : "\(wx.summary) · \(text)"
        }
        if let src = aprs.thirdPartySource { text = "[\(src)] " + text }
        return text
    }

    private func noteHeard(_ frame: AX25Frame, aprs: APRSPacket, isCQ: Bool) {
        // Third-party traffic describes the inner station.
        let call = aprs.thirdPartySource ?? frame.source.description
        // An object/item's position belongs to the object, not the sender.
        let isObject = aprs.kind == .object || aprs.kind == .item
        let lat = isObject ? nil : aprs.latitude, lon = isObject ? nil : aprs.longitude
        let grid = aprs.grid ?? PacketText.grid(in: frame.infoText)
            ?? lat.flatMap { la in lon.map { FeatureEngine.latLonToGrid6(latitude: la, longitude: $0) } }
        if let i = heard.firstIndex(where: { $0.call == call }) {
            heard[i].lastHeard = Date(); heard[i].frames += 1
            if isCQ { heard[i].cqs += 1 }
            if let grid { heard[i].grid = grid }
            if let lat, let lon { heard[i].latitude = lat; heard[i].longitude = lon }
            if frame.wasDigipeated { heard[i].viaDigipeater = true }
            if !isObject, let code = aprs.symbolCode { heard[i].symbolTable = aprs.symbolTable; heard[i].symbolCode = code }
            if !isObject, let wx = aprs.weather { heard[i].weather = wx }
        } else {
            var station = PacketHeardStation(call: call, firstHeard: Date(), lastHeard: Date(), grid: grid,
                                             latitude: lat, longitude: lon,
                                             viaDigipeater: frame.wasDigipeated,
                                             symbolTable: isObject ? nil : aprs.symbolTable,
                                             symbolCode: isObject ? nil : aprs.symbolCode,
                                             weather: isObject ? nil : aprs.weather)
            if isCQ { station.cqs = 1 }
            if station.latitude == nil, let g = grid, let c = PacketText.gridCenter(g) {
                station.latitude = c.latitude; station.longitude = c.longitude
            }
            heard.append(station)
        }
        heard.sort { $0.lastHeard > $1.lastHeard }
    }

    /// Objects and items for the map; a killed one is removed.
    private func noteObject(_ frame: AX25Frame, aprs: APRSPacket) {
        guard aprs.kind == .object || aprs.kind == .item, let name = aprs.objectName else { return }
        if aprs.killed { objects.removeAll { $0.name == name }; return }
        guard let lat = aprs.latitude, let lon = aprs.longitude else { return }
        let o = PacketObject(name: name, owner: aprs.thirdPartySource ?? frame.source.description,
                             latitude: lat, longitude: lon, symbolTable: aprs.symbolTable,
                             symbolCode: aprs.symbolCode, comment: aprs.comment.trimmingCharacters(in: .whitespaces),
                             weather: aprs.weather, isItem: aprs.kind == .item, lastHeard: Date())
        if let i = objects.firstIndex(where: { $0.name == name }) { objects[i] = o } else { objects.append(o) }
        if objects.count > 200 { objects.removeFirst(objects.count - 200) }
    }

    private func append(_ entry: PacketLogEntry) {
        log.append(entry)
        if log.count > Self.maxLog { log.removeFirst(log.count - Self.maxLog) }
        record(PacketLogRecord(entry: entry))
    }

    func clearLog() { log.removeAll() }
    func clearHeard() { heard.removeAll(); objects.removeAll() }

    private func updateStats() {
        let sorted = delays.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        stats = (sent: stats.sent, digipeated: delays.count, medianDelay: median)
    }

    /// Log a QSO with a heard station (mode PKT), using the grid it sent.
    func logQSO(with call: String, reportSent: String? = nil, reportReceived: String? = nil, notes: String = "") {
        guard let qso, let store, let i = heard.firstIndex(where: { $0.call == call }) else { return }
        let sat = store.selectedSatellite
        var q = QSORecord.prefilled(satellite: sat, transponder: sat.flatMap { packetTransponder(for: $0) },
                                    myGrid: store.operatorGrid6, myCall: qso.config.myCall, defaultRst: "59")
        q.mode = "PKT"
        q.call = PacketText.baseCall(call)
        q.grid = heard[i].grid.map { String($0.prefix(4)) } ?? ""
        if let reportSent { q.rstSent = reportSent }
        if let reportReceived { q.rstRcvd = reportReceived }
        q.notes = notes
        qso.add(q)
        heard[i].logged = true
    }

    /// Stations one of our frames is addressed to or names: the APRS addressee,
    /// a UISS destination call, or heard calls in the text.
    private func stationsNamed(by entry: PacketLogEntry) -> [String] {
        var out: [String] = []
        let aprs = entry.aprs
        if [.message, .ack, .reject].contains(aprs.kind), !aprs.addressee.isEmpty { out.append(aprs.addressee) }
        let dest = entry.frame.destination.call
        if aprs.kind == .other, dest != "CQ", dest != Self.tocall { out.append(dest) }
        for station in heard where PacketText.mentions(station.call, in: entry.text) { out.append(station.call) }
        var seen = Set<String>()
        return out.filter { seen.insert(PacketText.baseCall($0)).inserted }
    }

    /// Log a completed exchange, unless the operator already logged this station
    /// on this satellite within the last 30 minutes.
    private func autoLog(_ station: String, _ contact: PacketQSOTracker.Contact) {
        guard settings.autoLogQSOs, let qso else { return }
        let base = PacketText.baseCall(station)
        let satName = store?.selectedSatellite?.name ?? ""
        let recent = qso.qsos.contains {
            $0.call.uppercased() == base && $0.sat == satName && Date().timeIntervalSince($0.utc) < 30 * 60
        }
        guard !recent else { return }
        // The heard list is keyed by the full call; the frame may use another SSID.
        guard let call = heard.first(where: { PacketText.baseCall($0.call) == base })?.call else { return }
        logQSO(with: call, reportSent: contact.reportSent, reportReceived: contact.reportReceived,
               notes: "Logged automatically by the packet terminal")
        lastAutoLogged = (base, Date())
    }

    // MARK: Alerts and speech

    /// Ask for notification permission (only when the operator turns an alert on).
    func requestAlertPermission() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        }
    }

    private func alertsAndSpeech(for entry: PacketLogEntry) {
        let from = entry.aprs.thirdPartySource ?? entry.frame.source.description
        let isMessageToMe = entry.toMe && (entry.aprs.kind == .message || entry.aprs.kind == .other)
        if isMessageToMe {
            if settings.alertToMe { alert(key: "me-\(from)", title: String(localized: "Packet from \(from)"), body: entry.text) }
            if settings.speakMessages { speak("Message from \(Self.spoken(from)). \(entry.text)") }
        } else if settings.alertWatch,
                  let hit = PacketWatch.match(settings.watchList, source: from, text: entry.text) {
            alert(key: "watch-\(hit)-\(from)", title: String(localized: "Watch match: \(hit)"), body: "\(from): \(entry.text)")
        }
        if entry.aprs.isBulletin, settings.speakBulletins {
            speak("Bulletin from \(Self.spoken(from)). \(entry.text)")
        }
    }

    /// Haptic + system sound in the foreground, a local notification otherwise.
    /// The same alert repeats at most once a minute, and alerts at most every 3 s.
    private func alert(key: String, title: String, body: String) {
        let now = Date()
        if let last = lastAlertAt[key], now.timeIntervalSince(last) < 60 { return }
        guard now.timeIntervalSince(lastAnyAlertAt) >= 3 else { return }
        lastAlertAt[key] = now; lastAnyAlertAt = now
        lastAlertAt = lastAlertAt.filter { now.timeIntervalSince($0.value) < 600 }
        // A sound must never reach the radio: only when the phone's output isn't the TX path.
        let soundOK = phoneAudioIsSafe && !isTransmitting
        if UIApplication.shared.applicationState == .active {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            if soundOK { AudioServicesPlaySystemSound(1007) }
        } else {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = String(body.prefix(200))
            content.sound = soundOK ? .default : nil
            content.userInfo = ["packet": true]
            let request = UNNotificationRequest(identifier: "packet-\(UUID().uuidString)", content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request) { _ in }
        }
    }

    /// Read a message aloud — only when the phone's own output isn't the radio's TX
    /// audio, and never while transmitting. Uses the app's current audio session as is
    /// (no category change, so the AudioHub capture isn't disturbed).
    private func speak(_ text: String) {
        guard phoneAudioIsSafe, !isTransmitting else { return }
        let u = AVSpeechUtterance(string: String(text.prefix(300)))
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        speech.speak(u)
    }

    /// "N8HM-6" → "N 8 H M 6" so the synthesizer spells the call.
    static func spoken(_ call: String) -> String {
        call.replacingOccurrences(of: "-", with: " ").map(String.init).joined(separator: " ")
            .replacingOccurrences(of: "   ", with: " ")
    }

    // MARK: Satgate

    /// (Re)start the RF → APRS-IS gateway when it's enabled and packet is running.
    func restartSatgate() {
        satgate.stop()
        guard isRunning, settings.satgateEnabled else { return }
        satgate.host = settings.satgateHost.trimmingCharacters(in: .whitespaces)
        satgate.port = UInt16(clamping: settings.satgatePort)
        satgate.login = satgateCall
        satgate.passcode = OrbitSecretStore.get(.aprsisPasscode).trimmingCharacters(in: .whitespaces)
        satgate.start()
    }

    private func gateToAPRSIS(_ frame: AX25Frame) {
        guard settings.satgateEnabled, satgate.isActive else { return }
        var own: Set<String> = [satgate.login]
        if let me = myAddress { own.insert(me.description) }
        satgate.gate(frame, ownCalls: own)
    }

    // MARK: Pass log

    /// Start a new session on the first frame, a satellite change or after a gap.
    private func sessionForNow() -> PacketSession {
        let now = Date()
        let sat = store?.selectedSatellite
        if let s = currentSession, s.norad == sat?.id, now.timeIntervalSince(s.end) < Self.sessionGap { return s }
        endSession()
        firstHeardBeaconSent = false
        let s = PacketSession(start: now, end: now, satellite: sat?.name ?? "", norad: sat?.id,
                              myCall: myAddress?.description ?? myCall)
        let keep = PacketSessionFiles.keep, id = s.id
        PacketSessionFiles.pruneAsync(on: sessionQueue, keep: keep - 1, except: id)
        return s
    }

    private func record(_ r: PacketLogRecord) {
        var s = sessionForNow()
        s.records.append(r)
        if s.records.count > PacketSession.maxRecords { s.records.removeFirst(s.records.count - PacketSession.maxRecords) }
        s.end = r.date
        currentSession = s
        scheduleSessionSave()
    }

    private func updateSessionRecord(_ id: UUID, _ change: (inout PacketLogRecord) -> Void) {
        guard var s = currentSession, let i = s.records.lastIndex(where: { $0.id == id }) else { return }
        change(&s.records[i])
        currentSession = s
        scheduleSessionSave()
    }

    /// Debounced write (every few seconds at most), off the main actor.
    private func scheduleSessionSave() {
        guard !sessionSaveScheduled else { return }
        sessionSaveScheduled = true
        Self.mainAfter(3) { [weak self] in
            guard let self else { return }
            self.sessionSaveScheduled = false
            if let s = self.currentSession { PacketSessionFiles.saveAsync(s, on: self.sessionQueue) }
        }
    }

    private func endSession() {
        if let s = currentSession { PacketSessionFiles.saveAsync(s, on: sessionQueue) }
        currentSession = nil
    }

    /// Saved sessions, newest first (the one in progress uses its live copy).
    func loadSessions() async -> [PacketSession] {
        let current = currentSession
        let queue = sessionQueue
        var all = await PacketSessionFiles.loadAllAsync(on: queue)
        if let current {
            all.removeAll { $0.id == current.id }
            all.insert(current, at: 0)
        }
        return all
    }

    func deleteSession(_ id: UUID) {
        if currentSession?.id == id { currentSession = nil }
        PacketSessionFiles.deleteAsync(id, on: sessionQueue)
    }

    // MARK: Transmit

    /// Expand a quick message's placeholders. `{POSITION}` is handled by the caller.
    func expand(_ macro: String, to: String) -> String {
        let heardList = heard.prefix(12).map(\.call).joined(separator: " ")
        return macro
            .replacingOccurrences(of: "{MYCALL}", with: myAddress?.description ?? myCall)
            .replacingOccurrences(of: "{MYGRID4}", with: String(myGrid.prefix(4)))
            .replacingOccurrences(of: "{MYGRID}", with: myGrid)
            .replacingOccurrences(of: "{CALL}", with: to.uppercased())
            .replacingOccurrences(of: "{HEARD}", with: heardList.isEmpty ? "QRV" : "Heard: \(heardList)")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Send what's in the compose box using the satellite's message format.
    func sendText(_ text: String, to: String) {
        let body = text.trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return }
        let addressee = to.trimmingCharacters(in: .whitespaces).uppercased()
        let broadcast = addressee.isEmpty || ["CQ", "ALL", "QST"].contains(addressee)
        let format = profile(for: store?.selectedSatellite?.id).format
        switch format {
        case .plainText:
            // UISS unproto: destination = To (CQ when blank or not a callsign).
            let dest = AX25Address(broadcast ? "CQ" : addressee) ?? AX25Address(call: "CQ")
            send(info: body, destination: dest)
        case .aprs:
            if broadcast {
                send(info: APRS.status(body))
            } else if settings.requestAcks {
                messageNumber = messageNumber % 99 + 1
                let id = String(messageNumber)
                if let logID = send(info: APRS.message(to: addressee, text: body, id: id)),
                   let i = log.firstIndex(where: { $0.id == logID }) {
                    log[i].awaitingAck = true
                    pendingMessages[id] = PacketMessageRetry(id: id, logID: logID, frame: log[i].frame, firstSent: Date(),
                                                             satelliteID: store?.selectedSatellite?.id)
                }
            } else {
                send(info: APRS.message(to: addressee, text: body))
            }
        }
    }

    func sendPosition() {
        guard let store else { return }
        let o = store.preferences.observer
        var comment = settings.beaconComment.trimmingCharacters(in: .whitespaces)
        if comment.isEmpty { comment = String(store.operatorGrid6.prefix(4)) + " via OrbitDeck" }
        comment = expand(comment, to: "")
        var lat = o.latitude, lon = o.longitude
        if settings.positionPrecision == .gridCenter, let c = PacketText.gridCenter(String(store.operatorGrid6.prefix(4))) {
            lat = c.latitude; lon = c.longitude
        }
        send(info: APRS.position(latitude: lat, longitude: lon,
                                 symbolTable: settings.symbolTable.first ?? "/",
                                 symbolCode: settings.symbolCode.first ?? "`",
                                 comment: String(comment.prefix(43)),
                                 ambiguity: settings.positionPrecision.ambiguity))
    }

    /// The status beacon: APRS `>status`, or plain text to CQ on a plain-text satellite.
    func sendStatusBeacon() {
        var text = settings.statusText.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { text = "OrbitDeck {MYGRID4}" }
        text = expand(text, to: "")
        guard !text.isEmpty else { return }
        switch profile(for: store?.selectedSatellite?.id).format {
        case .aprs: send(info: APRS.status(text))
        case .plainText: send(info: String(text.prefix(200)), destination: AX25Address(call: "CQ"))
        }
    }

    /// Queue a UI frame. Returns the log entry's id. `destination` defaults to our
    /// APRS tocall; plain-text (UISS) frames use CQ or the station's call.
    @discardableResult
    func send(info: String, destination: AX25Address? = nil) -> UUID? {
        guard isRunning else { return nil }
        guard let me = myAddress else { errorText = FT4Engine.noCallsignReason; return nil }
        let minEl = minElevation(for: store?.selectedSatellite?.id)
        if settings.blockBelowHorizon, let el = satelliteElevation(), el < minEl {
            let name = store?.selectedSatellite?.name ?? String(localized: "The satellite")
            errorText = minEl > 0
                ? String(localized: "\(name) is below \(Int(minEl))° — not transmitting.")
                : String(localized: "\(name) is below the horizon — not transmitting.")
            return nil
        }
        errorText = ""
        let path = profile(for: store?.selectedSatellite?.id).path
        let digis = path.split(separator: ",").compactMap { AX25Address(String($0)) }.prefix(2)
        let frame = AX25Frame(destination: destination ?? AX25Address(call: Self.tocall), source: me,
                              digipeaters: Array(digis), info: Array(info.utf8))
        let aprs = APRS.parse(info, destination: frame.destination.call)
        var entry = PacketLogEntry(date: Date(), direction: .sent, frame: frame, aprs: aprs,
                                   text: Self.displayText(frame: frame, aprs: aprs))
        classify(&entry); entry.toMe = false
        append(entry)
        for station in stationsNamed(by: entry) { qsoTracker.sent(to: station, text: entry.text, at: Date()) }
        recentSends.append((frame.info, Date(), entry.id))
        stats = (sent: stats.sent + 1, digipeated: stats.digipeated, medianDelay: stats.medianDelay)
        txQueue.append(frame)
        runTXQueue()
        return entry.id
    }

    /// Resend a numbered message (same id), recorded as a retry of the original entry.
    private func resend(_ p: PacketMessageRetry) {
        guard isRunning else { return }
        var r = PacketLogRecord(date: Date(), direction: .sent, frame: p.frame)
        r.retry = true
        record(r)
        recentSends.append((p.frame.info, Date(), p.logID))
        if let i = log.firstIndex(where: { $0.id == p.logID }) { log[i].retries += 1 }
        txQueue.append(p.frame)
        runTXQueue()
    }

    private func runTXQueue() {
        guard !txRunning else { return }
        txRunning = true
        Task {
            while let frame = txQueue.first, isRunning {
                txQueue.removeFirst()
                switch settings.transport {
                case .bleKISS, .tcpKISS: await sendKISS(frame)
                case .builtInModem: await sendModem(frame)
                }
            }
            txRunning = false
        }
    }

    private func sendKISS(_ frame: AX25Frame) async {
        guard let link = kissLink else { return }
        do { try await link.send(KISS.encode(frame.encoded())) }
        catch { errorText = String(localized: "Send failed: \(error.localizedDescription)") }
    }

    /// Wait for a clear channel, then p-persistence: transmit in a slot with
    /// probability (p+1)/256. Full duplex (crossband) skips the wait. Returns false
    /// if the channel stayed busy past the limit.
    private func waitForChannel() async -> Bool {
        if isFullDuplex(for: store?.selectedSatellite) { return true }
        let deadline = Date().addingTimeInterval(Double(max(1, settings.maxChannelWaitSeconds)))
        while Date() < deadline {
            if !channelBusy {
                if Int.random(in: 0...255) <= settings.persistence { return true }
            }
            try? await Task.sleep(nanoseconds: UInt64(max(10, settings.slotTimeMs)) * 1_000_000)
        }
        return false
    }

    private func sendModem(_ frame: AX25Frame) async {
        guard let source else { return }
        guard await waitForChannel() else {
            errorText = String(localized: "Channel busy for \(settings.maxChannelWaitSeconds) s — frame not sent.")
            return
        }
        let audioOut = runningModem == .g3ruh9600
            ? G3RUHModulator.transmission(frame, sampleRate: source.sampleRate,
                                          txDelayMs: effectiveTxDelayMs, amplitude: settings.outputLevel)
            : AFSKModulator.transmission(frame, sampleRate: source.sampleRate,
                                         txDelayMs: effectiveTxDelayMs, amplitude: settings.outputLevel)
        await transmit(audioOut, label: String(localized: "Transmitting…"))
    }

    /// Key, play `samples`, unkey — with a hard PTT watchdog that unkeys even if
    /// the playback path stalls.
    private func transmit(_ samples: [Float], label: String) async {
        guard let source else { return }
        // Receive-only transponder: never key or play TX audio (VOX would transmit it).
        if let why = rig?.pttBlockedReason { errorText = why; return }
        // Speech must never reach the TX audio.
        if speech.isSpeaking { speech.stopSpeaking(at: .immediate) }
        txLock.withLock { txBuffer = samples; txIndex = 0 }
        transmissionID += 1
        let thisTX = transmissionID
        isTransmitting = true
        status = label
        let watchdog = Double(max(1, settings.pttWatchdogSeconds))
        var lease: PTTLease?
        if let rig, rig.pttSupported {
            lease = rig.confirmedPTT(await rig.acquirePTT(.packet, maxKeySeconds: watchdog + 5))
            // Stopped (or superseded) while the key was in flight: give it back, send nothing.
            guard transmissionID == thisTX, isRunning, isTransmitting else {
                rig.releasePTT(lease)
                return
            }
            // Refused (receive-only transponder, another owner on the air) or failed:
            // don't play the frame unkeyed.
            guard lease != nil else {
                errorText = rig.pttRefusalReason(for: .packet) ?? String(localized: "CAT PTT failed — frame not sent.")
                isTransmitting = false
                status = listeningStatus
                return
            }
            pttLease = lease
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(watchdog * 1_000_000_000))
            guard let self else { return }
            // Whatever happened since, THIS transmission's key comes down (a stale lease
            // is ignored, so a later transmission is never touched).
            self.rig?.releasePTT(lease)
            guard self.isTransmitting, self.transmissionID == thisTX else { return }
            self.source?.stopPlayback()
            if self.pttLease == lease { self.pttLease = nil }
            self.isTransmitting = false
            self.errorText = String(localized: "PTT watchdog: unkeyed after \(Int(watchdog)) s.")
        }
        do {
            try source.startPlayback(pull: { [weak self] n in self?.pullTX(n) ?? [] })
        } catch {
            // No audio: unkey now rather than hold a dead carrier for the frame time.
            errorText = error.localizedDescription
            rig?.releasePTT(lease)
            if pttLease == lease { pttLease = nil }
            if transmissionID == thisTX { isTransmitting = false; status = listeningStatus }
            return
        }
        let seconds = min(watchdog, Double(samples.count) / source.sampleRate + 0.15)
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        let current = transmissionID == thisTX && isTransmitting
        if current { source.stopPlayback() }
        // THIS transmission's key comes down whatever `isTransmitting` says now.
        rig?.releasePTT(lease)
        if pttLease == lease { pttLease = nil }
        guard current else { return }
        isTransmitting = false
        // Half duplex: blank our own echo plus a 150 ms turnaround guard.
        rxBlankedUntil = Date().addingTimeInterval(0.15)
        status = listeningStatus
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    private var listeningStatus: String {
        let speed = runningModem == .g3ruh9600 ? "9600" : "1200"
        return (rig?.pttSupported ?? false) ? String(localized: "Listening \(speed) — CAT PTT") : String(localized: "Listening \(speed) — key by VOX")
    }

    /// 3 s test signal with PTT, for setting deviation into a dummy load: a mark tone
    /// for 1200 AFSK, scrambled flags (the real 9600 spectrum) for G3RUH.
    func sendTestTone() {
        guard isRunning, settings.transport == .builtInModem, let source, !isTransmitting else { return }
        guard myAddress != nil else { errorText = FT4Engine.noCallsignReason; return }
        let fs = source.sampleRate
        let tone: [Float]
        if runningModem == .g3ruh9600 {
            tone = G3RUHModulator.idle(seconds: 3, sampleRate: fs, amplitude: settings.outputLevel)
        } else {
            let step = 2 * Double.pi * 1200 / fs
            tone = (0..<Int(fs * 3)).map { Float(sin(Double($0) * step)) * settings.outputLevel }
        }
        Task { await transmit(tone, label: String(localized: "Test signal…")) }
    }

    private nonisolated func pullTX(_ n: Int) -> [Float] {
        txLock.lock(); defer { txLock.unlock() }
        let remaining = txBuffer.count - txIndex
        guard remaining > 0 else { return [] }
        let k = min(n, remaining)
        let out = Array(txBuffer[txIndex..<(txIndex + k)])
        txIndex += k
        return out
    }

    // MARK: Timed beacon

    /// Beacon every N minutes (at least 1) while running and the satellite is above
    /// its minimum elevation: a position, the status text, or the two alternating.
    private func restartBeacon() {
        beaconTimer?.cancel(); beaconTimer = nil
        let minutes = settings.beaconMinutes
        guard isRunning, minutes > 0 else { return }
        let interval = max(Self.minBeaconInterval, Double(minutes) * 60)
        beaconTimer = Self.mainTimer(every: interval) { [weak self] in self?.beaconTick() }
    }

    private func beaconTick() {
        // Receive-only (no callsign): skip quietly rather than flag an error every interval.
        guard isRunning, myAddress != nil, satelliteUpForBeacon,
              Date().timeIntervalSince(lastBeaconAt) >= Self.minBeaconInterval - 1 else { return }
        lastBeaconAt = Date()
        switch settings.beaconContent {
        case .position: sendPosition()
        case .status: sendStatusBeacon()
        case .alternate:
            if alternateNextIsStatus { sendStatusBeacon() } else { sendPosition() }
            alternateNextIsStatus.toggle()
        }
    }

    // MARK: Housekeeping (message retries)

    private func startHousekeeping() {
        housekeepingTimer?.cancel()
        housekeepingTimer = Self.mainTimer(every: 5) { [weak self] in self?.housekeeping() }
    }

    /// Resend unacked numbered messages (2 retries, 30 s apart, only while the
    /// satellite is above the minimum elevation); give up after the last one.
    private func housekeeping() {
        guard isRunning else { return }
        let now = Date()
        // Unknown elevation counts as down, like beacons.
        let up = satelliteUpForBeacon
        let currentSat = store?.selectedSatellite?.id
        for (id, var p) in pendingMessages {
            // The frame carries the old satellite's path: never resend it on another bird.
            let action: PacketMessageRetry.Action = p.satelliteID != currentSat ? .giveUp
                : p.action(now: now, satelliteUp: up, enabled: settings.retryMessages)
            switch action {
            case .wait:
                continue
            case .resend:
                p.didResend(at: now)
                pendingMessages[id] = p
                resend(p)
            case .giveUp:
                pendingMessages[id] = nil
                if let i = log.firstIndex(where: { $0.id == p.logID }) {
                    log[i].awaitingAck = false
                    log[i].ackFailed = true
                }
            }
        }
    }
}

// ===========================================================================
//  Packet extras — monitor filter, watch list, pass log, satgate, KISS over TCP
//
//  Kept in this file because new source files have to be added to the Xcode
//  target by hand. Behavior inspired by UISS (ON6MU); written from the APRS
//  1.0.1/1.2 specifications and the APRS-IS server documentation.
// ===========================================================================

import AVFoundation
import AudioToolbox
import UserNotifications

// MARK: Satellite digipeaters

/// Digipeater calls and aliases used by satellites (and the ISS), highlighted in the
/// monitor's path.
enum PacketDigis {
    nonisolated static let satellite: Set<String> = [
        "RS0ISS", "NA1SS", "OR4ISS", "DP0ISS", "ARISS", "APRSAT", "PSAT", "PSAT2", "PCSAT", "W3ADO",
    ]

    nonisolated static func isSatellite(_ call: String) -> Bool {
        satellite.contains(PacketText.baseCall(call.replacingOccurrences(of: "*", with: "")))
    }
}

// MARK: Watch list

enum PacketWatch {
    /// "W1AW, ISS, field day" → ["W1AW", "ISS", "FIELD DAY"].
    nonisolated static func parseList(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }.filter { !$0.isEmpty }
    }

    /// The first watch item a frame matches. A callsign item matches the source (any
    /// SSID, unless the item has one) or a mention of it in the text; anything else
    /// matches as text, ignoring case.
    nonisolated static func match(_ list: [String], source: String, text: String) -> String? {
        let src = source.uppercased(), upper = text.uppercased()
        for raw in list {
            let item = raw.trimmingCharacters(in: .whitespaces).uppercased()
            guard !item.isEmpty else { continue }
            if isCallsign(item) {
                let sourceHit = item.contains("-") ? src == item : PacketText.baseCall(src) == item
                if sourceHit || PacketText.mentions(item, in: text) { return item }
            } else if upper.contains(item) {
                return item
            }
        }
        return nil
    }

    /// Looks like an amateur callsign (letters and a digit, optional SSID).
    nonisolated static func isCallsign(_ s: String) -> Bool {
        guard !s.contains(" "), let a = AX25Address(s) else { return false }
        return a.call.count >= 3 && a.call.contains(where: \.isNumber) && a.call.contains(where: \.isLetter)
    }
}

// MARK: Monitor filter

/// What the monitor shows (stored with the packet settings).
struct PacketMonitorFilter: Codable, Equatable, Sendable {
    var onlyMine = false
    var digipeatedOnly = false
    var hideBeacons = false
    var hideTelemetry = false
    var hideStatus = false
    /// Callsign prefix (source, destination, addressee, object name).
    var call = ""
    /// Text anywhere in the frame.
    var text = ""
    /// Show raw TNC2 lines instead of the decoded rows.
    var showRaw = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? def }
        onlyMine = v(.onlyMine, false); digipeatedOnly = v(.digipeatedOnly, false)
        hideBeacons = v(.hideBeacons, false); hideTelemetry = v(.hideTelemetry, false)
        hideStatus = v(.hideStatus, false); call = v(.call, ""); text = v(.text, "")
        showRaw = v(.showRaw, false)
    }

    /// Filters narrowing the list (the raw toggle is a display choice, not a filter).
    var activeCount: Int {
        [onlyMine, digipeatedOnly, hideBeacons, hideTelemetry, hideStatus].filter { $0 }.count
            + (call.trimmingCharacters(in: .whitespaces).isEmpty ? 0 : 1)
            + (text.trimmingCharacters(in: .whitespaces).isEmpty ? 0 : 1)
    }

    func matches(_ e: PacketLogEntry) -> Bool {
        if onlyMine && !(e.direction == .sent || e.ownDigipeated || e.toMe) { return false }
        if digipeatedOnly && !e.frame.wasDigipeated { return false }
        if hideBeacons && e.isBeacon { return false }
        if hideTelemetry && e.isTelemetry { return false }
        if hideStatus && e.isStatus { return false }
        let c = call.trimmingCharacters(in: .whitespaces).uppercased()
        if !c.isEmpty {
            let calls = [e.frame.source.description, e.frame.destination.description, e.aprs.addressee,
                         e.aprs.thirdPartySource ?? "", e.aprs.objectName ?? ""].map { $0.uppercased() }
            if !calls.contains(where: { $0.hasPrefix(c) }) { return false }
        }
        let t = text.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty, !(e.text.localizedCaseInsensitiveContains(t) || e.frame.infoText.localizedCaseInsensitiveContains(t)) {
            return false
        }
        return true
    }
}

// MARK: Message retry

/// An unacknowledged numbered message: resent up to `maxRetries` times, `interval`
/// apart, only while the satellite is above its minimum elevation.
struct PacketMessageRetry: Equatable, Sendable {
    static let maxRetries = 2
    static let interval: TimeInterval = 30
    /// Give up on a message that never got its retries out (satellite set).
    static let giveUpAfter: TimeInterval = 15 * 60

    enum Action: Equatable, Sendable { case wait, resend, giveUp }

    let id: String
    let logID: UUID
    let frame: AX25Frame
    let firstSent: Date
    /// The satellite it was sent through (its via path is baked into `frame`).
    var satelliteID: UInt? = nil
    var retries = 0
    var nextAt: Date

    init(id: String, logID: UUID, frame: AX25Frame, firstSent: Date, satelliteID: UInt? = nil) {
        self.id = id; self.logID = logID; self.frame = frame; self.firstSent = firstSent
        self.satelliteID = satelliteID
        nextAt = firstSent.addingTimeInterval(Self.interval)
    }

    func action(now: Date, satelliteUp: Bool, enabled: Bool) -> Action {
        guard now >= nextAt else { return .wait }
        if retries >= Self.maxRetries || now.timeIntervalSince(firstSent) > Self.giveUpAfter { return .giveUp }
        return enabled && satelliteUp ? .resend : .wait
    }

    mutating func didResend(at now: Date) {
        retries += 1
        nextAt = now.addingTimeInterval(Self.interval)
    }
}

// MARK: Pass log

/// One frame in the persistent pass log.
struct PacketLogRecord: Codable, Equatable, Sendable, Identifiable {
    enum Direction: String, Codable, Sendable { case received = "rx", sent = "tx" }
    var id = UUID()
    var date: Date
    var direction: Direction
    var source: String
    var destination: String
    /// Via path in TNC2 form, `*` after the digipeater that repeated it.
    var path: [String] = []
    var info: String
    /// Heard through a digipeater (an H bit set).
    var digipeated = false
    /// Our own frame heard back through the digipeater.
    var ownDigipeated = false
    /// Sent frames: seconds until the digipeated copy came back.
    var digipeatDelay: Double?
    var toMe = false
    /// A resend of an unacknowledged message.
    var retry = false

    init(date: Date, direction: Direction, frame: AX25Frame) {
        self.date = date
        self.direction = direction
        source = frame.source.description
        destination = frame.destination.description
        path = frame.pathText
        info = frame.infoText
        digipeated = frame.wasDigipeated
    }

    /// The log entry's record, sharing its id (so a later digipeat delay finds it).
    init(entry: PacketLogEntry) {
        self.init(date: entry.date, direction: entry.direction == .sent ? .sent : .received, frame: entry.frame)
        id = entry.id
        ownDigipeated = entry.ownDigipeated
        digipeatDelay = entry.digipeatDelay
        toMe = entry.toMe
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? def }
        id = v(.id, UUID()); date = v(.date, Date.distantPast); direction = v(.direction, .received)
        source = v(.source, ""); destination = v(.destination, ""); path = v(.path, [])
        info = v(.info, ""); digipeated = v(.digipeated, false); ownDigipeated = v(.ownDigipeated, false)
        digipeatDelay = (try? c.decodeIfPresent(Double.self, forKey: .digipeatDelay)) ?? nil
        toMe = v(.toMe, false); retry = v(.retry, false)
    }

    /// `SRC>DEST,PATH*:info` on one line.
    var tnc2: String {
        let clean = info.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        return "\(source)>" + ([destination] + path).joined(separator: ",") + ":" + clean
    }
}

/// A pass (or session): every frame received and sent while packet ran on one
/// satellite, until a gap of `PacketEngine.sessionGap`.
struct PacketSession: Codable, Identifiable, Equatable, Sendable {
    static let maxRecords = 5000
    var id = UUID()
    var start: Date
    var end: Date
    var satellite: String
    var norad: UInt?
    var myCall: String
    var records: [PacketLogRecord] = []

    init(start: Date, end: Date, satellite: String, norad: UInt?, myCall: String, records: [PacketLogRecord] = []) {
        self.start = start; self.end = end; self.satellite = satellite; self.norad = norad
        self.myCall = myCall; self.records = records
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? def }
        id = v(.id, UUID()); start = v(.start, Date.distantPast); end = v(.end, start)
        satellite = v(.satellite, ""); norad = (try? c.decodeIfPresent(UInt.self, forKey: .norad)) ?? nil
        myCall = v(.myCall, ""); records = v(.records, [])
    }

    var stats: PacketSessionStats { PacketSessionStats.compute(records) }
}

/// Per-pass statistics.
struct PacketSessionStats: Equatable, Sendable {
    var framesHeard = 0
    var stationsHeard = 0
    var sent = 0
    var digipeated = 0
    /// Digipeated / sent, nil when nothing was sent.
    var successPercent: Int?
    var medianDelay: Double?
    var framesPerMinute = 0.0

    nonisolated static func compute(_ records: [PacketLogRecord]) -> PacketSessionStats {
        var s = PacketSessionStats()
        let heard = records.filter { $0.direction == .received && !$0.ownDigipeated }
        let sent = records.filter { $0.direction == .sent && !$0.retry }
        s.framesHeard = heard.count
        s.stationsHeard = Set(heard.map(\.source)).count
        s.sent = sent.count
        let delays = sent.compactMap(\.digipeatDelay).sorted()
        s.digipeated = delays.count
        if !sent.isEmpty { s.successPercent = Int((Double(delays.count) / Double(sent.count) * 100).rounded()) }
        if !delays.isEmpty {
            let n = delays.count
            s.medianDelay = n % 2 == 1 ? delays[n / 2] : (delays[n / 2 - 1] + delays[n / 2]) / 2
        }
        if let first = heard.first?.date, let last = heard.last?.date {
            s.framesPerMinute = Double(heard.count) / max(1, last.timeIntervalSince(first) / 60)
        }
        return s
    }

    var summary: String {
        var parts = [String(localized: "\(framesHeard) frames heard"), String(localized: "\(stationsHeard) stations")]
        parts.append(String(localized: "sent \(sent), digipeated \(digipeated)") + (successPercent.map { " (\($0) %)" } ?? ""))
        if let d = medianDelay { parts.append(String(format: String(localized: "median delay %.1f s"), d)) }
        parts.append(String(format: String(localized: "%.1f frames/min"), framesPerMinute))
        return parts.joined(separator: " · ")
    }
}

/// TNC2/UISS-style text and CSV exports of a session.
enum PacketSessionExport {
    nonisolated static func utc(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss'Z'"
        return f.string(from: d)
    }

    /// `# header` lines, then one `2026-11-09 14:05:03Z RX SRC>DEST,PATH*:info` per frame.
    nonisolated static func tnc2(_ s: PacketSession) -> String {
        var lines = ["# OrbitDeck packet log — \(s.satellite.isEmpty ? "no satellite" : s.satellite)"
                     + (s.norad.map { " (\($0))" } ?? "") + " — \(s.myCall)",
                     "# \(utc(s.start)) to \(utc(s.end))",
                     "# \(s.stats.summary)"]
        for r in s.records {
            let tag = r.direction == .sent ? (r.retry ? "TX retry" : "TX") : "RX"
            lines.append("\(utc(r.date)) \(tag) \(r.tnc2)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    nonisolated static func csv(_ s: PacketSession) -> String {
        var lines = ["utc,direction,source,destination,path,info,digipeated,own_digipeated,digipeat_delay_s,to_me,retry"]
        for r in s.records {
            let fields = [utc(r.date), r.direction.rawValue, r.source, r.destination, r.path.joined(separator: ","),
                          r.info, r.digipeated ? "1" : "0", r.ownDigipeated ? "1" : "0",
                          r.digipeatDelay.map { String(format: "%.1f", $0) } ?? "", r.toMe ? "1" : "0", r.retry ? "1" : "0"]
            lines.append(fields.map(csvField).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// RFC 4180 quoting; text starting like a spreadsheet formula is prefixed with `'`.
    nonisolated static func csvField(_ value: String) -> String {
        var v = value
        if let first = v.first, "=+@".contains(first) { v = "'" + v }
        guard v.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return v }
        return "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// "OrbitDeck-packet-ISS-20261109-1405".
    nonisolated static func fileStem(_ s: PacketSession) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmm"
        let sat = s.satellite.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return "OrbitDeck-packet-\(sat.isEmpty ? "session" : sat)-\(f.string(from: s.start))"
    }

    /// Write both exports to the temporary directory, for ShareLink.
    nonisolated static func writeFiles(_ s: PacketSession) -> (text: URL, csv: URL)? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PacketExport", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stem = fileStem(s)
        let text = dir.appendingPathComponent(stem + ".txt"), csvURL = dir.appendingPathComponent(stem + ".csv")
        do {
            try Data(tnc2(s).utf8).write(to: text, options: .atomic)
            try Data(csv(s).utf8).write(to: csvURL, options: .atomic)
            return (text, csvURL)
        } catch {
            return nil
        }
    }
}

/// Session files in Application Support/PacketSessions, one JSON file per session
/// named `<start epoch>-<id>.json`; the newest `keep` are kept. All I/O runs on the
/// caller's serial queue (the helpers below are nonisolated so their closures are too).
enum PacketSessionFiles {
    nonisolated static let keep = 30

    nonisolated static var directory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PacketSessions", isDirectory: true)
    }

    nonisolated static func fileName(_ s: PacketSession) -> String {
        "\(Int(max(0, s.start.timeIntervalSince1970)))-\(s.id.uuidString).json"
    }

    nonisolated static func files() -> [URL] {
        guard let dir = directory,
              let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return urls.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    nonisolated static func save(_ s: PacketSession) {
        guard let dir = directory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(s) else { return }
        try? data.write(to: dir.appendingPathComponent(fileName(s)), options: .atomic)
    }

    nonisolated static func loadAll() -> [PacketSession] {
        files().compactMap { url in (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(PacketSession.self, from: $0) } }
    }

    nonisolated static func delete(_ id: UUID) {
        for url in files() where url.lastPathComponent.contains(id.uuidString) { try? FileManager.default.removeItem(at: url) }
    }

    /// Keep the newest `keep` files (plus `except`).
    nonisolated static func prune(keep: Int, except: UUID?) {
        let all = files().filter { url in except.map { !url.lastPathComponent.contains($0.uuidString) } ?? true }
        for url in all.dropFirst(max(0, keep)) { try? FileManager.default.removeItem(at: url) }
    }

    nonisolated static func saveAsync(_ s: PacketSession, on queue: DispatchQueue) { queue.async { save(s) } }
    nonisolated static func deleteAsync(_ id: UUID, on queue: DispatchQueue) { queue.async { delete(id) } }
    nonisolated static func pruneAsync(on queue: DispatchQueue, keep: Int, except: UUID?) {
        queue.async { prune(keep: keep, except: except) }
    }
    nonisolated static func loadAllAsync(on queue: DispatchQueue) async -> [PacketSession] {
        await withCheckedContinuation { (cont: CheckedContinuation<[PacketSession], Never>) in
            queue.async { cont.resume(returning: loadAll()) }
        }
    }
}

// MARK: APRS-IS satgate rules

/// RF → APRS-IS gating rules (aprs-is.net "IGate details" / q-construct docs):
///  • only UI frames with PID F0 and a non-empty info field, cut at the first CR/LF;
///  • never our own frames (our RF call or the satgate login);
///  • never a frame whose path holds TCPIP, TCPXX, NOGATE or RFONLY (or a q construct);
///  • never generic queries (`?`);
///  • third-party (`}`) frames are unwrapped and the inner packet gated, unless its
///    header holds TCPIP/TCPXX/NOGATE/RFONLY (Internet traffic already sent to RF);
///  • the path is kept as heard (TNC2, `*` on the repeating digipeater) with
///    `,qAR,<satgate call>` appended;
///  • the same packet (source, destination, info) only once per 30 s.
/// Nothing from APRS-IS is ever sent to RF.
enum APRSISGate {
    nonisolated static let defaultHost = "rotate.aprs2.net"
    nonisolated static let defaultPort = 14580
    nonisolated static let blocked: Set<String> = ["TCPIP", "TCPXX", "NOGATE", "RFONLY"]

    nonisolated static func isBlocked(_ element: String) -> Bool {
        let e = element.replacingOccurrences(of: "*", with: "")
        return e.hasPrefix("q") || blocked.contains(PacketText.baseCall(e))
    }

    /// The APRS-IS line (without CR LF) for a frame heard on RF, or nil when it must not be gated.
    nonisolated static func line(for frame: AX25Frame, igate: String, ownCalls: Set<String>) -> String? {
        guard frame.isUI, frame.pid == 0xF0, !igate.isEmpty else { return nil }
        guard !ownCalls.contains(frame.source.description) else { return nil }
        guard !frame.digipeaters.contains(where: { isBlocked($0.call) }) else { return nil }
        guard let raw = String(bytes: frame.info, encoding: .utf8) else { return nil }
        let info = String(raw.prefix { $0 != "\r" && $0 != "\n" })
        guard let dti = info.first, dti != "?" else { return nil }
        if dti == "}" {
            let inner = String(info.dropFirst())
            guard let colon = inner.firstIndex(of: ":") else { return nil }
            let header = String(inner[..<colon]), innerInfo = String(inner[inner.index(after: colon)...])
            guard let gt = header.firstIndex(of: ">"), AX25Address(String(header[..<gt])) != nil else { return nil }
            let fields = header[header.index(after: gt)...].split(separator: ",").map(String.init)
            guard let dest = fields.first, !dest.isEmpty, !fields.contains(where: isBlocked),
                  let innerDTI = innerInfo.first, innerDTI != "?" else { return nil }
            guard !ownCalls.contains(String(header[..<gt]).uppercased()) else { return nil }
            return "\(header),qAR,\(igate):\(innerInfo)"
        }
        return "\(frame.tnc2Header),qAR,\(igate):\(info)"
    }
}

/// Drops a packet already gated in the last `window` seconds (same source,
/// destination and info; the path is ignored, as digipeated copies differ only there).
struct APRSISDupeFilter: Sendable {
    var window: TimeInterval = 30
    private var seen: [String: Date] = [:]

    init(window: TimeInterval = 30) { self.window = window }

    nonisolated static func key(_ line: String) -> String {
        guard let colon = line.firstIndex(of: ":") else { return line }
        let header = line[..<colon]
        let srcDest = header.split(separator: ",").first.map(String.init) ?? String(header)
        return srcDest + line[colon...]
    }

    mutating func isDuplicate(_ line: String, at now: Date) -> Bool {
        seen = seen.filter { now.timeIntervalSince($0.value) < window }
        let k = Self.key(line)
        if seen[k] != nil { return true }
        seen[k] = now
        return false
    }
}

/// Receive-only satgate: logs in to APRS-IS with the operator's callsign and
/// passcode and forwards heard RF packets. It sends no filter, so the server sends
/// nothing back but keepalives — and nothing is ever transmitted from it.
@MainActor
final class PacketSatgate: NearbyTCPFeed {
    @Published private(set) var gatedCount = 0
    /// nil until the server's `# logresp` line.
    @Published private(set) var verified: Bool?
    @Published private(set) var serverLine = ""

    var host = APRSISGate.defaultHost
    var port = UInt16(APRSISGate.defaultPort)
    var login = ""
    var passcode = ""
    private var dupes = APRSISDupeFilter()

    init() { super.init(label: "satgate", idleTimeout: 120, telnet: false) }

    override func endpoint() -> (host: String, port: UInt16)? {
        guard login.count >= 3 else { state = .failed("Set your callsign in Settings first."); return nil }
        guard let code = Int(passcode), code >= 0 else { state = .failed("Enter your APRS-IS passcode in Setup."); return nil }
        guard !host.isEmpty, port > 0 else { state = .failed("Enter the APRS-IS server."); return nil }
        return (host, port)
    }

    override func didConnect() {
        verified = nil; serverLine = ""
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
        sendRaw("user \(login) pass \(passcode) vers OrbitDeck \(version)\r\n")
    }

    override func didReceive(_ lines: [String]) {
        for line in lines where line.hasPrefix("#") {
            let l = line.lowercased()
            guard l.contains("logresp") else { continue }
            serverLine = String(line.dropFirst(2))
            verified = l.contains(" verified")
        }
    }

    /// Gate a frame heard on RF (see `APRSISGate`). Returns true when it was sent.
    @discardableResult
    func gate(_ frame: AX25Frame, ownCalls: Set<String>) -> Bool {
        guard state == .connected, verified == true,
              let line = APRSISGate.line(for: frame, igate: login, ownCalls: ownCalls),
              !dupes.isDuplicate(line, at: Date()) else { return false }
        sendRaw(line + "\r\n")
        gatedCount += 1
        return true
    }

    override func stop() {
        super.stop()
        verified = nil
    }
}

// MARK: KISS over TCP

/// KISS TNC over TCP (Direwolf, UZ7HO soundmodem, a LAN TNC; port 8001 by default).
/// A `CATTransport`, so the engine's KISS read/write path is shared with BLE. All
/// state is confined to `queue` except `connected` (lock).
final class KISSTCPTransport: CATTransport, @unchecked Sendable {
    private let host: String
    private let port: UInt16
    private let queue = DispatchQueue(label: "org.orbitdeck.packet.kisstcp")
    private let lock = NSLock()
    private var conn: NWConnection?
    private var generation = 0
    private var connectCont: CheckedContinuation<Void, Error>?
    private var rx: [UInt8] = []
    private var waiter: CheckedContinuation<[UInt8], Never>?
    private var waiterID = 0
    private var connected = false
    private var disconnectHandler: (@Sendable () -> Void)?

    var onDisconnect: (@Sendable () -> Void)? {
        get { lock.withLock { disconnectHandler } }
        set { lock.withLock { disconnectHandler = newValue } }
    }

    var isConnected: Bool { lock.withLock { connected } }

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { self.open(cont) }
        }
    }

    private func open(_ cont: CheckedContinuation<Void, Error>) {
        teardown()
        let gen = generation
        guard !host.isEmpty, let p = NWEndpoint.Port(rawValue: port) else {
            cont.resume(throwing: CATError.network(String(localized: "Invalid KISS host or port"))); return
        }
        connectCont = cont
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.connectionTimeout = 10
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: NWParameters(tls: nil, tcp: tcp))
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self, gen == self.generation else { return }
            switch state {
            case .ready:
                self.lock.withLock { self.connected = true }
                self.receive(c, gen)
                if let cc = self.connectCont { self.connectCont = nil; cc.resume() }
            case .failed(let e), .waiting(let e):
                self.dropped(e.localizedDescription)
            default:
                break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 12) {
            guard gen == self.generation, let cc = self.connectCont else { return }
            self.connectCont = nil
            self.teardown()
            cc.resume(throwing: CATError.connectTimeout)
        }
    }

    /// Connect failure, or a live drop (reported once through `onDisconnect`).
    private func dropped(_ reason: String) {
        if let cc = connectCont {
            connectCont = nil
            teardown()
            cc.resume(throwing: CATError.network(reason))
            return
        }
        let was = lock.withLock { () -> Bool in let w = connected; connected = false; return w }
        teardown()
        if was { onDisconnect?() }
    }

    private func teardown() {
        generation += 1
        conn?.cancel(); conn = nil
        lock.withLock { connected = false }
        if let w = waiter { waiter = nil; let out = rx; rx = []; w.resume(returning: out) }
    }

    private func receive(_ c: NWConnection, _ gen: Int) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, gen == self.generation else { return }
            if let data, !data.isEmpty {
                self.rx.append(contentsOf: data)
                if self.rx.count > 262_144 { self.rx.removeFirst(self.rx.count - 262_144) }
                if let w = self.waiter { self.waiter = nil; let out = self.rx; self.rx = []; w.resume(returning: out) }
            }
            if let error { self.dropped(error.localizedDescription) }
            else if complete { self.dropped(String(localized: "Closed by the TNC")) }
            else { self.receive(c, gen) }
        }
    }

    func disconnect() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                if let cc = self.connectCont { self.connectCont = nil; cc.resume(throwing: CancellationError()) }
                self.teardown()
                cont.resume()
            }
        }
    }

    func send(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let c = self.conn, self.isConnected else { cont.resume(throwing: CATError.notConnected); return }
                c.send(content: Data(bytes), completion: .contentProcessed { error in
                    if let error { cont.resume(throwing: CATError.network(error.localizedDescription)) } else { cont.resume() }
                })
            }
        }
    }

    /// Bytes received so far, waiting up to `maxWait` for the first (always waits
    /// when disconnected, so a reader loop never spins).
    func readAvailable(maxWait: TimeInterval) async -> [UInt8] {
        await withCheckedContinuation { (cont: CheckedContinuation<[UInt8], Never>) in
            queue.async {
                if !self.rx.isEmpty { let out = self.rx; self.rx = []; cont.resume(returning: out); return }
                if let old = self.waiter { self.waiter = nil; old.resume(returning: []) }
                self.waiterID += 1
                let id = self.waiterID
                self.waiter = cont
                self.queue.asyncAfter(deadline: .now() + max(0.01, maxWait)) {
                    guard self.waiterID == id, let w = self.waiter else { return }
                    self.waiter = nil
                    w.resume(returning: [])
                }
            }
        }
    }
}

// ###########################################################################
// MARK: - CW decoder
//
//  Receive-only Morse decoder for the Home CW card. Kept in this file (rather than
//  its own) because new source files have to be added to the Xcode target by hand.
// ###########################################################################
//
//  Signal path (all on the decoder's work queue, never the main thread):
//   1. Decimate the shared capture (48 kHz USB / 16 kHz network) to ~8 kHz with an
//      FIR low-pass (vDSP_desamp).
//   2. A 1024-point FFT (128 ms, 7.8 Hz bins) every 64 ms feeds the waterfall strip
//      and the tone search. A bin qualifies as a carrier when it is keyed 10 dB
//      above the floor in a good share of recent frames (noise almost never is); the
//      strongest qualifying bin that holds still is acquired as the pitch. The last
//      second of audio is then replayed through the detector so the first characters
//      of an over aren't lost to the acquisition delay. AFC nudges the pitch toward
//      the peak of each keyed frame (satellite Doppler residual, the operator's dial).
//      The tone's averaged SNR against the median floor is the squelch.
//   3. Tone detector: a complex NCO mixes the pitch to DC; a 4th-order Butterworth
//      low-pass on I and Q (cutoff = bandwidth/2) is the narrow band-pass, and |I+jQ|
//      decimated to a 1 ms envelope is the keying waveform.
//   4. Adaptive threshold between running signal and noise-floor estimates, with
//      hysteresis and a debounce of ~¼ dit; nothing keys while the squelch is shut.
//   5. Timing: mark durations are clustered (2-means on log duration) into dits and
//      dahs for the speed estimate; inter-character gaps are clustered separately to
//      place the word-space threshold, which keeps Farnsworth-spaced code readable.
//
//  The demodulator is a plain class driven by sample count only (no clocks), so the
//  unit tests feed it synthesized audio directly.

/// International (ITU-R M.1677) Morse code, plus the common prosigns.
enum CWMorse {
    /// Character → code. `+`, `=`, `(` and `&` share their codes with the AR, BT, KN and
    /// AS prosigns; those decode as the prosign, which is how hams send them.
    static let codes: [Character: String] = [
        "A": ".-", "B": "-...", "C": "-.-.", "D": "-..", "E": ".", "F": "..-.", "G": "--.",
        "H": "....", "I": "..", "J": ".---", "K": "-.-", "L": ".-..", "M": "--", "N": "-.",
        "O": "---", "P": ".--.", "Q": "--.-", "R": ".-.", "S": "...", "T": "-", "U": "..-",
        "V": "...-", "W": ".--", "X": "-..-", "Y": "-.--", "Z": "--..",
        "0": "-----", "1": ".----", "2": "..---", "3": "...--", "4": "....-",
        "5": ".....", "6": "-....", "7": "--...", "8": "---..", "9": "----.",
        ".": ".-.-.-", ",": "--..--", "?": "..--..", "'": ".----.", "!": "-.-.--",
        "/": "-..-.", "(": "-.--.", ")": "-.--.-", "&": ".-...", ":": "---...",
        ";": "-.-.-.", "=": "-...-", "+": ".-.-.", "-": "-....-", "_": "..--.-",
        "\"": ".-..-.", "$": "...-..-", "@": ".--.-."
    ]

    /// Prosigns (sent as one run-together character) → code. HH is the error sign.
    static let prosigns: [String: String] = [
        "AR": ".-.-.", "SK": "...-.-", "BT": "-...-", "KN": "-.--.", "AS": ".-...",
        "BK": "-...-.-", "CL": "-.-..-..", "HH": "........"
    ]

    /// Shown for an element sequence that isn't in the table.
    static let unknown = "*"

    private static let table: [String: String] = {
        var t: [String: String] = [:]
        for (ch, code) in codes { t[code] = String(ch) }
        for (name, code) in prosigns { t[code] = "<\(name)>" }
        return t
    }()

    /// Decode one character's elements (`.` / `-`). A run of 8 or more dits is the
    /// error sign; anything else not in the table is `unknown`.
    static func decode(_ elements: String) -> String {
        if let s = table[elements] { return s }
        if elements.count >= 8, elements.allSatisfy({ $0 == "." }) { return "<HH>" }
        return unknown
    }

    /// Element codes for `text`, one per character, with `<AR>`-style prosigns and `" "`
    /// for each word break. Characters with no Morse code are skipped.
    static func encode(_ text: String) -> [String] {
        var out: [String] = []
        var rest = Substring(text.uppercased())
        while let c = rest.first {
            if c == "<", let close = rest.firstIndex(of: ">"),
               let code = prosigns[String(rest[rest.index(after: rest.startIndex)..<close])] {
                out.append(code); rest = rest[rest.index(after: close)...]; continue
            }
            if c == " " {
                if let last = out.last, last != " " { out.append(" ") }
            } else if let code = codes[c] {
                out.append(code)
            }
            rest = rest.dropFirst()
        }
        while out.last == " " { out.removeLast() }
        return out
    }

    /// Whether a decoded word looks like an amateur callsign (`N8HM`, `2E0ABC`,
    /// `VE3/K1ABC`, `K1ABC/P`): FT4's callsign-token rules, and a base call of an optional
    /// 1–3 character prefix, a digit, and a 1–4 letter suffix. Rules out reports such as
    /// 5NN / 599 and grid squares.
    static func isCallsign(_ word: String) -> Bool {
        guard word != "<...>", FT4Engine.isCallToken(word) else { return false }
        let parts = word.components(separatedBy: "/")
        let base = parts.max { $0.count < $1.count } ?? word
        let chars = Array(base)
        guard (3...8).contains(chars.count) else { return false }
        // Last digit splits prefix / suffix; the suffix is all letters.
        guard let d = chars.lastIndex(where: { $0.isNumber }), d >= 1, d < chars.count - 1 else { return false }
        let prefix = chars[..<d], suffix = chars[(d + 1)...]
        guard prefix.count <= 3, (1...4).contains(suffix.count) else { return false }
        guard suffix.allSatisfy({ $0.isLetter }) else { return false }
        // A prefix that is only digits isn't a callsign (e.g. "55N").
        return prefix.contains { $0.isLetter }
    }
}

/// How the CW keyer sends.
enum CWKeyerMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The radio's own keyer over CAT when the radio has one, otherwise MCW audio.
    case auto
    /// Always MCW: a keyed tone through the audio interface (SSB or FM uplink).
    case mcw

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: String(localized: "Radio keyer")
        case .mcw: String(localized: "MCW audio")
        }
    }
}

/// Which decoder turns the CW audio into text.
enum CWDecoderEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The DeepCW neural network (bundled Core ML model).
    case deepCW
    /// OrbitDeck's tone-tracking demodulator.
    case classic

    var id: String { rawValue }
    var label: String {
        switch self {
        case .deepCW: "DeepCW"
        case .classic: "Classic"
        }
    }
}

/// CW decoder settings (persisted as one JSON blob; every field decodes tolerantly so
/// settings saved by an older or newer build still load).
struct CWSettings: Codable, Equatable, Sendable {
    /// Text decoder. DeepCW falls back to Classic when its model isn't bundled.
    var engine: CWDecoderEngine = .deepCW
    /// Tone search range (Hz of audio).
    var searchLowHz: Double = 300
    var searchHighHz: Double = 1200
    /// Detector bandwidth (Hz): 50, 100 or 200.
    var bandwidthHz: Double = 100
    /// Minimum envelope SNR (dB) before marks are decoded.
    var squelchDb: Double = 8
    /// Speed range for the adaptive estimate (WPM).
    var minWPM: Double = 5
    var maxWPM: Double = 50
    /// Decode at a fixed speed instead of estimating it.
    var fixedSpeed = false
    var fixedWPM: Double = 20
    /// Track the pitch as it drifts.
    var afc = true
    /// Show a UTC time at the start of each transcript line.
    var timestamps = false
    /// CW sending (`CWKeyer`): through the radio's own keyer over CAT, or as MCW audio.
    var keyerEnabled = false
    /// Keyer speed, pushed to the radio on connect and when it changes (and the MCW speed).
    var keyerWPM: Double = 20
    /// The F1…F12 macro slots.
    var macros: [CWMacro] = CWMacro.defaults
    /// How CW is sent: the radio's keyer when it has one over CAT (else MCW), or always MCW.
    var keyerMethod: CWKeyerMethod = .auto
    /// MCW: the keyed audio tone (Hz) played into the radio's audio input.
    var mcwToneHz: Double = 700
    /// MCW: tone amplitude (0…1, before the audio interface's TX gain).
    var mcwLevel: Double = 0.5

    static let key = "orbitdeck.cw.settings"
    static let bandwidths: [Double] = [50, 100, 200]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CWSettings()
        searchLowHz = (try? c.decodeIfPresent(Double.self, forKey: .searchLowHz)) ?? d.searchLowHz
        searchHighHz = (try? c.decodeIfPresent(Double.self, forKey: .searchHighHz)) ?? d.searchHighHz
        bandwidthHz = (try? c.decodeIfPresent(Double.self, forKey: .bandwidthHz)) ?? d.bandwidthHz
        squelchDb = (try? c.decodeIfPresent(Double.self, forKey: .squelchDb)) ?? d.squelchDb
        minWPM = (try? c.decodeIfPresent(Double.self, forKey: .minWPM)) ?? d.minWPM
        maxWPM = (try? c.decodeIfPresent(Double.self, forKey: .maxWPM)) ?? d.maxWPM
        fixedSpeed = (try? c.decodeIfPresent(Bool.self, forKey: .fixedSpeed)) ?? d.fixedSpeed
        fixedWPM = (try? c.decodeIfPresent(Double.self, forKey: .fixedWPM)) ?? d.fixedWPM
        afc = (try? c.decodeIfPresent(Bool.self, forKey: .afc)) ?? d.afc
        timestamps = (try? c.decodeIfPresent(Bool.self, forKey: .timestamps)) ?? d.timestamps
        engine = (try? c.decodeIfPresent(CWDecoderEngine.self, forKey: .engine)) ?? d.engine
        keyerEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .keyerEnabled)) ?? d.keyerEnabled
        keyerWPM = (try? c.decodeIfPresent(Double.self, forKey: .keyerWPM)) ?? d.keyerWPM
        macros = (try? c.decodeIfPresent([CWMacro].self, forKey: .macros)) ?? d.macros
        keyerMethod = (try? c.decodeIfPresent(CWKeyerMethod.self, forKey: .keyerMethod)) ?? d.keyerMethod
        mcwToneHz = (try? c.decodeIfPresent(Double.self, forKey: .mcwToneHz)) ?? d.mcwToneHz
        mcwLevel = (try? c.decodeIfPresent(Double.self, forKey: .mcwLevel)) ?? d.mcwLevel
    }

    static func load() -> CWSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(CWSettings.self, from: data) else { return CWSettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    /// Sanitized copy: ordered, in-range values (a hand-edited or partial blob can't
    /// produce an empty search range or an inverted speed range).
    var normalized: CWSettings {
        var s = self
        s.searchLowHz = min(max(100, s.searchLowHz), 2400)
        s.searchHighHz = min(max(s.searchLowHz + 100, s.searchHighHz), 2500)
        s.bandwidthHz = min(max(25, s.bandwidthHz), 400)
        s.squelchDb = min(max(0, s.squelchDb), 30)
        s.minWPM = min(max(5, s.minWPM), 45)
        s.maxWPM = min(max(s.minWPM + 5, s.maxWPM), 60)
        s.fixedWPM = min(max(5, s.fixedWPM), 60)
        s.keyerWPM = min(max(5, s.keyerWPM.rounded()), 60)
        s.mcwToneHz = min(max(300, s.mcwToneHz.rounded()), 1500)
        s.mcwLevel = min(max(0.02, s.mcwLevel), 1)
        // Always twelve slots: pad a short list with the defaults, drop extras.
        if s.macros.count < CWMacro.defaults.count { s.macros += CWMacro.defaults.dropFirst(s.macros.count) }
        if s.macros.count > CWMacro.defaults.count { s.macros = Array(s.macros.prefix(CWMacro.defaults.count)) }
        return s
    }
}

/// One RBJ biquad section (Direct Form I), Double precision.
private struct CWBiquad {
    private var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    init() {}
    /// Low-pass at `fc` Hz with quality `q`.
    init(lowpass fc: Double, q: Double, rate: Double) {
        let w0 = 2 * Double.pi * fc / rate
        let alpha = sin(w0) / (2 * q), cw = cos(w0), a0 = 1 + alpha
        b0 = (1 - cw) / 2 / a0; b1 = (1 - cw) / a0; b2 = b0
        a1 = -2 * cw / a0; a2 = (1 - alpha) / a0
    }
    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

/// The CW signal chain: decimation → tone search/AFC → narrow detector → adaptive
/// threshold → timing → text. Not thread-safe; drive it from one queue.
final class CWDemodulator: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        var pitchHz: Double
        var acquired: Bool
        var wpm: Double
        var snrDb: Double
        var markOn: Bool
    }

    let inputRate: Double
    /// Rate after decimation (~8 kHz).
    let rate: Double
    private(set) var settings: CWSettings

    // Decimation.
    private let decim: Int
    private let taps: [Float]
    private var carry: [Float] = []

    // Spectrum / tone search.
    static let fftSize = 1024
    private let hop = 512
    private let analyzer = SpectrumAnalyzer(n: CWDemodulator.fftSize)
    private var specBuf: [Float] = []
    private var sinceFFT = 0
    private var avgPow: [Float] = []
    private var hitRate: [Float] = []
    private var candidateBin = -1
    private var candidateFrames = 0
    private var weakFrames = 0
    private var rows: [[Float]] = []
    var binHz: Double { rate / Double(Self.fftSize) }

    // Pre-roll replayed into the detector on acquisition.
    private var preroll: [Float]
    private var prerollIndex = 0
    private var prerollCount = 0

    // Tone detector.
    private(set) var pitchHz: Double = 700
    private(set) var acquired = false
    /// Freeze the pitch: no automatic acquisition and no AFC.
    var pitchLocked = false {
        didSet { if pitchLocked && !acquired { beginTracking(replay: false) } }
    }
    private var phase = 0.0
    private var lpI = (CWBiquad(), CWBiquad()), lpQ = (CWBiquad(), CWBiquad())
    private let envDecim: Int
    private let envMs: Double
    private var envCount = 0

    // Levels.
    private var noise = 0.0, sig = 0.0
    private var levelsReady = false
    private var warmup: [Double] = []
    private var rawMark = false
    /// Tone SNR (dB): averaged spectrum at the pitch over the median floor.
    private(set) var toneDb = 0.0
    private var gateOpen = false
    /// Envelope collected while the pre-roll is replayed (nil when not replaying).
    private var replayEnv: [Double]?

    // Timing (ms of envelope time).
    private var t = 0.0
    private var mark = false
    private var stateStart = 0.0
    private var pendingSince: Double?
    /// Mark durations (ms) of the character in progress. They're classified into dits
    /// and dahs only when the character ends, against the speed estimate as it stands
    /// then — so the first character of an over isn't misread while the estimate is
    /// still converging.
    private var symbol: [Double] = []
    private(set) var ditMs = 60.0
    private var marks: [Double] = []
    private var elementGaps: [Double] = []
    private var gaps: [Double] = []
    private var wordGapDits = 5.0
    private var wordSpaceDone = true
    private var lineDone = true
    private var printedOnLine = false
    private var output: [String] = []

    init(inputRate: Double, settings: CWSettings = CWSettings()) {
        self.inputRate = inputRate
        let d = max(1, Int(inputRate / 8000))
        decim = d
        rate = inputRate / Double(d)
        self.settings = settings.normalized
        // Windowed-sinc low-pass at 3 kHz for the decimator (Hamming window).
        if d > 1 {
            let n = 8 * d + 1, fc = 3000.0 / inputRate, mid = Double(n - 1) / 2
            var h = (0..<n).map { i -> Double in
                let x = Double(i) - mid
                let sinc = x == 0 ? 2 * fc : sin(2 * Double.pi * fc * x) / (Double.pi * x)
                return sinc * (0.54 - 0.46 * cos(2 * Double.pi * Double(i) / Double(n - 1)))
            }
            let sum = h.reduce(0, +); h = h.map { $0 / sum }
            taps = h.map(Float.init)
        } else {
            taps = [1]
        }
        envDecim = max(1, Int((rate / 1000).rounded()))
        envMs = Double(envDecim) / rate * 1000
        preroll = [Float](repeating: 0, count: Int(rate * 1.0))
        pitchHz = (self.settings.searchLowHz + self.settings.searchHighHz) / 2
        ditMs = 1200 / (self.settings.fixedSpeed ? self.settings.fixedWPM : 20)
        clampDit()
        designFilters()
    }

    // MARK: Control

    func update(_ s: CWSettings) {
        let s = s.normalized
        let old = settings
        settings = s
        if s.bandwidthHz != old.bandwidthHz { designFilters() }
        if s.fixedSpeed { ditMs = 1200 / s.fixedWPM }
        clampDit()
        if s.searchLowHz != old.searchLowHz || s.searchHighHz != old.searchHighHz {
            avgPow = []
            if pitchHz < s.searchLowHz || pitchHz > s.searchHighHz {
                pitchHz = min(max(pitchHz, s.searchLowHz), s.searchHighHz)
                if !pitchLocked { release() }
            }
        }
    }

    /// Manually set the pitch (a tap on the spectrum). Tracking starts there at once.
    func setPitch(_ hz: Double) {
        pitchHz = min(max(hz, settings.searchLowHz), settings.searchHighHz)
        candidateFrames = 0
        beginTracking(replay: false)
    }

    /// Characters decoded since the last call: single characters / `<AR>` prosigns,
    /// `" "` for a word space and `"\n"` after a long silence.
    func drainText() -> [String] {
        defer { output.removeAll(keepingCapacity: true) }
        return output
    }

    /// Spectrum rows (dB, search range only, oldest first) since the last call.
    func drainRows() -> [[Float]] {
        defer { rows.removeAll(keepingCapacity: true) }
        return rows
    }

    /// Bin range of the search window in the spectrum rows.
    var searchBins: ClosedRange<Int> {
        let half = Self.fftSize / 2
        let lo = max(1, Int((settings.searchLowHz / binHz).rounded(.up)))
        let hi = min(half - 2, Int(settings.searchHighHz / binHz))
        return lo...max(lo, hi)
    }

    var snapshot: Snapshot {
        Snapshot(pitchHz: pitchHz, acquired: acquired, wpm: 1200 / ditMs,
                 snrDb: acquired ? toneDb : 0, markOn: mark)
    }

    /// Decode whatever is still in progress (on stop).
    func flush() {
        if !symbol.isEmpty { emitSymbol() }
    }

    // MARK: Processing

    func process(_ input: [Float]) {
        guard !input.isEmpty else { return }
        let block: [Float]
        if decim == 1 {
            block = input
        } else {
            carry.append(contentsOf: input)
            let L = taps.count
            guard carry.count >= L else { return }
            let n = (carry.count - L) / decim + 1
            var out = [Float](repeating: 0, count: n)
            carry.withUnsafeBufferPointer { src in
                vDSP_desamp(src.baseAddress!, vDSP_Stride(decim), taps, &out, vDSP_Length(n), vDSP_Length(L))
            }
            carry.removeFirst(n * decim)
            block = out
        }
        for y in block { step(y) }
    }

    private func step(_ y: Float) {
        preroll[prerollIndex] = y
        prerollIndex = (prerollIndex + 1) % preroll.count
        prerollCount = min(preroll.count, prerollCount + 1)
        specBuf.append(y)
        sinceFFT += 1
        if sinceFFT >= hop {
            sinceFFT = 0
            if specBuf.count > Self.fftSize { specBuf.removeFirst(specBuf.count - Self.fftSize) }
            let wasAcquired = acquired
            spectrumFrame()
            // Just acquired: the pre-roll (which already holds `y`) was replayed.
            if acquired && !wasAcquired { return }
        }
        if acquired { detect(y) }
    }

    /// One FFT frame: waterfall row, tone search, AFC, loss of signal.
    private func spectrumFrame() {
        guard specBuf.count >= Self.fftSize else { return }
        let db = analyzer.magnitudesDB(specBuf)
        guard !db.isEmpty else { return }
        let bins = searchBins
        rows.append(Array(db[bins]))
        if rows.count > 32 { rows.removeFirst(rows.count - 32) }

        let pow = db.map { powf(10, $0 / 10) }
        var instSorted = Array(pow[bins]); instSorted.sort()
        let instFloor = max(1e-12, instSorted[instSorted.count / 2])
        if avgPow.count != pow.count {
            avgPow = pow
            hitRate = [Float](repeating: 0, count: pow.count)
        } else {
            for k in bins {
                avgPow[k] += (pow[k] - avgPow[k]) * 0.15
                // How often this bin is keyed well clear (10 dB) of the floor. Noise
                // alone almost never does that, so it's what qualifies a carrier.
                hitRate[k] += ((pow[k] >= instFloor * 10 ? 1 : 0) - hitRate[k]) * 0.2
            }
        }
        var sorted = Array(avgPow[bins]); sorted.sort()
        let floor = max(1e-12, sorted[sorted.count / 2])

        // Tone SNR at the pitch (averaged power vs the median floor): the squelch.
        let pk = min(bins.upperBound, max(bins.lowerBound, Int((pitchHz / binHz).rounded())))
        let near = max(bins.lowerBound, pk - 1)...min(bins.upperBound, pk + 1)
        let here = near.map { avgPow[$0] }.max() ?? 0
        toneDb = Double(10 * log10(max(here, 1e-12) / floor))
        if toneDb >= settings.squelchDb { gateOpen = true } else if toneDb < settings.squelchDb - 2 { gateOpen = false }
        guard !pitchLocked else { return }

        if !acquired {
            // The strongest qualifying carrier, if it holds still for a few frames.
            var best = -1
            for k in bins where hitRate[k] >= 0.25 && (best < 0 || avgPow[k] > avgPow[best]) { best = k }
            if best >= 0, 10 * log10(avgPow[best] / floor) >= Float(max(6, settings.squelchDb)) {
                if abs(best - candidateBin) <= 2 { candidateFrames += 1 } else { candidateBin = best; candidateFrames = 1 }
            } else {
                candidateFrames = 0
            }
            if candidateFrames >= 2 {
                pitchHz = interpolatedHz(db, best)
                toneDb = Double(10 * log10(avgPow[best] / floor))
                gateOpen = toneDb >= settings.squelchDb
                beginTracking(replay: true)
            }
            return
        }

        // ~8 s without the tone: let go and search again.
        weakFrames = toneDb >= 4 ? 0 : weakFrames + 1
        if weakFrames > Int(8 * rate / Double(hop)) { release(); return }

        // AFC: follow the peak of each keyed frame within the detector passband.
        if settings.afc {
            let w = max(2, Int((settings.bandwidthHz / 2) / binHz) + 1)
            let lo = max(bins.lowerBound, pk - w), hi = min(bins.upperBound, pk + w)
            guard lo < hi else { return }
            var k = lo
            for j in lo...hi where pow[j] > pow[k] { k = j }
            if pow[k] >= instFloor * 10 {
                let f = interpolatedHz(db, k)
                pitchHz += max(-6, min(6, (f - pitchHz) * 0.3))
                pitchHz = min(max(pitchHz, settings.searchLowHz), settings.searchHighHz)
            }
        }
    }

    /// Parabolic peak interpolation on the dB spectrum.
    private func interpolatedHz(_ db: [Float], _ k: Int) -> Double {
        guard k > 0, k < db.count - 1 else { return Double(k) * binHz }
        let a = Double(db[k - 1]), b = Double(db[k]), c = Double(db[k + 1])
        let den = a - 2 * b + c
        let off = den == 0 ? 0 : max(-0.5, min(0.5, 0.5 * (a - c) / den))
        return (Double(k) + off) * binHz
    }

    private func beginTracking(replay: Bool) {
        acquired = true
        weakFrames = 0
        levelsReady = false
        warmup.removeAll(keepingCapacity: true)
        rawMark = false
        mark = false; pendingSince = nil
        stateStart = t
        symbol = []
        lpI = (CWBiquad(), CWBiquad()); lpQ = (CWBiquad(), CWBiquad())
        designFilters()
        guard replay else { return }
        // Run the pre-roll through the detector, collecting its envelope. It mostly
        // holds noise from before the over, so rather than let a still-settling
        // threshold print that, seed the levels from it (floor = before the onset,
        // signal = the peak) and start keying at the first clear onset.
        replayEnv = []
        let n = prerollCount, cap = preroll.count
        let start = (prerollIndex - n + cap) % cap
        for i in 0..<n { detect(preroll[(start + i) % cap]) }
        let env = replayEnv ?? []
        replayEnv = nil
        let settle = min(env.count, Int(20 / envMs))         // filter start-up transient
        guard env.count > settle + 10, let peak = env[settle...].max(), peak > 0,
              let onset = env[settle...].firstIndex(where: { $0 > peak * 0.5 }) else { return }
        var before = Array(env[settle..<onset]); before.sort()
        let floorSeed = before.count >= 10 ? before[before.count / 2] : peak * 0.1
        guard peak > floorSeed * 3 else { return }              // no clear onset: start live
        noise = max(floorSeed, 1e-9); sig = peak * 0.9
        levelsReady = true
        stateStart = t
        for e in env[max(settle, onset - 5)...] { envelope(e) }
    }

    private func release() {
        flush()
        acquired = false
        candidateFrames = 0
        mark = false; pendingSince = nil
    }

    private func designFilters() {
        // 4th-order Butterworth low-pass as two biquads (Q = 0.5412, 1.3066).
        let fc = settings.bandwidthHz / 2
        lpI = (CWBiquad(lowpass: fc, q: 0.5412, rate: rate), CWBiquad(lowpass: fc, q: 1.3066, rate: rate))
        lpQ = lpI
    }

    /// Mix to DC, filter, and hand a 1 ms envelope sample to the keying detector.
    private func detect(_ y: Float) {
        phase += 2 * Double.pi * pitchHz / rate
        if phase > 2 * Double.pi { phase -= 2 * Double.pi }
        let x = Double(y)
        let i = lpI.1.process(lpI.0.process(x * cos(phase)))
        let q = lpQ.1.process(lpQ.0.process(-x * sin(phase)))
        envCount += 1
        guard envCount >= envDecim else { return }
        envCount = 0
        envelope(2 * (i * i + q * q).squareRoot())
    }

    private func envelope(_ e: Double) {
        if replayEnv != nil { replayEnv?.append(e); return }
        t += envMs
        let k = envMs   // per-ms rates below scale with the envelope step
        if !levelsReady {
            // Let the filters settle, then seed the floor from ~60 ms of envelope (the
            // pre-roll normally starts before the signal; if not, the floor falls fast).
            warmup.append(e)
            guard Double(warmup.count) * envMs >= 60 else { return }
            let skip = warmup.count / 3
            let seed = warmup[skip...].reduce(0, +) / Double(warmup.count - skip)
            noise = max(seed, 1e-9); sig = noise * 4
            levelsReady = true
            stateStart = t
        }
        // Noise floor: falls quickly, rises slowly and only between marks.
        if e < noise { noise += (e - noise) * min(1, 0.01 * k) }
        else if !rawMark { noise += (e - noise) * min(1, 0.004 * k) }
        noise = max(noise, 1e-9)
        let span = max(sig - noise, noise * 1.6)
        let hi = noise + 0.5 * span, lo = noise + 0.35 * span
        if rawMark { if e < lo { rawMark = false } } else if e > hi { rawMark = true }
        // Signal level: follows marks, and relaxes toward the floor (~3 s) in silence
        // so a fade doesn't leave the threshold stranded above the signal.
        if rawMark { sig += (e - sig) * min(1, 0.03 * k) } else { sig += (noise - sig) * min(1, 0.0003 * k) }
        sig = max(sig, noise)

        let wantMark = rawMark && gateOpen
        let debounce = min(15, max(3, ditMs * 0.25))
        if wantMark == mark {
            pendingSince = nil
        } else if let since = pendingSince {
            if t - since >= debounce { transition(toMark: wantMark, at: since) }
        } else {
            pendingSince = t
        }
        if !mark { spaceTimers() }
    }

    private func transition(toMark: Bool, at t0: Double) {
        pendingSince = nil
        let dur = t0 - stateStart
        if toMark {
            // Inter-character / word gaps, for the word-space threshold.
            if dur >= 2 * ditMs && dur < lineBreakMs && printedOnLine { noteGap(dur) }
            // Gaps inside a character are one dit long.
            if !symbol.isEmpty && dur < 2 * ditMs && !settings.fixedSpeed {
                elementGaps.append(dur)
                if elementGaps.count > 24 { elementGaps.removeFirst(elementGaps.count - 24) }
            }
        } else {
            if dur <= 1000 {               // longer is a tuning carrier, not an element
                noteMark(dur)
                symbol.append(dur)
                if symbol.count > 12 { symbol.removeFirst(symbol.count - 12) }
            } else {
                symbol = []
            }
            wordSpaceDone = false; lineDone = false
        }
        mark = toMark
        stateStart = t0
    }

    private var lineBreakMs: Double { max(3000, 30 * ditMs) }

    private func spaceTimers() {
        let el = t - stateStart
        if !symbol.isEmpty && el >= 2 * ditMs {
            emitSymbol()
        }
        if !wordSpaceDone && symbol.isEmpty && el >= wordGapDits * ditMs {
            if printedOnLine { emit(" ") }
            wordSpaceDone = true
        }
        if !lineDone && el >= lineBreakMs {
            if printedOnLine { emit("\n") }
            lineDone = true
        }
    }

    private func emitSymbol() {
        let elements = String(symbol.map { $0 < 2 * ditMs ? "." : "-" })
        symbol = []
        emit(CWMorse.decode(elements))
    }

    private func emit(_ s: String) {
        if s == "\n" {
            printedOnLine = false
        } else if s != " " {
            printedOnLine = true
        }
        output.append(s)
    }

    // MARK: Speed

    private func clampDit() {
        if settings.fixedSpeed { ditMs = 1200 / settings.fixedWPM; return }
        ditMs = min(max(ditMs, 1200 / settings.maxWPM), 1200 / settings.minWPM)
    }

    private func noteMark(_ d: Double) {
        guard !settings.fixedSpeed else { return }
        marks.append(d)
        if marks.count > 24 { marks.removeFirst(marks.count - 24) }
        if let (short, long) = Self.twoMeans(marks), long.mean / short.mean >= 2, long.mean / short.mean <= 5 {
            let fromMarks = (short.mean * Double(short.n) + long.mean / 3 * Double(long.n)) / Double(short.n + long.n)
            // Keying shaping and the threshold shorten marks and lengthen spaces by the
            // same amount, so averaging in the element gaps cancels that bias.
            let g = elementGaps.count >= 4 ? elementGaps.reduce(0, +) / Double(elementGaps.count) : 0
            ditMs = g > fromMarks * 0.5 && g < fromMarks * 2 ? (fromMarks + g) / 2 : fromMarks
        } else {
            // One cluster: all dits or all dahs, judged against the current estimate.
            let m = marks.reduce(0, +) / Double(marks.count)
            let cand = m < 2 * ditMs ? m : m / 3
            ditMs += (cand - ditMs) * 0.3
        }
        clampDit()
    }

    private func noteGap(_ g: Double) {
        gaps.append(g)
        if gaps.count > 20 { gaps.removeFirst(gaps.count - 20) }
        guard gaps.count >= 3 else { return }
        if let (short, long) = Self.twoMeans(gaps), long.mean / short.mean >= 1.6 {
            wordGapDits = (short.mean * long.mean).squareRoot() / ditMs
        } else {
            // Only one kind of gap seen so far.
            // Character gaps run ~3 dits and word gaps ~7, so a single cluster below
            // ~8.5 dits uses the standard threshold; longer ones are Farnsworth
            // character spacing, so words need a clearly longer gap.
            let m = gaps.reduce(0, +) / Double(gaps.count) / ditMs
            wordGapDits = m < 8.5 ? 5 : m * 1.5
        }
        wordGapDits = min(max(wordGapDits, 4), 40)
    }

    /// Two-cluster split of durations in the log domain (minimum within-cluster
    /// variance). Returns nil for fewer than two values.
    static func twoMeans(_ values: [Double]) -> (short: (mean: Double, n: Int), long: (mean: Double, n: Int))? {
        guard values.count >= 2 else { return nil }
        let v = values.map { log(max($0, 1e-3)) }.sorted()
        var bestK = 1, bestCost = Double.infinity
        for k in 1..<v.count {
            let a = v[..<k], b = v[k...]
            let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
            let cost = a.reduce(0) { $0 + ($1 - ma) * ($1 - ma) } + b.reduce(0) { $0 + ($1 - mb) * ($1 - mb) }
            if cost < bestCost { bestCost = cost; bestK = k }
        }
        let raw = values.sorted()
        let s = raw[..<bestK], l = raw[bestK...]
        return ((s.reduce(0, +) / Double(s.count), s.count), (l.reduce(0, +) / Double(l.count), l.count))
    }
}

// MARK: - DeepCW neural decoder
//
// DeepCW (e04/deepcw-engine, MIT License; see DigitalModes/DeepCW/LICENSE) is a small
// CTC network that reads a 400–1200 Hz log-magnitude spectrogram of 3.2 kHz audio and
// emits character probabilities. OrbitDeck bundles it converted to Core ML
// (tools/deepcw/convert_deepcw.py). The pipeline below follows the engine's MIT
// reference decoder: resample to 3.2 kHz, STFT, noise-quantile log1p normalization,
// 12 s windows every second whose CTC posteriors are blended across the overlap, then
// greedy CTC decoding that only commits text once it has stopped changing.

/// Fixed parameters of the bundled model (its model.onnx.json).
enum DeepCWSpec {
    static let sampleRate = 3200.0
    static let fftLength = 256
    static let hop = 48
    static let outputStride = 2
    /// Audio samples per output (CTC) frame.
    static let outputHop = hop * outputStride
    /// First spectrogram bin (400 Hz at 12.5 Hz per bin) and the bin count (to 1200 Hz).
    static let firstBin = 32
    static let bins = 65
    static let lowHz = 400.0, highHz = 1200.0
    /// The Core ML model runs a fixed 12 s window: 801 spectrogram frames in, 401 out.
    static let windowSamples = 38_400
    static let windowFrames = 1 + windowSamples / hop
    static let outputFrames = (windowFrames - 1) / outputStride + 1
    static let chars: [Character] = Array(",./0123456789?ABCDEFGHIJKLMNOPQRSTUVWXYZ ")
    static let classes = 42
    static let blank = 41
    static let space = 40
    static let noiseQuantile = 0.9
    static let framesPerSecond = sampleRate / Double(outputHop)
}

/// The bundled Core ML model, loaded once on first use.
enum DeepCWModel {
    private final class BundleToken {}

    /// The compiled model in the app bundle (also found from a test host, where
    /// `Bundle.main` can be the test runner).
    static let url: URL? = {
        let bundles = [Bundle.main, Bundle(for: BundleToken.self)] + Bundle.allBundles
        return bundles.lazy.compactMap { $0.url(forResource: "DeepCW", withExtension: "mlmodelc") }.first
    }()
    /// Whether the model is in the app bundle (decoding falls back to Classic if not).
    static var isAvailable: Bool { url != nil }

    nonisolated(unsafe) static let shared: MLModel? = {
        guard let url else { return nil }
        let config = MLModelConfiguration()
        // Float32 weights: the GPU keeps full precision (the Neural Engine would run
        // float16, which measurably hurts weak-signal decoding).
        config.computeUnits = .cpuAndGPU
        return try? MLModel(contentsOf: url, configuration: config)
    }()

    /// CTC log-probabilities (`outputFrames` × `classes`, row-major) for one normalized
    /// spectrogram window (`windowFrames` × `bins`, row-major).
    static func logProbs(_ spectrogram: [Float]) -> [Float]? {
        guard let model = shared else { return nil }
        return logProbs(spectrogram, model: model)
    }

    static func logProbs(_ spectrogram: [Float], model: MLModel) -> [Float]? {
        guard spectrogram.count == DeepCWSpec.windowFrames * DeepCWSpec.bins,
              let input = try? MLMultiArray(shape: [1, 1, NSNumber(value: DeepCWSpec.windowFrames),
                                                    NSNumber(value: DeepCWSpec.bins)], dataType: .float32)
        else { return nil }
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { ptr, strides in
            let rowStride = strides[2], colStride = strides[3]
            for t in 0..<DeepCWSpec.windowFrames {
                for f in 0..<DeepCWSpec.bins {
                    ptr[t * rowStride + f * colStride] = spectrogram[t * DeepCWSpec.bins + f]
                }
            }
        }
        guard let features = try? MLDictionaryFeatureProvider(dictionary: ["spectrogram": MLFeatureValue(multiArray: input)]),
              let result = try? model.prediction(from: features),
              let out = result.featureValue(for: "log_probs")?.multiArrayValue,
              out.shape.count == 3, out.shape[1].intValue == DeepCWSpec.outputFrames,
              out.shape[2].intValue == DeepCWSpec.classes
        else { return nil }
        var values = [Float](repeating: 0, count: DeepCWSpec.outputFrames * DeepCWSpec.classes)
        let strides = out.strides.map(\.intValue)
        if out.dataType == .float32 {
            out.withUnsafeBufferPointer(ofType: Float.self) { ptr in
                for t in 0..<DeepCWSpec.outputFrames {
                    for c in 0..<DeepCWSpec.classes {
                        values[t * DeepCWSpec.classes + c] = ptr[t * strides[1] + c * strides[2]]
                    }
                }
            }
        } else {
            for t in 0..<DeepCWSpec.outputFrames {
                for c in 0..<DeepCWSpec.classes {
                    values[t * DeepCWSpec.classes + c] = out[t * strides[1] + c * strides[2]].floatValue
                }
            }
        }
        return values
    }
}

/// Capture rate → 3.2 kHz. A windowed-sinc low-pass at 1.6 kHz (transition to 2 kHz)
/// keeps the noise above the model's band from aliasing into 400–1200 Hz; rates that
/// are a multiple of 3.2 kHz decimate exactly, others decimate to ≥ 6.4 kHz first and
/// then interpolate linearly.
final class DeepCWResampler {
    private let decim: Int
    private let taps: [Float]
    private let step: Double
    private var carry: [Float] = []
    private var mid: [Float] = []
    private var pos = 0.0

    init(inputRate: Double) {
        let exact = inputRate.truncatingRemainder(dividingBy: DeepCWSpec.sampleRate) == 0
        decim = exact ? max(1, Int(inputRate / DeepCWSpec.sampleRate)) : max(1, Int(inputRate / (2 * DeepCWSpec.sampleRate)))
        step = inputRate / Double(decim) / DeepCWSpec.sampleRate
        let n = Int(3.3 * inputRate / 400) | 1
        let fc = 1600.0 / inputRate, mid = Double(n - 1) / 2
        var h = (0..<n).map { i -> Double in
            let x = Double(i) - mid
            let sinc = x == 0 ? 2 * fc : sin(2 * Double.pi * fc * x) / (Double.pi * x)
            return sinc * (0.54 - 0.46 * cos(2 * Double.pi * Double(i) / Double(n - 1)))
        }
        let sum = h.reduce(0, +)
        h = h.map { $0 / sum }
        taps = h.map(Float.init)
    }

    func process(_ input: [Float]) -> [Float] {
        carry.append(contentsOf: input)
        let L = taps.count
        if carry.count >= L {
            let n = (carry.count - L) / decim + 1
            var filtered = [Float](repeating: 0, count: n)
            carry.withUnsafeBufferPointer { src in
                vDSP_desamp(src.baseAddress!, vDSP_Stride(decim), taps, &filtered, vDSP_Length(n), vDSP_Length(L))
            }
            carry.removeFirst(n * decim)
            mid.append(contentsOf: filtered)
        }
        if step == 1 {
            defer { mid.removeAll(keepingCapacity: true) }
            return mid
        }
        var out: [Float] = []
        while pos + 1 < Double(mid.count) {
            let i = Int(pos), f = Float(pos - Double(i))
            out.append(mid[i] * (1 - f) + mid[i + 1] * f)
            pos += step
        }
        let drop = min(Int(pos), mid.count)
        if drop > 0 { mid.removeFirst(drop); pos -= Double(drop) }
        return out
    }
}

/// STFT front end: reflect padding, periodic Hann window, |rfft| over 400–1200 Hz,
/// normalized by the 90th-percentile noise level (Rayleigh-corrected) then log1p.
final class DeepCWFrontEnd {
    private let log2n = vDSP_Length(8)
    private let fft: FFTSetup
    private let window: [Float]

    init() {
        fft = vDSP_create_fftsetup(8, FFTRadix(kFFTRadix2))!
        let n = DeepCWSpec.fftLength
        window = (0..<n).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(n)) }
    }

    deinit { vDSP_destroy_fftsetup(fft) }

    /// Normalized spectrogram (`frames` × `bins`, row-major) of `audio` at 3.2 kHz.
    func spectrogram(_ audio: ArraySlice<Float>) -> (values: [Float], frames: Int) {
        let n = DeepCWSpec.fftLength, half = n / 2, hop = DeepCWSpec.hop, bins = DeepCWSpec.bins
        let a = Array(audio)
        guard a.count > half else { return ([], 0) }
        // Reflect padding (the edge sample isn't repeated).
        var padded = [Float](repeating: 0, count: a.count + n)
        for i in 0..<half { padded[i] = a[half - i] }
        for i in 0..<a.count { padded[half + i] = a[i] }
        for j in 0..<half { padded[half + a.count + j] = a[a.count - 2 - j] }
        let frames = 1 + (padded.count - n) / hop
        var mags = [Float](repeating: 0, count: frames * bins)
        var frame = [Float](repeating: 0, count: n)
        var re = [Float](repeating: 0, count: half), im = [Float](repeating: 0, count: half)
        for t in 0..<frames {
            padded.withUnsafeBufferPointer { p in
                vDSP_vmul(p.baseAddress! + t * hop, 1, window, 1, &frame, 1, vDSP_Length(n))
            }
            re.withUnsafeMutableBufferPointer { rp in
                im.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    frame.withUnsafeBufferPointer { fp in
                        fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
            // vDSP's real FFT is scaled by 2 relative to the plain DFT.
            for k in 0..<bins {
                let b = DeepCWSpec.firstBin + k
                mags[t * bins + k] = 0.5 * (re[b] * re[b] + im[b] * im[b]).squareRoot()
            }
        }
        normalize(&mags)
        return (mags, frames)
    }

    func normalize(_ mags: inout [Float]) {
        guard !mags.isEmpty else { return }
        var sorted = mags
        vDSP.sort(&sorted, sortOrder: .ascending)
        let q = DeepCWSpec.noiseQuantile
        let quantile = Double(sorted[Int((q * Double(sorted.count - 1)).rounded(.down))])
        let rayleigh = (-2 * log(1 - q)).squareRoot()
        let noise = Float(max(quantile / rayleigh, Double(sorted[sorted.count - 1]) * 1e-3, 1e-5))
        for i in mags.indices { mags[i] = log1p(mags[i] / noise) }
    }
}

/// Blends the overlapping windows' CTC posteriors (smoothstep-weighted toward each
/// window's edges) and decodes them greedily, committing characters only once the
/// frames under them can no longer change.
final class DeepCWStitcher {
    struct Committed: Equatable {
        var text: String
        var leadingSpace: Bool
        var firstFrame: Int
        var lastFrame: Int
    }

    static let leftContext = Int((4 * DeepCWSpec.framesPerSecond).rounded())
    static let freezeGuard = Int((2 * DeepCWSpec.framesPerSecond).rounded())
    static let wordGapFrames = (134 + DeepCWSpec.outputStride - 1) / DeepCWSpec.outputStride

    private enum Previous { case none, char, space }
    private let k = DeepCWSpec.classes, blank = DeepCWSpec.blank, space = DeepCWSpec.space
    private var base = 0
    private var sums: [Float] = []
    private var weights: [Float] = []
    private(set) var covered = 0
    private(set) var frozen = 0
    private var committed = 0
    private var previous = Previous.none
    private var blankRun = 0
    private var hasText = false

    var contextStart: Int { max(0, frozen - Self.leftContext) }

    /// First output frame of the window ending at `endSample`.
    func windowStart(endSample: Int) -> Int {
        let earliest = Int((Double(endSample - DeepCWSpec.windowSamples) / Double(DeepCWSpec.outputHop)).rounded(.up))
        return max(contextStart, earliest)
    }

    /// Add one window's log-probabilities (`frames` × classes, row-major) starting at
    /// output frame `start`.
    func add(start: Int, logits: [Float], final: Bool) {
        let n = logits.count / k
        guard n > 0 else { if final { frozen = covered }; return }
        let end = start + n
        let grow = end - base - weights.count
        if grow > 0 {
            sums.append(contentsOf: [Float](repeating: 0, count: grow * k))
            weights.append(contentsOf: [Float](repeating: 0, count: grow))
        }
        let lp = Self.dilated(Self.logSoftmax(logits, k), k: k, blank: blank)
        func smooth(_ v: Double) -> Double { let t = min(max(v, 0), 1); return t * t * (3 - 2 * t) }
        for f in min(n, max(0, frozen - start))..<n {
            let left = start == 0 ? 1 : smooth(Double(f) / DeepCWSpec.framesPerSecond / 2)
            let right = final ? 1 : smooth(Double(n - 1 - f) / DeepCWSpec.framesPerSecond / 1)
            let w = Float(max(1e-3, left * right))
            let row = start + f - base
            for c in 0..<k { sums[row * k + c] += w * lp[f * k + c] }
            weights[row] += w
        }
        covered = max(covered, end)
        frozen = final ? covered : max(frozen, end - Self.freezeGuard)
    }

    /// Decode what's settled (everything when `final`); nil when nothing new committed.
    func take(final: Bool) -> Committed? {
        let a = committed
        guard covered - a > 0 else { return nil }
        let count = covered - a
        var argmax = [Int](repeating: blank, count: count)
        for f in 0..<count {
            let row = a + f - base
            let w = weights[row]
            guard w > 0 else { continue }
            var best = blank, bestValue = -Float.infinity
            for c in 0..<k {
                let v = sums[row * k + c] / w
                if v > bestValue { bestValue = v; best = c }
            }
            argmax[f] = best
        }
        // Long blank runs between characters become word spaces.
        var idx = argmax
        var prev = previous == .char ? -2 : (previous == .space ? space : -1)
        var f = 0
        while f < count {
            if idx[f] != blank { prev = idx[f]; f += 1; continue }
            let runStart = f
            while f < count && idx[f] == blank { f += 1 }
            let next = f < count ? idx[f] : -1
            let run = f - runStart + (runStart == 0 ? blankRun : 0)
            if run >= Self.wordGapFrames, prev != -1, prev != space, next >= 0, next != space {
                for i in runStart..<f { idx[i] = space }
            }
        }
        // CTC collapse into character spans (absolute frames).
        var spans: [(char: Character, start: Int, end: Int)] = []
        var last = -1
        for (i, c) in idx.enumerated() {
            if c == blank { last = -1; continue }
            if c == last { spans[spans.count - 1].end = a + i; continue }
            last = c
            spans.append((DeepCWSpec.chars[c], a + i, a + i))
        }
        let limit = final ? Int.max : frozen
        var commitCount = 0
        for (i, s) in spans.enumerated() {
            if s.end + 1 >= limit { break }
            if s.char != " " { commitCount = i + 1 }
        }
        var result: Committed?
        if commitCount > 0 {
            var lead = !hasText || previous == .space
            var text = "", pendingSpace = false
            for s in spans[..<commitCount] {
                if s.char == " " {
                    if text.isEmpty { lead = true } else { pendingSpace = true }
                    continue
                }
                if pendingSpace { text.append(" "); pendingSpace = false }
                text.append(s.char)
            }
            let first = spans[..<commitCount].first { $0.char != " " }?.start ?? spans[0].start
            result = Committed(text: text, leadingSpace: lead, firstFrame: first, lastFrame: spans[commitCount - 1].end)
            hasText = true
            committed = spans[commitCount - 1].end + 1
            previous = .char
            blankRun = 0
        }
        // Advance over settled blanks/spaces up to the next character.
        let nextChar = spans[commitCount...].first { $0.char != " " }
        let release = min(final ? covered : frozen, nextChar?.start ?? Int.max) - 1
        var p = previous, run = blankRun
        var fr = committed
        while fr < release {
            if argmax[fr - a] == space { p = .space; run = 0 } else { run += 1 }
            fr += 1
        }
        if release > committed { previous = p; blankRun = run; committed = release }
        let drop = min(committed - base, weights.count)
        if drop > 0 {
            sums.removeFirst(drop * k)
            weights.removeFirst(drop)
            base += drop
        }
        return result
    }

    static func logSoftmax(_ x: [Float], _ k: Int) -> [Float] {
        var out = x
        for r in 0..<(x.count / k) {
            var peak = -Float.infinity
            for c in 0..<k { peak = max(peak, x[r * k + c]) }
            var sum: Float = 0
            for c in 0..<k { sum += expf(x[r * k + c] - peak) }
            let norm = peak + logf(sum)
            for c in 0..<k { out[r * k + c] = x[r * k + c] - norm }
        }
        return out
    }

    /// One-frame max dilation of every character class (not blank), renormalized, so a
    /// character the windows place a frame apart still lines up when blended.
    static func dilated(_ lp: [Float], k: Int, blank: Int) -> [Float] {
        let n = lp.count / k
        var out = lp
        for r in 0..<n {
            for c in 0..<k where c != blank {
                var m = lp[r * k + c]
                if r > 0 { m = max(m, lp[(r - 1) * k + c]) }
                if r + 1 < n { m = max(m, lp[(r + 1) * k + c]) }
                out[r * k + c] = m
            }
        }
        return logSoftmax(out, k)
    }
}

/// Streaming DeepCW decoder over capture audio. Not thread-safe; drive it from one
/// queue. Text comes out as single characters, `" "` word spaces and `"\n"` after a long
/// silence, like `CWDemodulator.drainText()`.
final class DeepCWStream {
    static let stepSamples = Int(DeepCWSpec.sampleRate)
    static let firstStepSamples = 2 * stepSamples
    /// A silence this long (output frames) between characters starts a new line.
    static let lineBreakFrames = Int(10 * DeepCWSpec.framesPerSecond)

    private let resampler: DeepCWResampler
    private let frontEnd = DeepCWFrontEnd()
    private let stitcher = DeepCWStitcher()
    private let infer: ([Float]) -> [Float]?
    private var audio: [Float] = []
    private var audioBase = 0
    private var nextEnd = DeepCWStream.firstStepSamples
    private var lastCharFrame: Int?
    private var output: [String] = []
    private var total: Int { audioBase + audio.count }

    /// nil when the model isn't bundled (or fails to load).
    convenience init?(inputRate: Double) {
        guard DeepCWModel.shared != nil else { return nil }
        self.init(inputRate: inputRate, infer: DeepCWModel.logProbs)
    }

    /// `infer` maps a normalized `windowFrames` × `bins` window to `outputFrames` ×
    /// `classes` log-probabilities (injectable for tests).
    init(inputRate: Double, infer: @escaping ([Float]) -> [Float]?) {
        resampler = DeepCWResampler(inputRate: inputRate)
        self.infer = infer
    }

    func process(_ input: [Float]) {
        let y = resampler.process(input)
        guard !y.isEmpty else { return }
        audio.append(contentsOf: y)
        // Behind by more than a step (a slow device): run only the newest window.
        while total - nextEnd >= Self.stepSamples { nextEnd += Self.stepSamples }
        if total >= nextEnd {
            run(start: stitcher.windowStart(endSample: nextEnd), end: nextEnd, final: false)
            nextEnd += Self.stepSamples
        }
        trim()
    }

    /// Decode everything still pending (on stop).
    func flush() {
        guard total > 0 else { return }
        var lastStart = -1
        while true {
            let start = stitcher.contextStart
            let end = min(total, start * DeepCWSpec.outputHop + DeepCWSpec.windowSamples)
            // Finish in one window if the last one didn't move things on (e.g. a failed
            // prediction), so this can't loop.
            let final = end >= total || start == lastStart
            run(start: start, end: final ? total : end, final: final)
            if final { break }
            lastStart = start
        }
    }

    func drainText() -> [String] {
        defer { output.removeAll(keepingCapacity: true) }
        return output
    }

    private func run(start: Int, end: Int, final: Bool) {
        let startSample = max(start * DeepCWSpec.outputHop, audioBase)
        let lo = startSample - audioBase, hi = min(end, total) - audioBase
        let (spec, frames) = hi - lo >= DeepCWSpec.fftLength ? frontEnd.spectrogram(audio[lo..<hi]) : ([], 0)
        if frames > 0, frames <= DeepCWSpec.windowFrames {
            // Left-pad short windows with silence to the model's fixed 801 frames, then
            // keep only the output frames that belong to real audio.
            var window = [Float](repeating: 0, count: DeepCWSpec.windowFrames * DeepCWSpec.bins)
            let pad = DeepCWSpec.windowFrames - frames
            window.replaceSubrange(pad * DeepCWSpec.bins..<DeepCWSpec.windowFrames * DeepCWSpec.bins, with: spec)
            if let lp = infer(window) {
                let expected = (frames - 1) / DeepCWSpec.outputStride + 1
                stitcher.add(start: start, logits: Array(lp.suffix(expected * DeepCWSpec.classes)), final: final)
            }
        } else if final {
            stitcher.add(start: start, logits: [], final: true)
        }
        if let c = stitcher.take(final: final) { emit(c) }
    }

    private func emit(_ c: DeepCWStitcher.Committed) {
        if let last = lastCharFrame, c.firstFrame - last > Self.lineBreakFrames {
            output.append("\n")
        } else if c.leadingSpace, lastCharFrame != nil {
            output.append(" ")
        }
        for ch in c.text { output.append(String(ch)) }
        lastCharFrame = c.lastFrame
    }

    /// Drop audio no future window can start before.
    private func trim() {
        let keepFrom = stitcher.contextStart * DeepCWSpec.outputHop
        let drop = min(keepFrom - audioBase, audio.count)
        if drop > 0 { audio.removeFirst(drop); audioBase += drop }
    }
}

/// A transcript line: decoded text since the last long silence, with the UTC time its
/// first character arrived.
struct CWTranscriptLine: Identifiable, Equatable, Sendable {
    let id = UUID()
    let date: Date
    var text: String
}

/// Home CW card engine: runs a `CWDemodulator` on the shared capture (off the main
/// thread) and publishes text, pitch, speed, SNR and a spectrum strip at ~10 Hz.
/// Receive-only, so it doesn't claim the exclusive operating mode: it decodes
/// alongside pass recording, FT4, SSTV or remote voice on the same capture.
@MainActor
final class CWDecoder: ObservableObject {
    @Published private(set) var isRunning = false
    @Published var errorText = ""
    @Published private(set) var lines: [CWTranscriptLine] = []
    @Published private(set) var pitchHz: Double = 0
    @Published private(set) var acquired = false
    @Published private(set) var wpm: Double = 0
    @Published private(set) var snrDb: Double = 0
    @Published private(set) var markOn = false
    /// Scrolling spectrum of the search range (newest row at the bottom).
    /// Live input level (0…1).
    let meters = LiveMeters()
    /// The spectrum strip (separate so level ticks don't redraw it).
    let spectrum = LiveMeters()

    /// Freeze the pitch where it is (no automatic search, no AFC).
    @Published var pitchLocked = false {
        didSet { let v = pitchLocked; work.async { [weak self] in self?.applyLock(v) } }
    }
    @Published var settings: CWSettings = CWSettings.load().normalized {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            let s = settings
            work.async { [weak self] in self?.applySettings(s) }
        }
    }
    /// Receive level for this decoder (per-subscriber on the shared capture). Persisted.
    @Published var inputGain: Float = AudioGainStore.load("orbitdeck.cw.inputGain") {
        didSet { source?.inputGain = inputGain; AudioGainStore.save("orbitdeck.cw.inputGain", inputGain) }
    }

    static let maxLines = 300

    /// DeepCW is selected and its model is bundled (otherwise Classic decodes).
    var usesDeepCW: Bool { settings.engine == .deepCW && DeepCWModel.isAvailable }

    private var source: AudioSource?
    /// The next character starts a new line (after a long silence or on start).
    private var lineOpen = false

    // Work-queue state (DSP + rendering); never touched on the main thread.
    private let work = DispatchQueue(label: "org.orbitdeck.cw.decode", qos: .userInitiated)
    private nonisolated(unsafe) var demod: CWDemodulator?
    /// DeepCW text decoder, when selected and bundled; the classic demodulator still
    /// runs beside it for the pitch, speed, SNR and spectrum readouts.
    private nonisolated(unsafe) var deep: DeepCWStream?
    private nonisolated(unsafe) var activeMirror = false
    private nonisolated(unsafe) var settingsMirror = CWSettings()
    private nonisolated(unsafe) var lockedMirror = false
    private nonisolated(unsafe) var rateMirror: Double = 48_000
    private nonisolated(unsafe) var publishTimer: DispatchSourceTimer?
    private nonisolated(unsafe) var waterRows: [[Float]] = []
    private nonisolated(unsafe) var waterFloor: Float = 0
    private nonisolated(unsafe) var levelSmoothed: Float = 0
    private let waterHeight = 48
    // Audio-thread peak for the level meter.
    private let peakLock = NSLock()
    private nonisolated(unsafe) var inPeak: Float = 0

    // MARK: Lifecycle

    func start(source: AudioSource) {
        guard !isRunning else { return }
        errorText = ""
        self.source = source
        source.inputGain = inputGain
        source.onError = { [weak self] m in self?.errorText = m }
        let s = settings, locked = pitchLocked
        work.async { [weak self] in self?.resetSession(rate: nil, settings: s, locked: locked) }
        do {
            try source.start(onFrames: { [weak self] frames in self?.ingest(frames) })
        } catch {
            errorText = error.localizedDescription; self.source = nil
            return
        }
        // The shared-hub facade reports its true rate only once attached (16 kHz for
        // network audio), so build the demodulator after start(). Frames queued before
        // this block run through a 48 kHz default that it then replaces.
        let rate = source.sampleRate
        work.async { [weak self] in self?.resetSession(rate: rate, settings: s, locked: locked) }
        lineOpen = false
        isRunning = true
        AudioActivity.begin()
        schedulePublishTimer()
    }

    func stop() {
        guard isRunning else { return }
        source?.stop(); source = nil
        publishTimer?.cancel(); publishTimer = nil
        isRunning = false
        acquired = false; markOn = false; meters.setLevel(0); spectrum.image = nil
        AudioActivity.end()
        // Print the character in progress, then drop the session.
        work.async { [weak self] in
            guard let self else { return }
            self.demod?.flush()
            self.deep?.flush()
            let classic = self.demod?.drainText() ?? []
            let text = self.deep.map { $0.drainText() } ?? classic
            self.demod = nil; self.deep = nil; self.activeMirror = false
            self.levelSmoothed = 0
            Task { @MainActor in self.append(text) }
        }
    }

    func clear() { lines = []; lineOpen = false }

    /// Tune the detector to `hz` (a tap on the spectrum strip).
    func setPitch(_ hz: Double) {
        pitchHz = hz; acquired = true
        work.async { [weak self] in self?.demod?.setPitch(hz) }
    }

    /// The transcript as plain text (for Copy / Share), with UTC times when enabled.
    var transcriptText: String {
        lines.map { line in
            settings.timestamps ? "\(Self.utc.string(from: line.date))  \(line.text)" : line.text
        }
        .joined(separator: "\n")
    }

    static let utc: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; f.timeZone = TimeZone(identifier: "UTC"); return f
    }()

    // MARK: Transcript (main actor)

    private func append(_ tokens: [String]) {
        guard !tokens.isEmpty else { return }
        var ls = lines
        for tok in tokens {
            if tok == "\n" { lineOpen = false; continue }
            if tok == " " {
                if lineOpen, let last = ls.last, !last.text.isEmpty, !last.text.hasSuffix(" ") {
                    // Wrap a very long line at a word break.
                    if last.text.count > 160 { lineOpen = false } else { ls[ls.count - 1].text += " " }
                }
                continue
            }
            if !lineOpen || ls.isEmpty {
                ls.append(CWTranscriptLine(date: Date(), text: "")); lineOpen = true
            }
            ls[ls.count - 1].text += tok
        }
        if ls.count > Self.maxLines { ls.removeFirst(ls.count - Self.maxLines) }
        lines = ls
    }

    // MARK: Work queue

    private nonisolated func ingest(_ frames: [Float]) {
        var peak: Float = 0
        for s in frames { let a = abs(s); if a > peak { peak = a } }
        peakLock.lock(); if peak > inPeak { inPeak = peak }; peakLock.unlock()
        work.async { [weak self] in self?.process(frames) }
    }

    private nonisolated func process(_ frames: [Float]) {
        guard activeMirror else { return }
        if demod == nil {
            let d = CWDemodulator(inputRate: rateMirror, settings: settingsMirror)
            d.pitchLocked = lockedMirror
            demod = d
            deep = makeDeep(rate: rateMirror, settings: settingsMirror)
        }
        demod?.process(frames)
        deep?.process(frames)
    }

    private nonisolated func makeDeep(rate: Double, settings: CWSettings) -> DeepCWStream? {
        settings.engine == .deepCW ? DeepCWStream(inputRate: rate) : nil
    }

    private nonisolated func resetSession(rate: Double?, settings: CWSettings, locked: Bool) {
        settingsMirror = settings; lockedMirror = locked; activeMirror = true
        waterRows = []; waterFloor = 0
        if let rate {
            rateMirror = rate
            let d = CWDemodulator(inputRate: rate, settings: settings)
            d.pitchLocked = locked
            demod = d
            deep = makeDeep(rate: rate, settings: settings)
        } else {
            demod = nil
            deep = nil
        }
    }

    private nonisolated func applySettings(_ s: CWSettings) {
        let rangeChanged = demod.map { $0.settings.searchLowHz != s.searchLowHz || $0.settings.searchHighHz != s.searchHighHz } ?? false
        let engineChanged = settingsMirror.engine != s.engine
        settingsMirror = s
        demod?.update(s)
        if engineChanged, demod != nil { deep = makeDeep(rate: rateMirror, settings: s) }
        if rangeChanged { waterRows = []; waterFloor = 0 }
    }

    private nonisolated func applyLock(_ locked: Bool) {
        lockedMirror = locked
        demod?.pitchLocked = locked
    }

    /// ~10 Hz publish on the work queue (a GCD timer made in a nonisolated method, so
    /// its handler isn't main-actor isolated).
    private nonisolated func schedulePublishTimer() {
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.publish() }
        t.resume()
        publishTimer = t
    }

    private nonisolated func publish() {
        peakLock.lock(); let p = inPeak; inPeak = 0; peakLock.unlock()
        levelSmoothed = max(p, levelSmoothed * 0.75)      // fast attack, slow release
        let level = levelSmoothed
        guard let d = demod else {
            Task { @MainActor in if self.isRunning { self.meters.setLevel(level) } }
            return
        }
        let classic = d.drainText()
        let text = deep.map { $0.drainText() } ?? classic
        let snap = d.snapshot
        let rows = d.drainRows()
        let image = rows.isEmpty ? nil : renderWaterfall(rows)
        Task { @MainActor in
            guard self.isRunning || !text.isEmpty else { return }
            if self.isRunning { self.meters.setLevel(level) }
            self.append(text)
            if self.isRunning {
                // Assign only on change: each @Published set re-renders the CW card.
                // (Pitch, speed and SNR are shown rounded, so compare at that resolution.)
                if self.pitchHz.rounded() != snap.pitchHz.rounded() { self.pitchHz = snap.pitchHz }
                if self.acquired != snap.acquired { self.acquired = snap.acquired }
                if self.wpm.rounded() != snap.wpm.rounded() { self.wpm = snap.wpm }
                if self.snrDb.rounded() != snap.snrDb.rounded() { self.snrDb = snap.snrDb }
                if self.markOn != snap.markOn { self.markOn = snap.markOn }
                if let image { self.spectrum.image = image }
            }
        }
    }

    /// Append spectrum rows and render the strip (newest at the bottom), with the
    /// palette scaled from an EMA of the noise floor like the FT4 waterfall.
    private nonisolated func renderWaterfall(_ rows: [[Float]]) -> UIImage? {
        for r in rows {
            if let w = waterRows.first?.count, w != r.count { waterRows = [] }
            waterRows.append(r)
        }
        if waterRows.count > waterHeight { waterRows.removeFirst(waterRows.count - waterHeight) }
        guard let last = waterRows.last, !last.isEmpty else { return nil }
        let w = last.count, h = waterRows.count
        var sorted = last; sorted.sort()
        let floorNow = sorted[min(sorted.count - 1, Int(Float(sorted.count) * 0.4))]
        waterFloor = waterFloor == 0 ? floorNow : waterFloor * 0.9 + floorNow * 0.1
        let range: Float = 40
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for (y, r) in waterRows.enumerated() {
            for x in 0..<min(w, r.count) {
                let c = Heatmap.color((r[x] - waterFloor) / range)
                let o = (y * w + x) * 4
                rgba[o] = c.r; rgba[o + 1] = c.g; rgba[o + 2] = c.b; rgba[o + 3] = 255
            }
        }
        return FT4Engine.imageFromRGBA(rgba, width: w, height: h)
    }
}

// ###########################################################################
//  CW KEYER — sending CW text through the radio's own keyer over CAT
//
//  No audio path: the text goes to the radio (Icom CI-V 17, Kenwood KY) and its
//  built-in keyer sends it, keying the transmitter itself with break-in. The keyer
//  claims the transmitter from the PTT authority while it sends (so FT4, packet and
//  remote voice are refused), and holds the uplink's Doppler retuning for as long as
//  the text is estimated to be on the air.
// ###########################################################################

/// One macro slot (F1…F12): a short button label and the text it sends.
struct CWMacro: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var label: String
    var text: String

    init(label: String, text: String) { self.label = label; self.text = text }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? ""
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
    }

    var displayLabel: String {
        guard Self.defaults.contains(where: { $0.label == label && $0.text == text }) else { return label }
        switch label {
        case "Call + RST", "My call", "Grid", "Call?": return String(localized: String.LocalizationValue(label))
        default: return label
        }
    }

    static let defaults: [CWMacro] = [
        CWMacro(label: "CQ", text: "CQ SAT {MYCALL} {MYCALL} K"),
        CWMacro(label: "Call + RST", text: "{CALL} {RST} {MYGRID}"),
        CWMacro(label: "TU 73", text: "{CALL} TU 73 {SAVEQSO}"),
        CWMacro(label: "My call", text: "{MYCALL}"),
        CWMacro(label: "Grid", text: "{MYGRID} {MYGRID}"),
        CWMacro(label: "RST", text: "{RST} {RST}"),
        CWMacro(label: "AGN?", text: "AGN?"),
        CWMacro(label: "Call?", text: "{CALL}?"),
        CWMacro(label: "QRZ?", text: "QRZ? {MYCALL}"),
        CWMacro(label: "R R", text: "R R"),
        CWMacro(label: "QRL?", text: "QRL?"),
        CWMacro(label: "SK", text: "73 {MYCALL} SK"),
    ]
}

/// Values a macro's `{…}` tokens stand for.
struct CWMacroContext: Equatable, Sendable {
    var myCall = ""
    var call = ""
    /// The station's 4-character grid ({GRID} and {MYGRID}).
    var myGrid = ""
    var rst = "5NN"
    var satellite = ""
}

/// Expands a macro's tokens: {MYCALL}, {CALL}, {GRID}/{MYGRID} (your grid), {RST}, {SAT},
/// and {SAVEQSO}, which sends nothing but logs the QSO once the message has been sent.
/// Tokens are case-insensitive; an unknown `{…}` is dropped rather than sent as letters.
enum CWMacroExpander {
    struct Result: Equatable, Sendable {
        var text: String
        var saveQSO: Bool
    }

    static func expand(_ template: String, _ ctx: CWMacroContext) -> Result {
        var out = ""
        var save = false
        var i = template.startIndex
        while i < template.endIndex {
            let ch = template[i]
            if ch == "{", let close = template[i...].firstIndex(of: "}") {
                let token = template[template.index(after: i)..<close].uppercased().trimmingCharacters(in: .whitespaces)
                switch token {
                case "MYCALL": out += ctx.myCall.uppercased()
                case "CALL": out += ctx.call.uppercased()
                case "GRID", "MYGRID": out += ctx.myGrid.uppercased()
                case "RST": out += ctx.rst.uppercased()
                case "SAT": out += ctx.satellite.uppercased()
                case "SAVEQSO": save = true
                default: break
                }
                i = template.index(after: close)
                continue
            }
            out.append(ch)
            i = template.index(after: i)
        }
        // An empty substitution (no call yet) or a removed token leaves extra spaces.
        let words = out.split(whereSeparator: { $0 == " " || $0.isNewline })
        return Result(text: words.joined(separator: " "), saveQSO: save)
    }

    /// Whether a template logs the QSO.
    static func savesQSO(_ template: String) -> Bool {
        template.uppercased().contains("{SAVEQSO}")
    }
}

/// Morse timing (PARIS: a dit is 1.2 / WPM seconds; dah 3, element gap 1, character
/// gap 3, word gap 7 units). Used to estimate how long the radio's keyer is busy.
enum CWTiming {
    static func units(_ ch: Character) -> Int {
        if ch == " " { return 4 }          // a word gap is 7; the preceding character gap gave 3
        guard let code = CWMorse.codes[ch] else { return 0 }
        let marks = code.reduce(0) { $0 + ($1 == "-" ? 3 : 1) }
        return marks + (code.count - 1) + 3
    }

    static func seconds(_ text: String, wpm: Double) -> TimeInterval {
        let unit = 1.2 / max(5, wpm)
        return Double(text.reduce(0) { $0 + units($1) }) * unit
    }
}

/// MCW audio: keyed sine tone with raised-cosine edges (no key clicks), in PARIS timing.
enum CWAudio {
    /// Characters MCW can send (the Morse table, plus the word space).
    static let characters: Set<Character> = Set(CWMorse.codes.keys).union([" "])
    /// Edge (rise/fall) time of each element.
    static let rampSeconds = 0.005

    /// `text` folded to what MCW can send (uppercased, line breaks as spaces, the rest dropped).
    static func sendable(_ text: String) -> String {
        var out = ""
        for ch in text.uppercased() {
            let c: Character = (ch.isNewline || ch == "\t") ? " " : ch
            if characters.contains(c) { out.append(c) }
        }
        return out
    }

    /// Samples for `text` at `wpm`: each character's elements and gaps as `CWTiming`
    /// counts them, so the audio lasts exactly `CWTiming.seconds(text, wpm:)`.
    static func synthesize(_ text: String, wpm: Double, toneHz: Double, rate: Double, amplitude: Double,
                           phase: inout Double) -> [Float] {
        let unit = Int((1.2 / max(5, wpm) * rate).rounded())
        let ramp = max(1, min(unit / 2, Int(rampSeconds * rate)))
        let step = 2 * Double.pi * toneHz / rate
        var out: [Float] = []
        out.reserveCapacity(Int(CWTiming.seconds(text, wpm: wpm) * rate) + 16)
        func silence(_ units: Int) {
            out.append(contentsOf: repeatElement(0, count: units * unit))
            phase += step * Double(units * unit)
        }
        func mark(_ units: Int) {
            let n = units * unit
            for i in 0..<n {
                var g = 1.0
                if i < ramp { g = 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(ramp)) }
                else if i >= n - ramp { g = 0.5 - 0.5 * cos(Double.pi * Double(n - i) / Double(ramp)) }
                out.append(Float(sin(phase) * amplitude * g))
                phase += step
            }
        }
        for ch in text {
            if ch == " " { silence(4); continue }
            guard let code = CWMorse.codes[ch] else { continue }
            for (k, e) in code.enumerated() {
                if k > 0 { silence(1) }
                mark(e == "-" ? 3 : 1)
            }
            silence(3)
        }
        phase = phase.truncatingRemainder(dividingBy: 2 * Double.pi)
        return out
    }
}

/// Sends CW: through the radio's keyer over CAT (Icom CI-V 17, Kenwood KY), or as MCW
/// audio (a keyed tone through the audio interface, keyed by CAT PTT or VOX) for radios
/// that can't take CW over CAT. Macros, a live keyboard with type-ahead, and an
/// immediate Stop. See the section comment above.
@MainActor
final class CWKeyer: ObservableObject {
    /// How a run of text goes out.
    enum Method: Equatable, Sendable {
        /// The radio's built-in keyer, over CAT.
        case radioKeyer(CWKeyerDialect)
        /// MCW tone through the audio interface. `catPTT`: keyed over CAT, else by VOX.
        case mcw(catPTT: Bool)
    }

    /// The transmitter is claimed and text is (estimated to be) on the air.
    @Published private(set) var sending = false
    /// Text waiting to go to the radio (already filtered to what the method can send).
    @Published private(set) var queued = ""
    /// Recently handed to the radio (newest last), for the "Sent" line.
    @Published private(set) var sentText = ""
    @Published var errorText = ""
    /// The other station, for {CALL} and the logged QSO.
    @Published var theirCall = ""
    @Published var rstSent = "5NN"
    @Published var theirGrid = ""
    /// Shown briefly after {SAVEQSO} logs a QSO.
    @Published private(set) var loggedNote: String?
    /// The method of the run on the air (nil when idle).
    @Published private(set) var activeRun: Method?

    private weak var rig: RigController?
    private weak var qso: QSOStore?
    private weak var store: OrbitStore?
    private weak var decoder: CWDecoder?
    private weak var audio: AudioHub?
    private var cancellables: Set<AnyCancellable> = []

    private var lease: PTTLease?
    private var running = false
    private var generation = 0
    /// When the radio's keyer (or the MCW audio) is estimated to finish what it has been given.
    private var busyUntil = Date.distantPast
    /// When text was last queued (the keyboard's batching window).
    private var lastQueuedAt = Date.distantPast
    /// Characters queued so far (a running position) and handed to the radio so far.
    private var queuedCount = 0
    private var handedCount = 0
    /// {SAVEQSO} markers: log `snapshot` once the text up to `position` has been sent.
    private struct SaveMarker { let position: Int; let snapshot: QSOSnapshot; var fireAt: Date? }
    private var saveMarkers: [SaveMarker] = []
    private var lastSpeedSent: Int?
    private var speedTask: Task<Void, Never>?

    // MCW playback (the pull runs on the audio thread).
    private var mcwSource: AudioSource?
    private var mcwPhase = 0.0
    private let txLock = NSLock()
    private nonisolated(unsafe) var txBuffer: [Float] = []
    private nonisolated(unsafe) var txIndex = 0

    /// What {SAVEQSO} logs, captured when the macro was queued.
    struct QSOSnapshot: Sendable {
        let call: String
        let rstSent: String
        let grid: String
    }

    /// Send the next chunk once the radio has at most this much left to send, so the
    /// keyer never runs dry between chunks but Stop never has much to cut.
    static let leadSeconds: TimeInterval = 0.8
    /// Keep the transmitter claimed (and the uplink held) this long after the estimated end.
    static let tailSeconds: TimeInterval = 0.4
    /// The keyboard's batching window: characters typed this close together go in one frame.
    static let gatherSeconds: TimeInterval = 0.15
    /// MCW with CAT PTT: silence after the key before the first tone (TX turnaround).
    static let mcwLeadInSeconds: TimeInterval = 0.15
    /// Characters per MCW chunk (small, so the live keyboard stays responsive).
    static let mcwChunk = 12

    var settings: CWSettings { decoder?.settings ?? CWSettings() }
    var wpm: Int { Int(settings.keyerWPM.rounded()) }

    func attach(rig: RigController, qso: QSOStore, store: OrbitStore, decoder: CWDecoder, audio: AudioHub) {
        self.rig = rig; self.qso = qso; self.store = store; self.decoder = decoder; self.audio = audio
        rig.onPTTForcedRelease(.cw) { [weak self] lease, reason in
            guard let self, lease == self.lease else { return }
            self.lease = nil
            self.abort(reason: String(localized: "CW stopped: \(reason)."), sendStop: true)
        }
        // Push the keyer speed on connect, and when the operator changes it (debounced, so
        // a run of stepper taps is one command) — never from the Doppler loop.
        rig.$connected.removeDuplicates().sink { [weak self] on in
            guard let self else { return }
            if on {
                Task { @MainActor in self.lastSpeedSent = nil; self.pushSpeed() }
            } else {
                self.lastSpeedSent = nil
                if case .radioKeyer = self.activeRun { self.abort(reason: "", sendStop: false) }
            }
        }.store(in: &cancellables)
        decoder.$settings.map { ($0.keyerEnabled, Int($0.keyerWPM.rounded()), $0.keyerMethod) }
            .removeDuplicates { $0 == $1 }
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.pushSpeed() }
            .store(in: &cancellables)
    }

    /// The method the next run would use: the radio's keyer when the uplink radio has one
    /// (and the operator hasn't chosen MCW), otherwise MCW — keyed over CAT when the radio
    /// is connected with CAT PTT, else by VOX. nil = the radio's keyer is wanted but the
    /// radio isn't connected.
    var plannedMethod: Method? {
        guard let rig else { return .mcw(catPTT: false) }
        if settings.keyerMethod == .auto, let spec = rig.configuredUplinkSpec, let dialect = spec.cwKeyer {
            return rig.cwKeyerDialect == dialect ? .radioKeyer(dialect) : nil
        }
        return .mcw(catPTT: rig.pttSupported)
    }

    /// Short description of how CW goes out, for the panel.
    var methodDescription: String {
        switch activeRun ?? plannedMethod {
        case .radioKeyer?: String(localized: "Radio keyer over CAT")
        case .mcw(let cat)?: cat ? String(localized: "MCW audio · CAT PTT") : String(localized: "MCW audio · VOX")
        case nil: String(localized: "Radio keyer over CAT")
        }
    }

    /// Why CW can't be sent right now (nil = ready).
    var unavailableReason: String? {
        guard let rig else { return String(localized: "Rig control isn't available.") }
        if !settings.keyerEnabled { return String(localized: "Turn on CW sending in the keyer setup below.") }
        if let other = rig.ptt.holder, other != .cw { return String(localized: "Transmitter in use by \(other.label).") }
        switch plannedMethod {
        case nil:
            return rig.cwKeyerUnavailableReason ?? String(localized: "Connect the radio (CAT) to send CW.")
        case .radioKeyer?:
            return rig.cwKeyerUnavailableReason
        case .mcw?:
            if let audio, !audio.audioAvailable {
                return String(localized: "MCW needs an audio interface to the radio's audio input (USB audio, or Icom network audio).")
            }
            return rig.connected ? rig.pttBlockedReason : nil
        }
    }

    /// The macro context from the operator's station and the keyer's QSO fields.
    var context: CWMacroContext {
        let grid = store.map { String($0.operatorGrid6.prefix(4)) } ?? ""
        return CWMacroContext(myCall: qso?.config.myCall ?? "", call: theirCall.trimmingCharacters(in: .whitespaces),
                              myGrid: grid, rst: rstSent.trimmingCharacters(in: .whitespaces),
                              satellite: rig?.trackedSatellite?.name ?? store?.selectedSatellite?.name ?? "")
    }

    /// Expand and queue macro slot `index`.
    func sendMacro(_ index: Int) {
        guard settings.macros.indices.contains(index) else { return }
        if let why = unavailableReason { errorText = why; return }
        let r = CWMacroExpander.expand(settings.macros[index].text, context)
        if r.saveQSO, theirCall.trimmingCharacters(in: .whitespaces).isEmpty {
            errorText = String(localized: "No call to log: enter the other station's call.")
            return
        }
        if r.text.contains(where: { $0.isLetter || $0.isNumber }) {
            enqueue(r.text, separate: true)
        }
        if r.saveQSO {
            // Logged once everything queued so far (this macro included) is on the air.
            saveMarkers.append(SaveMarker(position: queuedCount, snapshot: snapshot(), fireAt: nil))
            if !running { startLoop() }
        }
    }

    /// Queue typed (or macro) text. `separate` puts a word space before it when the
    /// queue doesn't already end with one.
    func enqueue(_ raw: String, separate: Bool = false) {
        if let why = unavailableReason { errorText = why; return }
        guard let method = activeRun ?? plannedMethod else { return }
        var text = Self.sendable(raw, method: method)
        guard !text.isEmpty else { return }
        let tail = queued.last ?? (sending ? sentText.last : nil)
        if separate, let tail, tail != " " { text = " " + text }
        errorText = ""
        queued += text
        queuedCount += text.count
        lastQueuedAt = Date()
        if !running { startLoop() }
    }

    /// `text` folded to what `method` can send.
    nonisolated static func sendable(_ text: String, method: Method) -> String {
        switch method {
        case .radioKeyer(let dialect): CATCodec.cwSendable(text, dialect: dialect)
        case .mcw: CWAudio.sendable(text)
        }
    }

    /// Drop the last `count` characters if they haven't gone to the radio yet (a
    /// backspace in the live keyboard). Returns how many were removed.
    @discardableResult
    func unqueue(_ count: Int) -> Int {
        let n = min(count, queued.count)
        guard n > 0 else { return 0 }
        queued.removeLast(n)
        queuedCount -= n
        saveMarkers.removeAll { $0.position > queuedCount && $0.fireAt == nil }
        return n
    }

    /// Stop at once: tell the radio to stop sending (or cut the MCW audio), drop the
    /// queue and release the transmitter.
    func stop() {
        abort(reason: "", sendStop: true)
    }

    // MARK: Internals

    private func snapshot() -> QSOSnapshot {
        QSOSnapshot(call: theirCall.trimmingCharacters(in: .whitespaces).uppercased(),
                    rstSent: rstSent.trimmingCharacters(in: .whitespaces).uppercased(),
                    grid: theirGrid.trimmingCharacters(in: .whitespaces).uppercased())
    }

    private func abort(reason: String, sendStop: Bool) {
        generation += 1
        let wasOnAir = sending || busyUntil > Date()
        queued = ""; queuedCount = handedCount
        saveMarkers.removeAll()
        busyUntil = .distantPast
        if sendStop, wasOnAir || running, case .radioKeyer? = activeRun { rig?.cwStopNow() }
        finishSending()
        if !reason.isEmpty { errorText = reason }
    }

    private func finishSending() {
        stopMCW()
        if let lease { rig?.releasePTT(lease) }
        lease = nil
        rig?.setCWSendingHold(false)
        if sending { sending = false }
        if activeRun != nil { activeRun = nil }
        running = false
    }

    private func startLoop() {
        running = true
        let gen = generation
        Task { await self.run(gen) }
    }

    private func pause(_ seconds: TimeInterval) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { c.resume() }
        }
    }

    /// Claim the transmitter for a run: the radio keyer claims it without a PTT frame;
    /// MCW opens the audio playback and keys over CAT (or relies on VOX). True on success.
    private func begin(_ method: Method, gen: Int) async -> Bool {
        guard let rig else { return false }
        if rig.connected, let why = rig.pttBlockedReason { abort(reason: why, sendStop: false); return false }
        switch method {
        case .radioKeyer:
            guard let l = rig.claimCWTransmitter() else {
                abort(reason: rig.pttRefusalReason(for: .cw) ?? String(localized: "The transmitter is busy — CW not sent."), sendStop: false)
                return false
            }
            lease = l
        case .mcw(let catPTT):
            if let other = rig.ptt.holder, other != .cw {
                abort(reason: String(localized: "Transmitter in use by \(other.label) — CW not sent."), sendStop: false); return false
            }
            guard let src = audio?.makeSource() else {
                abort(reason: String(localized: "No audio interface for MCW."), sendStop: false); return false
            }
            do {
                try src.start(onFrames: { _ in })
                txLock.withLock { txBuffer = []; txIndex = 0 }
                try src.startPlayback(pull: { [weak self] n in self?.pullTX(n) ?? [] })
            } catch {
                src.stop()
                abort(reason: String(localized: "MCW audio: \(error.localizedDescription)"), sendStop: false); return false
            }
            mcwSource = src
            mcwPhase = 0
            if catPTT {
                let l = rig.confirmedPTT(await rig.acquirePTT(.cw))
                guard gen == generation else { rig.releasePTT(l); return false }
                guard let l else {
                    abort(reason: rig.pttRefusalReason(for: .cw) ?? String(localized: "CAT PTT failed — CW not sent."), sendStop: false)
                    return false
                }
                lease = l
                appendAudio([Float](repeating: 0, count: Int(Self.mcwLeadInSeconds * src.sampleRate)))
                busyUntil = Date().addingTimeInterval(Self.mcwLeadInSeconds)
            } else if rig.connected {
                // VOX keys the radio, but the claim still keeps FT4, packet and voice off it.
                guard let l = rig.ptt.claim(.cw) else {
                    abort(reason: rig.pttRefusalReason(for: .cw) ?? String(localized: "The transmitter is busy — CW not sent."), sendStop: false)
                    return false
                }
                lease = l
            }
        }
        if rig.connected { rig.setCWSendingHold(true) }
        activeRun = method
        sending = true
        return true
    }

    /// The send loop: claim the transmitter, hand the queue to the radio (or the MCW
    /// audio) in chunks as it drains, log {SAVEQSO} QSOs when their text has gone out,
    /// and release once everything is estimated to have been sent.
    private func run(_ gen: Int) async {
        while gen == generation {
            fireDueSaves()
            if queued.isEmpty {
                if !saveMarkers.isEmpty || Date() < busyUntil.addingTimeInterval(Self.tailSeconds) {
                    await pause(0.05); continue
                }
                break
            }
            if activeRun == nil {
                guard let method = plannedMethod else {
                    abort(reason: rig?.cwKeyerUnavailableReason ?? String(localized: "Connect the radio (CAT) to send CW."), sendStop: false)
                    return
                }
                guard await begin(method, gen: gen), gen == generation else { return }
            }
            guard let method = activeRun else { return }
            let now = Date()
            // Wait until the radio has little left to send.
            if busyUntil.timeIntervalSince(now) > Self.leadSeconds { await pause(0.05); continue }
            // Idle keyer: give the keyboard a moment so a burst of typing goes in one frame.
            if busyUntil < now, now.timeIntervalSince(lastQueuedAt) < Self.gatherSeconds { await pause(0.05); continue }
            let size: Int
            switch method {
            case .radioKeyer(let dialect):
                guard rig?.cwKeyerDialect == dialect else {
                    abort(reason: String(localized: "CW stopped: the radio disconnected."), sendStop: false); return
                }
                if dialect == .kenwood, busyUntil > now {
                    // The radio says when its buffer is full; it then has more than enough.
                    let full = await rig?.cwBufferFull()
                    guard gen == generation else { return }
                    if full == true { await pause(0.2); continue }
                }
                switch dialect {
                case .civ: size = CATCodec.civCWChunk
                case .kenwood: size = CATCodec.kwCWChunk
                case .flex: size = FlexProtocol.cwChunk
                }
            case .mcw:
                size = Self.mcwChunk
            }
            let chunk = String(queued.prefix(size))
            switch method {
            case .radioKeyer:
                let ok = await rig?.cwSendText(chunk) ?? false
                guard gen == generation else { return }
                guard ok else { abort(reason: String(localized: "CW not sent: the radio didn't take the text."), sendStop: true); return }
            case .mcw:
                guard let src = mcwSource else { return }
                appendAudio(CWAudio.synthesize(chunk, wpm: Double(wpm), toneHz: settings.mcwToneHz, rate: src.sampleRate,
                                               amplitude: settings.mcwLevel, phase: &mcwPhase))
            }
            queued.removeFirst(min(chunk.count, queued.count))
            handedCount += chunk.count
            sentText = String((sentText + chunk).suffix(80))
            let start = max(Date(), busyUntil)
            busyUntil = start.addingTimeInterval(CWTiming.seconds(chunk, wpm: Double(wpm)))
            for i in saveMarkers.indices where saveMarkers[i].fireAt == nil && saveMarkers[i].position <= handedCount {
                saveMarkers[i].fireAt = busyUntil
            }
        }
        guard gen == generation else { return }
        finishSending()
    }

    // MARK: MCW audio

    private func appendAudio(_ samples: [Float]) {
        txLock.withLock {
            if txIndex > 0 { txBuffer.removeFirst(min(txIndex, txBuffer.count)); txIndex = 0 }
            txBuffer += samples
        }
    }

    private nonisolated func pullTX(_ n: Int) -> [Float] {
        txLock.lock(); defer { txLock.unlock() }
        let remaining = txBuffer.count - txIndex
        guard remaining > 0 else { return [] }
        let k = min(n, remaining)
        let out = Array(txBuffer[txIndex..<(txIndex + k)])
        txIndex += k
        return out
    }

    private func stopMCW() {
        guard let src = mcwSource else { return }
        txLock.withLock { txBuffer = []; txIndex = 0 }
        src.stopPlayback()
        src.stop()
        mcwSource = nil
    }

    // MARK: Logging

    private func fireDueSaves() {
        let now = Date()
        // A {SAVEQSO} with nothing left in front of it (e.g. a macro that only logs).
        for i in saveMarkers.indices where saveMarkers[i].fireAt == nil && saveMarkers[i].position <= handedCount {
            saveMarkers[i].fireAt = max(now, busyUntil)
        }
        let due = saveMarkers.filter { ($0.fireAt ?? .distantFuture) <= now }
        guard !due.isEmpty else { return }
        saveMarkers.removeAll { ($0.fireAt ?? .distantFuture) <= now }
        for m in due { logQSO(m.snapshot) }
    }

    /// Log a QSO through the same path as the Home quick-log card (mode CW).
    private func logQSO(_ s: QSOSnapshot) {
        guard let qso, let store else { return }
        guard qso.config.enabled else { errorText = String(localized: "Logging is off (Log settings), so the QSO wasn't saved."); return }
        let sat = rig?.trackedSatellite ?? store.selectedSatellite
        var q = QSORecord.prefilled(satellite: sat, transponder: sat.flatMap { rig?.transponder(for: $0) },
                                    myGrid: store.operatorGrid6, myCall: qso.config.myCall,
                                    defaultRst: qso.config.defaultRst)
        q.call = s.call
        q.mode = "CW"; q.uplinkMode = nil; q.downlinkMode = nil
        let sent = Self.logRST(s.rstSent)
        q.rstSent = sent.isEmpty ? qso.config.rst(for: "CW") : sent
        q.rstRcvd = qso.config.rst(for: "CW")
        q.grid = s.grid
        qso.add(q)
        let note = String(localized: "Logged \(s.call) (CW).")
        loggedNote = note
        if theirCall.trimmingCharacters(in: .whitespaces).uppercased() == s.call { theirCall = ""; theirGrid = "" }
        Task { @MainActor in
            await self.pause(4)
            if self.loggedNote == note { self.loggedNote = nil }
        }
    }

    /// A report as sent in CW ("5NN", cut numbers) as the log wants it ("599").
    nonisolated static func logRST(_ sent: String) -> String {
        String(sent.uppercased().map { $0 == "N" ? "9" : ($0 == "T" ? "0" : ($0 == "A" ? "1" : $0)) })
            .filter(\.isNumber)
    }

    private func pushSpeed() {
        speedTask?.cancel()
        guard let rig, settings.keyerEnabled, case .radioKeyer? = plannedMethod else { return }
        let w = wpm
        guard w != lastSpeedSent else { return }
        speedTask = Task { @MainActor in
            if await rig.cwSetSpeed(w) { self.lastSpeedSent = w }
        }
    }
}

import SwiftUI

// ===========================================================================
//  RecordingViews.swift — Home pass-recording card
//
//  Shown only when an audio interface is available (USB, or later Icom network
//  audio) — the Phase 9 gate. Records the received audio for the selected
//  satellite; clips are listed on the Log screen.
// ===========================================================================

struct HomeRecordingCard: View {
    @EnvironmentObject private var audio: AudioHub
    @EnvironmentObject private var recorder: PassRecorder
    @AppStorage(FeatureVisibility.recorderKey) private var visibility = FeatureVisibility.auto
    let satellite: SatelliteRecord

    private var visible: Bool {
        switch visibility { case .auto: audio.audioAvailable; case .always: true; case .off: false }
    }

    var body: some View {
        if visible {
            SectionCard("Pass recording") {
                AudioHealthBanner(active: recorder.isRecording)
                if !recorder.errorText.isEmpty {
                    Text(recorder.errorText).font(.caption).foregroundStyle(ODTheme.warning)
                }
                HStack(spacing: 10) {
                    Circle().fill(recorder.isRecording ? ODTheme.warning : ODTheme.muted)
                        .frame(width: 10, height: 10)
                    Text(headline)
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Spacer()
                    Button(recorder.isRecording ? "Stop" : "Record audio") { toggle() }
                        .buttonStyle(.bordered)
                        .tint(recorder.isRecording ? ODTheme.warning : ODTheme.accent)
                }
                SatelliteStatusLine(satellite: satellite)
                LiveMetersReader(meters: recorder.meters) { m in
                    AudioLevelControl(title: "Recording level", gain: $recorder.inputGain, level: m.level)
                }
                VoiceMemoControl(satellite: satellite)
                Text("Records the received audio from \(audio.inputDescription(allowMicFallback: visibility == .always)), tagged with the satellite and time. Set the level so the meter rides in the green. Keeps recording with the screen locked or the app backgrounded during a pass.")
                    .font(.caption2).foregroundStyle(ODTheme.muted)
            }
        }
    }

    /// Elapsed time while recording; after a Stop, a short "Saved to Log" (like the other
    /// cards' status line) until the next recording starts.
    private var headline: String {
        if recorder.isRecording { return ODFormat.duration(recorder.elapsed) }
        if let d = recorder.lastSavedDuration { return String(localized: "Saved to Log · \(ODFormat.duration(d))") }
        return String(localized: "Ready")
    }

    private func toggle() {
        if recorder.isRecording {
            recorder.stop()
        } else if let source = audio.makeSource(allowMicFallback: visibility == .always) {
            recorder.start(source: source, satellite: satellite.name)
        } else {
            recorder.errorText = String(localized: "No audio interface available.")
        }
    }
}

// ===========================================================================
//  HomeRemoteAudioCard — listen to the radio and talk (SSB voice) through the app
//
//  Network (RS-BA1) radios only: the radio's audio plays on the phone and the phone
//  mic transmits, with PTT keyed over CAT. Shares the AudioHub capture, so pass
//  recording can run alongside; it's mutually exclusive with FT4/SSTV. EXPERIMENTAL —
//  the RS-BA1 audio path is not yet hardware-validated.
// ===========================================================================
struct HomeRemoteAudioCard: View {
    @EnvironmentObject private var audio: AudioHub
    @EnvironmentObject private var voice: RemoteVoiceController
    @AppStorage(FeatureVisibility.remoteAudioKey) private var visibility = FeatureVisibility.auto
    @Environment(\.scenePhase) private var scenePhase
    /// True while a finger is on the talk control. A `GestureState` resets when the gesture
    /// is canceled (not just when it ends), so a canceled press still unkeys.
    @GestureState private var talkHeld = false
    let satellite: SatelliteRecord

    private var visible: Bool {
        switch visibility {
        case .auto: audio.icomAudioReady          // network radio audio present
        case .always: true
        case .off: false
        }
    }

    var body: some View {
        if visible {
            SectionCard("Remote audio (voice)") {
                if !voice.errorText.isEmpty {
                    Text(voice.errorText).font(.caption).foregroundStyle(ODTheme.warning)
                }
                HStack(spacing: 10) {
                    Circle().fill(statusColor).frame(width: 10, height: 10)
                    Text(voice.isTransmitting ? String(localized: "Transmitting") : (voice.isListening ? String(localized: "Listening…") : String(localized: "Off")))
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button(voice.isListening ? "Stop" : "Listen") {
                        voice.isListening ? voice.stopListen() : voice.startListen()
                    }
                    .buttonStyle(.bordered)
                    .tint(voice.isListening ? ODTheme.warning : ODTheme.accent)
                    .disabled(!voice.isListening && !audio.icomAudioReady)
                }
                SatelliteStatusLine(satellite: satellite)
                // Shown under Always with no network radio: there's no mic fallback here
                // (the phone mic is the transmit side), so say why Listen is unavailable.
                if !audio.icomAudioReady && !voice.isListening {
                    Text("Needs an Icom network (RS-BA1) radio connected over CAT. None is connected, so there's nothing to listen to.")
                        .font(.caption).foregroundStyle(ODTheme.warning)
                }

                if voice.isListening {
                    AudioLevelBar(level: voice.micLevel)
                    pttButton
                    if let why = voice.pttBlockedReason {
                        Text(why).font(.caption2).foregroundStyle(ODTheme.warning)
                    } else if !voice.pttOverCAT {
                        Text("No CAT PTT on this radio — use VOX, or the TRANSMIT button just sends mic audio.")
                            .font(.caption2).foregroundStyle(ODTheme.muted)
                    }
                }

                Text("Listen to the radio and hold TRANSMIT to talk — an SSB or FM voice QSO through the phone over your Icom network (RS-BA1) radio. Network only: with a USB interface iOS can capture just one input at a time (the USB input is the radio's receive audio), so the phone mic isn't available to transmit. Use earphones to avoid feedback. Experimental: validate the network audio on your radio.")
                    .font(.caption2).foregroundStyle(ODTheme.muted)
            }
        }
    }

    private var statusColor: Color {
        if voice.isTransmitting { return ODTheme.warning }
        if voice.isListening { return ODTheme.good }
        return ODTheme.muted
    }

    /// Hold-to-talk: press starts TX; release, a canceled gesture, the control leaving the
    /// screen or the app leaving the foreground ends it.
    private var pttButton: some View {
        Text(voice.isTransmitting ? String(localized: "ON AIR — release to stop") : String(localized: "HOLD TO TRANSMIT"))
            .font(.callout.weight(.bold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(voice.isTransmitting ? ODTheme.warning : ODTheme.accent.opacity(0.15))
            .foregroundStyle(voice.isTransmitting ? .white : ODTheme.accent)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ODTheme.accent.opacity(0.5), lineWidth: 1))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($talkHeld) { _, held, _ in held = true }
                    .onEnded { _ in voice.talkReleased() }
            )
            .onChange(of: talkHeld) { _, held in held ? voice.talkPressed() : voice.talkReleased() }
            .onChange(of: scenePhase) { _, phase in if phase != .active { voice.talkReleased() } }
            .onDisappear { voice.talkReleased() }
    }
}

// ===========================================================================
//  VoiceMemoControl — record a quick spoken note with a QSO stub
//
//  Used on the pass-recording card and the Log screen. Records through the shared
//  AudioHub capture (built-in mic allowed: memos are spoken by the operator) up to
//  PassRecorder.memoCap, then saves the clip with the recordings and logs a QSO stub
//  — UTC time, satellite, transponder mode and frequencies, no callsign — linked to
//  it, to be completed after the pass.
// ===========================================================================
struct VoiceMemoControl: View {
    @EnvironmentObject private var audio: AudioHub
    @EnvironmentObject private var store: OrbitStore
    @EnvironmentObject private var rig: RigController
    @EnvironmentObject private var qso: QSOStore
    @ObservedObject private var memo = PassRecorder.memo
    /// The satellite to tag the memo with; nil uses the selected satellite.
    var satellite: SatelliteRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button { toggle() } label: {
                    Label(memo.isRecording ? "Stop memo" : "Voice memo",
                          systemImage: memo.isRecording ? "stop.circle.fill" : "mic.circle")
                }
                .buttonStyle(.bordered)
                .tint(memo.isRecording ? ODTheme.warning : ODTheme.accent)
                if memo.isRecording {
                    Text("\(ODFormat.duration(memo.elapsed)) / \(ODFormat.duration(PassRecorder.memoCap))")
                        .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.warning)
                        .fixedSize()
                    LiveMetersReader(meters: memo.meters) { m in AudioLevelBar(level: m.level) }
                }
            }
            if !memo.errorText.isEmpty {
                Text(memo.errorText).font(.caption).foregroundStyle(ODTheme.warning)
            }
            Text("Speak a note (up to \(Int(PassRecorder.memoCap / 60)) min); it's saved with your recordings and a QSO stub with the time, satellite, mode and frequencies is added to the Log for you to complete later. Uses the built-in mic or a headset — or, with a USB audio interface connected, that interface's input.")
                .font(.caption2).foregroundStyle(ODTheme.muted)
        }
    }

    private func toggle() {
        Self.toggle(satellite: satellite ?? store.selectedSatellite, audio: audio, store: store, rig: rig, qso: qso)
    }

    /// Start or stop the voice memo (shared with the Log screen's toolbar action).
    static func toggle(satellite sat: SatelliteRecord?, audio: AudioHub, store: OrbitStore,
                       rig: RigController, qso: QSOStore) {
        let memo = PassRecorder.memo
        if memo.isRecording { memo.stop(); return }
        guard let source = audio.makeSource(allowMicFallback: true) else {
            memo.errorText = String(localized: "No audio input available.")
            return
        }
        var stub = QSORecord.prefilled(satellite: sat, transponder: sat.flatMap { rig.transponder(for: $0) },
                                       myGrid: store.operatorGrid6, myCall: qso.config.myCall,
                                       defaultRst: qso.config.defaultRst)
        if let sat, rig.config.tuning.cwOnUplink(linear: rig.transponder(for: sat)?.isLinear ?? false, digital: false) {
            stub.mode = "CW"; stub.uplinkMode = nil; stub.downlinkMode = nil
            stub.rstSent = qso.config.rst(for: "CW"); stub.rstRcvd = stub.rstSent
        }
        memo.startMemo(source: source, qso: qso, stub: stub)
    }
}

// ===========================================================================
//  AudioExplorerScreen — waveform, playback and markers for a saved recording
//
//  Opened from the Log's recordings list (tap a row, or Explore in its context
//  menu). The envelope and spectrogram come from `AudioEnvelopeCache` (computed off
//  the main actor and cached beside the clip); pass events and the operator's
//  markers come from the `RecordingSidecar`. The overview strip shows the whole
//  file; the detail view below zooms (pinch or the magnifier buttons) and scrolls
//  (drag) and follows the playhead while playing.
// ===========================================================================

/// The envelope plus derived drawing data, compared by identity so the waveform
/// canvases only redraw when the viewport changes (not on every playhead tick).
final class EnvelopeBox: @unchecked Sendable {
    let envelope: AudioEnvelope
    /// Largest absolute sample, to scale quiet recordings to the view height.
    let peak: Float
    let spectrogramImage: CGImage?

    init(_ envelope: AudioEnvelope) {
        self.envelope = envelope
        var p: Float = 0
        for v in envelope.mins where -v > p { p = -v }
        for v in envelope.maxs where v > p { p = v }
        peak = p > 0 ? p : 1
        spectrogramImage = envelope.spectrogram.flatMap(Self.image)
    }

    /// RGBA image of the spectrogram, high frequencies at the top.
    private static func image(_ s: AudioSpectrogram) -> CGImage? {
        guard s.columns > 0, s.rows > 0, s.data.count >= s.columns * s.rows else { return nil }
        var rgba = [UInt8](repeating: 255, count: s.columns * s.rows * 4)
        for c in 0..<s.columns {
            for r in 0..<s.rows {
                let v = Double(s.data[c * s.rows + r]) / 255
                let (red, green, blue) = color(v)
                let o = ((s.rows - 1 - r) * s.columns + c) * 4
                rgba[o] = red; rgba[o + 1] = green; rgba[o + 2] = blue
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: s.columns, height: s.rows, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: s.columns * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Dark blue → blue → yellow ramp (dark background like the FT4 waterfall).
    private static func color(_ v: Double) -> (UInt8, UInt8, UInt8) {
        func b(_ x: Double) -> UInt8 { UInt8(max(0, min(255, x * 255))) }
        if v < 0.33 { let t = v / 0.33; return (b(0.05), b(0.07 + 0.05 * t), b(0.12 + 0.45 * t)) }
        if v < 0.66 { let t = (v - 0.33) / 0.33; return (b(0.05 + 0.15 * t), b(0.12 + 0.5 * t), b(0.57 + 0.4 * t)) }
        let t = (v - 0.66) / 0.34
        return (b(0.2 + 0.8 * t), b(0.62 + 0.33 * t), b(0.97 - 0.7 * t))
    }
}

@MainActor
final class AudioExplorerModel: ObservableObject {
    @Published private(set) var box: EnvelopeBox?
    @Published private(set) var progress: Double = 0
    @Published private(set) var loadError: String?
    @Published private(set) var sidecar = RecordingSidecar()
    let entry: RecordingEntry
    let url: URL

    init(entry: RecordingEntry) {
        self.entry = entry
        url = QSOStore.recordingsDir.appendingPathComponent(entry.filename)
        sidecar = RecordingSidecar.load(for: url)
    }

    func loadEnvelope() async {
        guard box == nil else { return }
        do {
            let env = try await AudioEnvelopeCache.loadOrCompute(url) { [weak self] p in
                Task { @MainActor in self?.progress = p }
            }
            let built = await Task.detached(priority: .userInitiated) { EnvelopeBox(env) }.value
            box = built
        } catch is CancellationError {
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// Compute AOS/TCA/LOS markers once, from the satellite's current orbital elements
    /// and the operator's station, for a pass recording whose satellite is known.
    func lookUpPassIfNeeded(satellites: [SatelliteRecord], observer: ObserverSite, duration: TimeInterval) async {
        guard !sidecar.passLookupDone, entry.isMemo != true, !entry.sat.isEmpty, duration > 0,
              let record = satellites.first(where: { $0.name.caseInsensitiveCompare(entry.sat) == .orderedSame })
        else { return }
        let start = entry.start
        let pass = await Task.detached(priority: .utility) {
            RecordingSidecar.findPass(record, observer: observer, recordingStart: start, duration: duration)
        }.value
        sidecar.passMarkers = pass.map {
            RecordingSidecar.passMarkers(aos: $0.aos, tca: $0.tca, los: $0.los, maxElevation: $0.maxElevation,
                                         recordingStart: start, duration: duration)
        } ?? []
        sidecar.passLookupDone = true
        sidecar.save(for: url)
    }

    @discardableResult
    func addMarker(at offset: TimeInterval) -> RecordingMarker {
        let m = RecordingMarker(offset: offset, label: "Marker \(sidecar.userMarkers.count + 1)")
        sidecar.userMarkers.append(m)
        sidecar.userMarkers.sort { $0.offset < $1.offset }
        sidecar.save(for: url)
        return m
    }

    func rename(_ id: UUID, to label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = sidecar.userMarkers.firstIndex(where: { $0.id == id }) else { return }
        sidecar.userMarkers[i].label = trimmed
        sidecar.save(for: url)
    }

    func delete(_ id: UUID) {
        sidecar.userMarkers.removeAll { $0.id == id }
        sidecar.save(for: url)
    }
}

struct AudioExplorerScreen: View {
    @EnvironmentObject private var store: OrbitStore
    @StateObject private var model: AudioExplorerModel
    @StateObject private var playback = ExplorerPlayback()
    @State private var viewport = TimelineViewport(duration: 0)
    @State private var panBase: TimelineViewport?
    @State private var pinchBase: TimelineViewport?
    @State private var showSpectrogram = true
    @State private var renaming: RecordingMarker?
    @State private var renameText = ""
    @ScaledMetric(relativeTo: .body) private var detailHeight: CGFloat = 140
    @ScaledMetric(relativeTo: .body) private var overviewHeight: CGFloat = 40
    @ScaledMetric(relativeTo: .body) private var spectrogramHeight: CGFloat = 72

    init(entry: RecordingEntry) {
        _model = StateObject(wrappedValue: AudioExplorerModel(entry: entry))
    }

    private var entry: RecordingEntry { model.entry }
    private var duration: TimeInterval {
        if playback.duration > 0 { return playback.duration }
        if let d = model.box?.envelope.duration, d > 0 { return d }
        return entry.duration
    }
    private var clock: RecordingClock { RecordingClock(start: entry.start, duration: duration) }
    private var now: TimeInterval { playback.currentTime }
    private var markers: [RecordingMarker] { model.sidecar.allMarkers }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SectionCard(entry.sat.isEmpty ? (entry.isMemo == true ? "Voice memo" : "Recording") : entry.sat) {
                    readout
                    if let err = playback.errorText ?? model.loadError {
                        Text(err).font(.caption).foregroundStyle(ODTheme.warning)
                    }
                    timeline
                    transport
                    zoomControls
                }
                markersCard
            }
            .padding()
        }
        .navigationTitle("Audio Explorer")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            playback.load(model.url)
            viewport = TimelineViewport(duration: duration)
            async let pass: Void = model.lookUpPassIfNeeded(satellites: store.satellites,
                                                            observer: store.preferences.observer,
                                                            duration: duration)
            await model.loadEnvelope()
            await pass
        }
        .onDisappear { playback.stop() }
        .onChange(of: playback.currentTime) { _, t in
            if playback.isPlaying, viewport.isZoomed { viewport.reveal(t) }
        }
        .alert("Rename marker", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Save") { if let m = renaming { model.rename(m.id, to: renameText) }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    // MARK: Readout

    private var readout: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) { elapsedText; Spacer(); utcText(alignment: .trailing) }
            VStack(alignment: .leading, spacing: 4) { elapsedText; utcText(alignment: .leading) }
        }
        .accessibilityElement(children: .combine)
    }

    private var elapsedText: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(RecordingClock.elapsedString(now))
                .font(.title2.weight(.semibold).monospacedDigit())
            Text("of \(RecordingClock.elapsedString(duration)) elapsed")
                .font(.caption).foregroundStyle(ODTheme.muted)
        }
    }

    private func utcText(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(clock.utcString(at: now)).font(.headline.monospacedDigit())
            Text("Started \(ODFormat.utcStamp(entry.start))").font(.caption).foregroundStyle(ODTheme.muted)
        }
    }

    // MARK: Timeline

    @ViewBuilder private var timeline: some View {
        if let box = model.box {
            VStack(alignment: .leading, spacing: 6) {
                overview(box)
                detail(box)
                HStack {
                    Text(RecordingClock.elapsedString(viewport.start))
                    Spacer()
                    Text(RecordingClock.elapsedString(viewport.end))
                }
                .font(.caption2.monospacedDigit()).foregroundStyle(ODTheme.muted)
                .accessibilityHidden(true)
                if showSpectrogram, box.spectrogramImage != nil, let spec = box.envelope.spectrogram {
                    SpectrogramCanvas(box: box, start: viewport.start, visible: viewport.visibleDuration)
                        .frame(height: spectrogramHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay { playheadOverlay }
                        .accessibilityLabel("Spectrogram, 0 to \(Int(spec.maxHz)) hertz")
                }
            }
        } else if model.loadError == nil {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: model.progress) { Text("Analyzing audio…").font(.caption) }
                Text("Building the waveform once; it's saved with the recording so it opens instantly next time.")
                    .font(.caption2).foregroundStyle(ODTheme.muted)
            }
            .frame(minHeight: detailHeight)
        }
    }

    private func overview(_ box: EnvelopeBox) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            let full = TimelineViewport(duration: duration)
            ZStack {
                WaveformCanvas(box: box, start: 0, visible: max(duration, 0.001), color: ODTheme.muted)
                Canvas { ctx, size in
                    if viewport.isZoomed {
                        let x0 = full.x(for: viewport.start, width: w), x1 = full.x(for: viewport.end, width: w)
                        let r = CGRect(x: x0, y: 0, width: max(2, x1 - x0), height: size.height)
                        ctx.fill(Path(r), with: .color(ODTheme.accent.opacity(0.18)))
                        ctx.stroke(Path(r), with: .color(ODTheme.accent), lineWidth: 1)
                    }
                    for m in markers {
                        let x = full.x(for: m.offset, width: w)
                        ctx.fill(Path(CGRect(x: x - 0.5, y: 0, width: 1, height: size.height)),
                                 with: .color(markerColor(m.kind)))
                    }
                    let px = full.x(for: now, width: w)
                    ctx.fill(Path(CGRect(x: px - 1, y: 0, width: 2, height: size.height)), with: .color(.white))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let t = full.offset(atX: v.location.x, width: w)
                playback.seek(to: t)
                viewport.center(on: t)
            })
        }
        .frame(height: overviewHeight)
        .background(ODTheme.background, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }

    private func detail(_ box: EnvelopeBox) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .topLeading) {
                WaveformCanvas(box: box, start: viewport.start, visible: viewport.visibleDuration, color: ODTheme.accent)
                playheadOverlay
                ForEach(markers.filter { $0.offset >= viewport.start && $0.offset <= viewport.end }) { m in
                    Button { playback.seek(to: m.offset) } label: {
                        Text(m.displayLabel)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(markerColor(m.kind), in: Capsule())
                            .foregroundStyle(.white)
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .position(x: min(max(viewport.x(for: m.offset, width: w), 24), w - 24), y: 10)
                    .accessibilityLabel("Marker \(m.displayLabel) at \(RecordingClock.elapsedString(m.offset))")
                    .accessibilityHint("Moves the playhead to this marker")
                }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { v in
                playback.seek(to: viewport.offset(atX: v.location.x, width: w))
            })
            .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { v in
                let base = panBase ?? viewport
                if panBase == nil { panBase = viewport }
                var vp = base
                vp.pan(by: -base.seconds(forWidth: v.translation.width, width: w))
                viewport = vp
            }.onEnded { _ in panBase = nil })
            .simultaneousGesture(MagnifyGesture().onChanged { v in
                let base = pinchBase ?? viewport
                if pinchBase == nil { pinchBase = viewport }
                var vp = base
                vp.zoom(by: v.magnification, anchor: base.offset(atX: v.startLocation.x, width: w))
                viewport = vp
            }.onEnded { _ in pinchBase = nil })
        }
        .frame(height: detailHeight)
        .background(ODTheme.background, in: RoundedRectangle(cornerRadius: 6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Waveform")
        .accessibilityValue("\(RecordingClock.elapsedString(now)) of \(RecordingClock.elapsedString(duration)), \(clock.utcString(at: now))")
        .accessibilityHint("Swipe up or down to skip 5 seconds. Pinch or drag to zoom and scroll.")
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: playback.skip(by: 5)
            case .decrement: playback.skip(by: -5)
            @unknown default: break
            }
        }
    }

    /// The playhead line over the detail views (redrawn on every tick, cheaply).
    private var playheadOverlay: some View {
        GeometryReader { geo in
            let w = geo.size.width
            Canvas { ctx, size in
                for m in markers where m.offset >= viewport.start && m.offset <= viewport.end {
                    let x = viewport.x(for: m.offset, width: w)
                    ctx.fill(Path(CGRect(x: x - 0.5, y: 0, width: 1, height: size.height)),
                             with: .color(markerColor(m.kind).opacity(0.8)))
                }
                if now >= viewport.start, now <= viewport.end {
                    let x = viewport.x(for: now, width: w)
                    ctx.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)), with: .color(.white))
                }
            }
            .allowsHitTesting(false)
        }
        .accessibilityHidden(true)
    }

    // MARK: Controls

    private var transport: some View {
        HStack(spacing: 18) {
            Spacer(minLength: 0)
            skipButton(-15, "gobackward.15", "Back 15 seconds")
            skipButton(-5, "gobackward.5", "Back 5 seconds")
            Button { playback.togglePlay() } label: {
                Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 44)).foregroundStyle(ODTheme.accent)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
            skipButton(5, "goforward.5", "Forward 5 seconds")
            skipButton(15, "goforward.15", "Forward 15 seconds")
            Spacer(minLength: 0)
        }
        .disabled(playback.duration <= 0)
    }

    private func skipButton(_ seconds: TimeInterval, _ symbol: String, _ label: String) -> some View {
        Button { playback.skip(by: seconds) } label: {
            Image(systemName: symbol).font(.title2).foregroundStyle(ODTheme.accent)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(LocalizedStringKey(label)))
    }

    private var zoomControls: some View {
        HStack(spacing: 12) {
            Button { zoom(0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                .disabled(!viewport.canZoomOut)
                .accessibilityLabel("Zoom out")
            Text(String(format: "%.1f×", viewport.zoom))
                .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.muted)
                .accessibilityLabel(String(format: String(localized: "Zoom %.1f times"), viewport.zoom))
            Button { zoom(2) } label: { Image(systemName: "plus.magnifyingglass") }
                .disabled(!viewport.canZoomIn)
                .accessibilityLabel("Zoom in")
            Button("Fit") { viewport.reset() }
                .disabled(!viewport.isZoomed)
                .accessibilityLabel("Show the whole recording")
            Spacer(minLength: 0)
            if model.box?.spectrogramImage != nil {
                Toggle("Spectrogram", isOn: $showSpectrogram)
                    .toggleStyle(.button).font(.caption)
            }
        }
        .buttonStyle(.bordered)
        .tint(ODTheme.accent)
    }

    /// Zoom around the playhead when it's in view, else around the window's center.
    private func zoom(_ factor: Double) {
        let anchor = (now >= viewport.start && now <= viewport.end) ? now : (viewport.start + viewport.end) / 2
        viewport.zoom(by: factor, anchor: anchor)
    }

    // MARK: Markers

    private var markersCard: some View {
        SectionCard("Markers") {
            Button {
                let m = model.addMarker(at: now)
                renameText = m.label
                renaming = m
            } label: {
                Label("Add marker at \(RecordingClock.elapsedString(now))", systemImage: "bookmark")
            }
            .buttonStyle(.bordered)
            .tint(ODTheme.accent)
            if markers.isEmpty {
                Text("No markers yet. Add one at the playhead to note a call, a decode or a fade.")
                    .font(.caption).foregroundStyle(ODTheme.muted)
            }
            ForEach(markers) { m in markerRow(m) }
            if !model.sidecar.passMarkers.isEmpty {
                Text("AOS, TCA and LOS are predicted from the satellite's current orbital elements and your station location.")
                    .font(.caption2).foregroundStyle(ODTheme.muted)
            }
        }
    }

    private func markerRow(_ m: RecordingMarker) -> some View {
        HStack(spacing: 10) {
            Button { playback.seek(to: m.offset); viewport.reveal(m.offset) } label: {
                HStack(spacing: 10) {
                    Image(systemName: m.isPassEvent ? "antenna.radiowaves.left.and.right" : "bookmark.fill")
                        .foregroundStyle(markerColor(m.kind))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.displayLabel).font(.subheadline.weight(.semibold))
                        Text("\(RecordingClock.elapsedString(m.offset)) · \(clock.utcString(at: m.offset))")
                            .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Moves the playhead to this marker")
            if !m.isPassEvent {
                Menu {
                    markerActions(m)
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(ODTheme.accent)
                }
                .accessibilityLabel("Options for \(m.displayLabel)")
            }
        }
        .contextMenu { if !m.isPassEvent { markerActions(m) } }
    }

    @ViewBuilder private func markerActions(_ m: RecordingMarker) -> some View {
        Button { renameText = m.label; renaming = m } label: { Label("Rename", systemImage: "pencil") }
        Button(role: .destructive) { model.delete(m.id) } label: { Label("Delete", systemImage: "trash") }
    }

    private func markerColor(_ kind: RecordingMarkerKind) -> Color {
        switch kind {
        case .aos: ODTheme.good
        case .tca: ODTheme.accent
        case .los: ODTheme.warning
        case .user: Color(red: 0.74, green: 0.47, blue: 0.95)
        }
    }
}

/// Min/max waveform of `start ..< start + visible` seconds, one column per point.
private struct WaveformCanvas: View {
    let box: EnvelopeBox
    let start: TimeInterval
    let visible: TimeInterval
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let env = box.envelope
            let mid = size.height / 2
            let scale = Double(size.height / 2 - 2) / Double(box.peak)
            ctx.fill(Path(CGRect(x: 0, y: mid - 0.25, width: size.width, height: 0.5)),
                     with: .color(ODTheme.grid))
            let cols = max(1, Int(size.width.rounded(.up)))
            let per = visible / Double(cols)
            var path = Path()
            for x in 0..<cols {
                let t0 = start + Double(x) * per
                guard t0 < env.duration, let e = env.extent(from: t0, to: t0 + per) else { continue }
                let top = mid - Double(e.max) * scale, bottom = mid - Double(e.min) * scale
                path.addRect(CGRect(x: Double(x), y: top, width: 1, height: max(0.5, bottom - top)))
            }
            ctx.fill(path, with: .color(color))
        }
    }
}

/// The spectrogram for the same window as the detail waveform.
private struct SpectrogramCanvas: View {
    let box: EnvelopeBox
    let start: TimeInterval
    let visible: TimeInterval

    var body: some View {
        Canvas { ctx, size in
            guard let image = box.spectrogramImage, let spec = box.envelope.spectrogram,
                  box.envelope.sampleRate > 0, visible > 0 else { return }
            let colDur = Double(spec.hopFrames) / box.envelope.sampleRate
            let c0 = max(0, Int((start / colDur).rounded(.down)))
            let c1 = min(spec.columns, Int(((start + visible) / colDur).rounded(.up)) + 1)
            guard c1 > c0, let crop = image.cropping(to: CGRect(x: c0, y: 0, width: c1 - c0, height: spec.rows)) else { return }
            let x0 = (Double(c0) * colDur - start) / visible * size.width
            let x1 = (Double(c1) * colDur - start) / visible * size.width
            ctx.draw(Image(decorative: crop, scale: 1).interpolation(.medium).resizable(),
                     in: CGRect(x: x0, y: 0, width: x1 - x0, height: size.height))
        }
        .background(Color.black)
    }
}

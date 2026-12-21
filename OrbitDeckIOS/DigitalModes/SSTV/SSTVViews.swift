import SwiftUI
import UIKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins

// ===========================================================================
//  SSTVViews.swift — Home SSTV card + image viewer
//
//  The card (shown only when audio is available — Phase 9 gate) live-decodes the
//  received subcarrier into an image; decoded images are saved and listed on the
//  Log screen. The viewer can export an image to the iOS photo library.
// ===========================================================================

struct HomeSSTVCard: View {
    @EnvironmentObject private var audio: AudioHub
    @EnvironmentObject private var decoder: SSTVDecoder
    @EnvironmentObject private var store: OrbitStore
    @AppStorage(FeatureVisibility.sstvKey) private var visibility = FeatureVisibility.auto
    @State private var showSetup = false
    let satellite: SatelliteRecord

    private var visible: Bool {
        switch visibility { case .auto: audio.audioAvailable; case .always: true; case .off: false }
    }

    var body: some View {
        if visible {
            SectionCard("SSTV") {
                AudioHealthBanner(active: decoder.isListening)
                if !decoder.errorText.isEmpty {
                    Text(decoder.errorText).font(.caption).foregroundStyle(ODTheme.warning)
                }
                HStack(spacing: 10) {
                    Circle().fill(decoder.isListening ? ODTheme.good : (decoder.isArmed ? ODTheme.warning : ODTheme.muted))
                        .frame(width: 10, height: 10)
                    Text(headline).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    Spacer()
                    Button(decoder.isListening ? "Stop" : "Start") { toggle() }
                        .buttonStyle(.bordered)
                }
                if decoder.isArmed {
                    Label("Armed — starts when \(decoder.autoSatelliteName) rises above \(Int(decoder.autoMinElevation))°, stops after it sets.",
                          systemImage: "timer")
                        .font(.caption2).foregroundStyle(ODTheme.warning)
                } else if decoder.isListening, decoder.autoStarted {
                    Label("Auto-started — stops after \(decoder.autoSatelliteName) sets.", systemImage: "timer")
                        .font(.caption2).foregroundStyle(ODTheme.muted)
                }
                SatelliteStatusLine(satellite: satellite)
                DopplerFrequencyLine(satellite: satellite)
                if let img = decoder.image {
                    Image(uiImage: img).resizable().scaledToFit()
                        .frame(maxHeight: 240).cornerRadius(6)
                }

                // Outside a Form a menu picker shows only its selection, so label it.
                HStack {
                    Text("Mode").font(.subheadline)
                    Spacer(minLength: 8)
                    Picker("Mode", selection: Binding(
                        get: { decoder.manualMode?.name ?? "" },
                        set: { name in decoder.manualMode = SSTVModes.all.first { $0.name == name } }
                    )) {
                        Text("Auto-detect (VIS)").tag("")
                        ForEach(SSTVModes.all) { m in Text(m.name).tag(m.name) }
                    }
                    .pickerStyle(.menu).labelsHidden().fixedSize()
                }
                .disabled(decoder.isListening)
                if decoder.manualMode == nil, !expectedModes.isEmpty {
                    Text("Expected for \(satellite.name): \(expectedModes.map(\.name).joined(separator: ", ")) — used if the VIS header is damaged or the picture was joined mid-transmission.")
                        .font(.caption2).foregroundStyle(ODTheme.muted)
                }

                Toggle(isOn: $decoder.autoArm) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Auto start/stop by elevation").font(.subheadline)
                        Text("Starts decoding when \(satellite.name) rises above a minimum elevation you set and stops after it sets. Keep OrbitDeck open while armed — iOS may suspend it in the background before audio starts.")
                            .font(.caption2).foregroundStyle(ODTheme.muted)
                    }
                }
                .toggleStyle(.switch)
                if decoder.autoArm {
                    Stepper(value: $decoder.autoMinElevation, in: 0...60, step: 5) {
                        Text("Start above \(Int(decoder.autoMinElevation))°").font(.subheadline)
                    }
                }

                // Level meter + calibration tucked into a disclosure so the card stays
                // uncluttered (mirrors the FT4 card).
                SetupDisclosure("Setup & calibration", isExpanded: $showSetup) {
                    VStack(alignment: .leading, spacing: 8) {
                        // Always available so the operator can set the level before decoding
                        // (persisted across launches); the meter reads 0 until listening.
                        LiveMetersReader(meters: decoder.meters) { m in
                            AudioLevelControl(title: "Input level", gain: $decoder.inputGain, level: m.level)
                        }
                        Text("SSTV is FM — level doesn't set the colors, but keep the meter out of the red and off the floor for a clean decode.")
                            .font(.caption2).foregroundStyle(ODTheme.muted)
                        compensation
                    }
                    .padding(.top, 4)
                }
                .font(.subheadline).tint(ODTheme.accent)
                .onAppear { configureAuto() }
                .onChange(of: satellite.id) { configureAuto() }

                Text("Decodes SSTV live from \(audio.inputDescription(allowMicFallback: visibility == .always)) — the image builds as it receives. Saved images appear on the SSTV Images screen. Keeps decoding with the screen locked or the app backgrounded during a pass.")
                    .font(.caption2).foregroundStyle(ODTheme.muted)
            }
        }
    }

    private var expectedModes: [SSTVMode] { SSTVModes.expected(norad: satellite.id, name: satellite.name) }

    private var headline: String {
        if decoder.isListening { return decoder.modeName.isEmpty ? String(localized: "Listening…") : decoder.modeName }
        return decoder.isArmed ? String(localized: "Armed") : decoder.status
    }

    /// Point the elevation trigger at this card's satellite and audio route.
    private func configureAuto() {
        let hub = audio
        let allowMic = visibility == .always
        decoder.configureAuto(satellite: satellite, store: store) { hub.makeSource(allowMicFallback: allowMic) }
    }

    /// Slant + tuning calibration sliders (like MMSSTV / Robot36). Adjustments
    /// re-decode the current image live from the retained sample buffer.
    private var compensation: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: $decoder.autoTune) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Auto-tune (Doppler)").font(.caption2)
                    Text("Tracks the sync pulse to follow satellite Doppler; the Tuning slider below adds a trim.")
                        .font(.caption2).foregroundStyle(ODTheme.muted)
                }
            }
            .toggleStyle(.switch)
            Toggle(isOn: $decoder.chromaSmoothing) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Chroma smoothing").font(.caption2)
                    Text("Lightly smooths color in Robot and PD pictures to reduce color speckle from a noisy downlink.")
                        .font(.caption2).foregroundStyle(ODTheme.muted)
                }
            }
            .toggleStyle(.switch)
            HStack {
                Text("Slant").font(.caption2).foregroundStyle(ODTheme.muted).lineLimit(1)
                Spacer()
                Text(String(format: "%+.3f%%", decoder.slant * 100))
                    .font(.caption2.monospacedDigit())
            }
            FineSlider(value: $decoder.slant, range: -0.02...0.02, step: 0.0005,
                       label: "Slant", valueText: String(format: "%+.3f%%", decoder.slant * 100))
            HStack {
                Text("Tuning").font(.caption2).foregroundStyle(ODTheme.muted).lineLimit(1)
                Spacer()
                Text(String(format: "%+.0f Hz", decoder.tuningHz))
                    .font(.caption2.monospacedDigit())
            }
            FineSlider(value: $decoder.tuningHz, range: -400...400, step: 5,
                       label: "Tuning", valueText: String(format: "%+.0f Hz", decoder.tuningHz))
            HStack {
                Text("H-shift").font(.caption2).foregroundStyle(ODTheme.muted).lineLimit(1)
                Spacer()
                Text(String(format: "%+.1f ms", decoder.hShiftMs)).font(.caption2.monospacedDigit())
            }
            FineSlider(value: $decoder.hShiftMs, range: -60...60, step: 0.5,
                       label: "H-shift", valueText: String(format: "%+.1f ms", decoder.hShiftMs))
            HStack {
                Text("Contrast").font(.caption2).foregroundStyle(ODTheme.muted).lineLimit(1)
                Spacer()
                Text(String(format: "%.2f×", decoder.contrast)).font(.caption2.monospacedDigit())
            }
            FineSlider(value: $decoder.contrast, range: 0.5...2.5, step: 0.05,
                       label: "Contrast", valueText: String(format: "%.2f×", decoder.contrast))
            HStack {
                Text("Saturation").font(.caption2).foregroundStyle(ODTheme.muted).lineLimit(1)
                Spacer()
                Text(String(format: "%.2f×", decoder.saturation)).font(.caption2.monospacedDigit())
            }
            FineSlider(value: $decoder.saturation, range: 0...2.5, step: 0.05,
                       label: "Saturation", valueText: String(format: "%.2f×", decoder.saturation))
            Button("Reset calibration") {
                decoder.slant = 0; decoder.tuningHz = 0; decoder.hShiftMs = 0
                decoder.contrast = 1; decoder.saturation = 1
            }
            .font(.caption2).buttonStyle(.borderless)
        }
    }

    private func toggle() {
        if decoder.isListening {
            decoder.stop()
        } else if let source = audio.makeSource(allowMicFallback: visibility == .always) {
            decoder.start(source: source, satellite: satellite.name, noradID: satellite.id)
        } else {
            decoder.errorText = String(localized: "No audio interface available.")
        }
    }
}

/// Dedicated gallery of decoded SSTV images (kept out of the QSO log). Tap to view,
/// or use Select to choose several and delete them together.
struct SSTVGalleryScreen: View {
    @EnvironmentObject private var qso: QSOStore
    @State private var viewing: SSTVImageEntry?
    @State private var selecting = false
    @State private var selected = Set<UUID>()
    @State private var confirmDelete = false

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 8)]

    var body: some View {
        Group {
            if qso.sstvImages.isEmpty {
                ContentUnavailableView("No SSTV images yet", systemImage: "photo.on.rectangle.angled",
                                       description: Text("Decode SSTV from the Home SSTV card. It appears when a USB or network audio interface is connected, or always if you set SSTV decode to \u{201C}Always\u{201D} in Settings \u{2192} Audio features to use the built-in microphone. Saved images appear here."))
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(qso.sstvImages) { s in
                            thumb(s)
                                .onTapGesture {
                                    if selecting { toggle(s) } else { viewing = s }
                                }
                        }
                    }
                    .padding(12)
                }
            }
        }
        .navigationTitle(selecting ? "\(selected.count) selected" : "SSTV Images")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !qso.sstvImages.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(selecting ? "Done" : "Select") {
                        selecting.toggle(); selected.removeAll()
                    }
                }
                if selecting {
                    ToolbarItem(placement: .bottomBar) {
                        Button(role: .destructive) { confirmDelete = true } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .disabled(selected.isEmpty)
                    }
                }
            }
        }
        .sheet(item: $viewing) { SSTVViewer(entry: $0) }
        .confirmationDialog(selected.count == 1 ? "Delete 1 image?" : "Delete \(selected.count) images?",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                for s in qso.sstvImages where selected.contains(s.id) { qso.deleteSSTVImage(s) }
                selected.removeAll(); selecting = false
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func toggle(_ s: SSTVImageEntry) {
        if selected.contains(s.id) { selected.remove(s.id) } else { selected.insert(s.id) }
    }

    private func thumb(_ s: SSTVImageEntry) -> some View {
        let isSel = selected.contains(s.id)
        return VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topTrailing) {
                if let img = UIImage(contentsOfFile: QSOStore.sstvDir.appendingPathComponent(s.filename).path) {
                    Image(uiImage: img).resizable().scaledToFit().cornerRadius(6)
                } else {
                    RoundedRectangle(cornerRadius: 6).fill(ODTheme.panel).frame(height: 110)
                        .overlay(Image(systemName: "photo").foregroundStyle(ODTheme.muted))
                }
                if selecting {
                    Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(isSel ? ODTheme.accent : .white)
                        .background(Circle().fill(.black.opacity(0.35)))
                        .padding(6)
                }
            }
            Text("\(s.mode.isEmpty ? "SSTV" : s.mode)\(s.sat.isEmpty ? "" : " · \(s.sat)")")
                .font(.caption2.weight(.semibold)).lineLimit(1)
            Text(ODFormat.utcStamp(s.date)).font(.caption2).foregroundStyle(ODTheme.muted)
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ODTheme.accent, lineWidth: isSel ? 2 : 0))
    }
}

/// Full-screen viewer for a saved SSTV image, with export to Photos, share, and delete.
struct SSTVViewer: View {
    let entry: SSTVImageEntry
    @EnvironmentObject private var qso: QSOStore
    @Environment(\.dismiss) private var dismiss
    @State private var saved = false
    @State private var confirmDelete = false
    @State private var editing = false
    @State private var reDecoding = false

    private var url: URL { QSOStore.sstvDir.appendingPathComponent(entry.filename) }
    private var uiImage: UIImage? { UIImage(contentsOfFile: url.path) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let img = uiImage {
                    Image(uiImage: img).resizable().scaledToFit()
                } else {
                    ContentUnavailableView("Image unavailable", systemImage: "photo")
                }
                Spacer()
                // Clear, labeled actions instead of ambiguous toolbar icons.
                HStack(spacing: 10) {
                    Button { saveToPhotos() } label: {
                        Label(saved ? "Saved" : "Save to Photos", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).disabled(saved || uiImage == nil)

                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered)
                }
                Button { editing = true } label: {
                    Label("Fix image (slant / color)", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).disabled(uiImage == nil)
                if entry.audioFile != nil {
                    Button { reDecoding = true } label: {
                        Label("Re-decode from recording", systemImage: "waveform.badge.magnifyingglass").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                Button(role: .destructive) { confirmDelete = true } label: {
                    Label("Delete image", systemImage: "trash").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .padding()
            .navigationTitle(entry.mode.isEmpty ? "SSTV" : entry.mode)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Delete this image?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { qso.deleteSSTVImage(entry); dismiss() }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $editing) { SSTVImageEditor(entry: entry) }
            .sheet(isPresented: $reDecoding) { SSTVReDecodeView(entry: entry) }
        }
    }

    private func saveToPhotos() {
        guard let img = uiImage else { return }
        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
        saved = true
    }
}

/// Post-decode raster fix-up for a saved SSTV image: straighten the diagonal slant
/// (a horizontal shear that grows down the image), nudge the picture left/right, and
/// adjust brightness/contrast/saturation. Non-destructive — writes a new image so the
/// original is kept. (Geometry + cosmetic only; the Doppler frequency-offset color
/// cast is a demod-domain error and is fixed instead by the live auto-tune / the
/// re-decode-from-recording path.)
struct SSTVImageEditor: View {
    let entry: SSTVImageEntry
    @EnvironmentObject private var qso: QSOStore
    @Environment(\.dismiss) private var dismiss

    @State private var slantPx: Double = 0      // horizontal shift, top→bottom, in pixels
    @State private var hShiftPx: Double = 0
    @State private var brightness: Double = 0
    @State private var contrast: Double = 1
    @State private var saturation: Double = 1
    @State private var preview: UIImage?

    private let ciContext = CIContext(options: nil)
    private var srcURL: URL { QSOStore.sstvDir.appendingPathComponent(entry.filename) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if let p = preview {
                        Image(uiImage: p).resizable().scaledToFit().cornerRadius(6)
                    } else {
                        ContentUnavailableView("Image unavailable", systemImage: "photo")
                    }
                    controls
                }
                .padding()
            }
            .navigationTitle("Fix Image")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Copy") { saveCopy() }.disabled(preview == nil)
                }
            }
            .onAppear(perform: render)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            slider("Slant", $slantPx, -160...160, "%+.0f px")
            slider("H-shift", $hShiftPx, -160...160, "%+.0f px")
            slider("Brightness", $brightness, -0.5...0.5, "%+.2f")
            slider("Contrast", $contrast, 0.4...2.2, "%.2f×")
            slider("Saturation", $saturation, 0...2.2, "%.2f×")
            Button("Reset") {
                slantPx = 0; hShiftPx = 0; brightness = 0; contrast = 1; saturation = 1; render()
            }
            .font(.caption).buttonStyle(.borderless)
        }
    }

    private func slider(_ name: String, _ v: Binding<Double>, _ range: ClosedRange<Double>, _ fmt: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name).font(.caption2).foregroundStyle(ODTheme.muted)
                Spacer()
                Text(String(format: fmt, v.wrappedValue)).font(.caption2.monospacedDigit())
            }
            Slider(value: v, in: range) { editing in if !editing { render() } }
        }
    }

    private func render() {
        guard let ui = UIImage(contentsOfFile: srcURL.path), let cg = ui.cgImage else { preview = nil; return }
        let ci = CIImage(cgImage: cg)
        let extent = ci.extent
        let color = CIFilter.colorControls()
        color.inputImage = ci
        color.brightness = Float(brightness)
        color.contrast = Float(contrast)
        color.saturation = Float(saturation)
        var out = color.outputImage ?? ci
        // Shear x proportional to row + horizontal offset. CIImage is bottom-left origin
        // (y up), so the shear coefficient is negated to act top→bottom like the picture.
        let k = extent.height > 0 ? slantPx / Double(extent.height) : 0
        out = out.transformed(by: CGAffineTransform(a: 1, b: 0, c: CGFloat(-k), d: 1, tx: CGFloat(hShiftPx), ty: 0))
        out = out.cropped(to: extent)
        guard let rendered = ciContext.createCGImage(out, from: extent) else { preview = nil; return }
        preview = UIImage(cgImage: rendered)
    }

    private func saveCopy() {
        guard let p = preview, let data = p.pngData() else { return }
        let name = "SSTV_\(Int(Date().timeIntervalSince1970))_fixed.png"
        let dst = QSOStore.sstvDir.appendingPathComponent(name)
        do {
            try data.write(to: dst)
            let mode = entry.mode.isEmpty ? "SSTV (fixed)" : "\(entry.mode) (fixed)"
            qso.addSSTVImage(SSTVImageEntry(sat: entry.sat, date: Date(), mode: mode, filename: name))
            dismiss()
        } catch {}
    }
}

/// Re-decode a saved image from its captured pass audio with different slant / auto-tune.
/// Unlike the raster editor this re-runs the full demodulator, so it can recover the
/// Doppler color cast as well as geometry. Non-destructive: saves a new image (which
/// references the same recording, so it can be re-decoded again).
struct SSTVReDecodeView: View {
    let entry: SSTVImageEntry
    @EnvironmentObject private var qso: QSOStore
    @Environment(\.dismiss) private var dismiss

    @State private var slantPct: Double = 0        // ±% clock trim
    @State private var tuningHz: Double = 0
    @State private var autoTune = true
    @State private var preview: UIImage?
    @State private var decodedMode = ""
    @State private var working = false
    @State private var failed = false

    private var audioURL: URL? { entry.audioFile.map { QSOStore.sstvDir.appendingPathComponent($0) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if let p = preview {
                        Image(uiImage: p).resizable().scaledToFit().cornerRadius(6)
                        if !decodedMode.isEmpty { Text(decodedMode).font(.caption).foregroundStyle(ODTheme.muted) }
                    } else if working {
                        ProgressView("Decoding…").frame(maxWidth: .infinity, minHeight: 160)
                    } else if failed {
                        ContentUnavailableView("Couldn't decode", systemImage: "waveform.slash",
                                               description: Text("No SSTV image was found in the recording."))
                    } else {
                        ContentUnavailableView("Re-decode", systemImage: "waveform.badge.magnifyingglass",
                                               description: Text("Adjust and tap Decode to rebuild the image from the recorded pass audio."))
                    }
                    controls
                }
                .padding()
            }
            .navigationTitle("Re-decode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Copy") { saveCopy() }.disabled(preview == nil)
                }
            }
            .onAppear { decode() }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Auto-tune (Doppler)", isOn: $autoTune).font(.caption2).toggleStyle(.switch)
            HStack {
                Text("Slant").font(.caption2).foregroundStyle(ODTheme.muted)
                Spacer(); Text(String(format: "%+.3f%%", slantPct)).font(.caption2.monospacedDigit())
            }
            FineSlider(value: $slantPct, range: -2...2, step: 0.05,
                       label: "Slant", valueText: String(format: "%+.3f%%", slantPct))
            HStack {
                Text("Tuning").font(.caption2).foregroundStyle(ODTheme.muted)
                Spacer(); Text(String(format: "%+.0f Hz", tuningHz)).font(.caption2.monospacedDigit())
            }
            FineSlider(value: $tuningHz, range: -400...400, step: 5,
                       label: "Tuning", valueText: String(format: "%+.0f Hz", tuningHz))
            Button(working ? "Decoding…" : "Decode") { decode() }
                .buttonStyle(.borderedProminent).disabled(working)
        }
    }

    private func decode() {
        guard let url = audioURL, !working else { return }
        working = true; failed = false
        let slant = slantPct / 100.0, tuning = tuningHz, auto = autoTune
        let startSec = entry.audioStartSec ?? 0
        let sat = entry.sat
        Task.detached {
            let result: (image: UIImage, mode: String)? = {
                guard let file = try? AVAudioFile(forReading: url) else { return nil }
                let fmt = file.processingFormat
                let n = AVAudioFrameCount(file.length)
                guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n),
                      (try? file.read(into: buf)) != nil, let ch = buf.floatChannelData else { return nil }
                let count = Int(buf.frameLength)
                // Skip to ~1 s before this image began (keeps its VIS header), so a session
                // that decoded several images re-decodes this one.
                let skip = max(0, min(count - 1, Int((startSec - 1.0) * fmt.sampleRate)))
                var samples = [Float](repeating: 0, count: count - skip)
                let p = ch[0]; for i in skip..<count { samples[i - skip] = p[i] }
                return SSTVDecoder().decodeOffline(frames: samples, rate: fmt.sampleRate, forced: nil,
                                                   slant: slant, autoTune: auto, tuning: tuning, satellite: sat)
            }()
            await MainActor.run {
                working = false
                if let result { preview = result.image; decodedMode = result.mode; failed = false }
                else { preview = nil; failed = true }
            }
        }
    }

    private func saveCopy() {
        guard let p = preview, let data = p.pngData() else { return }
        let name = "SSTV_\(Int(Date().timeIntervalSince1970))_redecode.png"
        do {
            try data.write(to: QSOStore.sstvDir.appendingPathComponent(name))
            let mode = decodedMode.isEmpty ? "SSTV (re-decoded)" : "\(decodedMode) (re-decoded)"
            qso.addSSTVImage(SSTVImageEntry(sat: entry.sat, date: Date(), mode: mode, filename: name,
                                            audioFile: entry.audioFile, audioRate: entry.audioRate))
            dismiss()
        } catch {}
    }
}

// MARK: - SSDV

/// SSDV picture receive on the Home packet card: the toggle, the picture building
/// up, and the way into the full SSDV screen.
struct SSDVReceiveSection: View {
    @EnvironmentObject private var ssdv: SSDVReceiver
    @EnvironmentObject private var packet: PacketEngine
    @State private var showScreen = false
    let satellite: SatelliteRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $ssdv.enabled) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Receive SSDV pictures").font(.subheadline)
                    Text("Rebuilds SSDV pictures sent in packet frames (1200 or 9600 baud) while the packet modem runs.")
                        .font(.caption2).foregroundStyle(ODTheme.muted)
                }
            }
            .toggleStyle(.switch)
            if !ssdv.enabled, ssdv.autoArm, SSDVReceiver.mentionsSSDV(satellite) {
                Label("Listening for SSDV automatically — \(satellite.name) sends SSDV pictures.",
                      systemImage: "photo.badge.arrow.down")
                    .font(.caption2).foregroundStyle(ODTheme.good)
            }
            if ssdv.isActive, !packet.isRunning {
                Text("The packet modem is stopped — press Start above to receive pictures.")
                    .font(.caption2).foregroundStyle(ODTheme.warning)
            }
            if !ssdv.errorText.isEmpty {
                Text(ssdv.errorText).font(.caption2).foregroundStyle(ODTheme.warning)
            }
            if let pic = ssdv.pictures.first {
                SSDVPictureView(picture: pic, maxHeight: 200)
            }
            if ssdv.isActive || !ssdv.pictures.isEmpty {
                Button { showScreen = true } label: {
                    Label("SSDV pictures (\(ssdv.pictures.count))", systemImage: "photo.stack")
                }
                .font(.caption).buttonStyle(.borderless)
            }
        }
        .sheet(isPresented: $showScreen) {
            NavigationStack { SSDVScreen() }
        }
    }
}

/// One SSDV picture with its receive progress.
struct SSDVPictureView: View {
    let picture: SSDVPicture
    var maxHeight: CGFloat = 260

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let img = picture.image {
                Image(uiImage: img).resizable().scaledToFit()
                    .frame(maxHeight: maxHeight).cornerRadius(6)
                    .accessibilityLabel("SSDV picture \(picture.title)")
            } else {
                RoundedRectangle(cornerRadius: 6).fill(ODTheme.panel).frame(height: 90)
                    .overlay(ProgressView())
            }
            HStack {
                Text(picture.title).font(.caption.weight(.semibold))
                Text("\(picture.width)×\(picture.height)").font(.caption2.monospacedDigit()).foregroundStyle(ODTheme.muted)
                Spacer()
                if picture.complete {
                    Label("Complete", systemImage: "checkmark.circle.fill").font(.caption2).foregroundStyle(ODTheme.good)
                }
            }
            ProgressView(value: Double(picture.decodedMCUs), total: Double(max(1, picture.totalMCUs)))
                .tint(picture.complete ? ODTheme.good : ODTheme.accent)
            Text(picture.progressText).font(.caption2.monospacedDigit()).foregroundStyle(ODTheme.muted)
            if !picture.missing.isEmpty {
                Text("Missing \(picture.missingCount): \(picture.missingText)")
                    .font(.caption2.monospacedDigit()).foregroundStyle(ODTheme.warning)
            }
            if picture.repaired > 0 {
                Text(picture.repaired == 1 ? String(localized: "1 packet repaired by FEC") : String(localized: "\(picture.repaired) packets repaired by FEC"))
                    .font(.caption2).foregroundStyle(ODTheme.muted)
            }
        }
    }
}

/// The SSDV pictures received this session, with the settings, share and save.
struct SSDVScreen: View {
    @EnvironmentObject private var ssdv: SSDVReceiver
    @Environment(\.dismiss) private var dismiss
    @State private var savedToPhotos: Set<UUID> = []

    var body: some View {
        List {
            Section {
                Toggle("Receive SSDV pictures", isOn: $ssdv.enabled)
                Toggle(isOn: $ssdv.autoArm) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Listen automatically")
                        Text("Checks frames for SSDV whenever the selected satellite lists an SSDV transmitter.")
                            .font(.caption2).foregroundStyle(ODTheme.muted)
                    }
                }
                LabeledContent("Packets heard", value: "\(ssdv.packetsHeard)")
                LabeledContent("Repaired by FEC", value: "\(ssdv.packetsRepaired)")
                if !ssdv.errorText.isEmpty {
                    Text(ssdv.errorText).font(.caption).foregroundStyle(ODTheme.warning)
                }
            } footer: {
                Text("Pictures are saved automatically when complete, or as received so far (missing parts gray) after a pause in reception. Saved pictures appear on the SSTV Images screen.")
            }
            if ssdv.pictures.isEmpty {
                Section {
                    ContentUnavailableView("No SSDV pictures yet", systemImage: "photo.on.rectangle.angled",
                                           description: Text("Turn on Receive SSDV pictures and start the packet modem during a pass of a satellite that sends SSDV."))
                }
            } else {
                Section("Pictures") {
                    ForEach(ssdv.pictures) { pic in
                        VStack(alignment: .leading, spacing: 8) {
                            SSDVPictureView(picture: pic)
                            HStack(spacing: 10) {
                                Button {
                                    if let img = pic.image {
                                        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                                        savedToPhotos.insert(pic.id)
                                    }
                                } label: {
                                    Label(savedToPhotos.contains(pic.id) ? "Saved" : "Save to Photos",
                                          systemImage: savedToPhotos.contains(pic.id) ? "checkmark" : "square.and.arrow.down")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .disabled(pic.image == nil || savedToPhotos.contains(pic.id))
                                if let name = pic.savedFilename {
                                    ShareLink(item: QSOStore.sstvDir.appendingPathComponent(name)) {
                                        Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    Button("Clear list", role: .destructive) { ssdv.clear() }
                }
            }
        }
        .navigationTitle("SSDV Pictures")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
        }
    }
}

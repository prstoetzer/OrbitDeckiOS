import SwiftUI
import Charts
import UniformTypeIdentifiers

// MARK: - Expanded Tools

struct DeepToolsView: View {
    @EnvironmentObject private var store: OrbitStore
    @State private var selected = BenchTools.allTools.first!.id
    @State private var values: [String: String] = [:]
    /// What the operator typed in display units (metric or US customary), kept
    /// separately so a half-typed value isn't reformatted mid-entry. `values`
    /// always holds the tool's own (stored) units.
    @State private var shownText: [String: String] = [:]
    @State private var exportMessage = ""

    /// Unit conversion for a field, unless the tool is the unit converter itself.
    private func conversion(_ field: ToolField) -> (shown: String, toShown: (Double) -> Double, toStored: (Double) -> Double)? {
        guard spec.id != "unitConverter" else { return nil }
        return UnitConversion.inputConversion(for: field.unit, toCustomary: ODFormat.usesCustomary)
    }

    private func display(_ text: String) -> String {
        let localized = String(localized: String.LocalizationValue(text))
        return spec.id == "unitConverter" ? localized : ODFormat.units(localized)
    }

    private var spec: ToolDefinition {
        BenchTools.allTools.first { $0.id == selected } ?? BenchTools.allTools[0]
    }

    private var numeric: [String: Double] {
        Dictionary(uniqueKeysWithValues: spec.fields.map { ($0.id, Double(values[$0.id] ?? "") ?? $0.defaultValue) })
    }

    private var results: [ToolResult] {
        BenchTools.deepParity2Results(for: selected, raw: values, values: numeric)
            ?? BenchTools.deepParityResults(for: selected, values: numeric)
            ?? BenchTools.results(for: selected, values: numeric)
    }

    private func choices(for field: ToolField) -> [String] {
        if spec.id == "unitConverter", field.id == "from" || field.id == "to" {
            let family = Int(Double(values["family"] ?? "") ?? spec.fields.first(where: { $0.id == "family" })?.defaultValue ?? 0)
            return BenchTools.unitChoices(familyIndex: family)
        }
        return field.choices ?? []
    }

    private var categories: [String] {
        Array(Set(BenchTools.allTools.map { $0.category })).sorted()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Menu {
                    ForEach(categories, id: \.self) { category in
                        Section(LocalizedStringKey(category)) {
                            ForEach(BenchTools.allTools.filter { $0.category == category }) { tool in
                                Button(LocalizedStringKey(tool.name)) { selected = tool.id; values = [:]; shownText = [:] }
                            }
                        }
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LocalizedStringKey(spec.category)).font(.caption).foregroundStyle(ODTheme.muted)
                            Text(LocalizedStringKey(spec.name)).font(.headline)
                        }
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").foregroundStyle(ODTheme.muted)
                    }
                    .padding()
                    .background(ODTheme.panel, in: RoundedRectangle(cornerRadius: 10))
                }
                .tint(.primary)

                Text(LocalizedStringKey(spec.description)).foregroundStyle(ODTheme.muted)
                if spec.id == "sciCalc" { SciCalcView() }
                if spec.id == "locationConvert" { LocationConverterView() }
                if spec.id == "gridDistance" { GridDistanceView() }
                if spec.id == "comet" { CometPositionView() }
                if spec.id == "debrisScreen" { DebrisScreenView() }
                if !BenchTools.customViewTools.contains(spec.id) {
                    ForEach(spec.fields) { field in
                        let options = field.isText ? [] : choices(for: field)
                        if !options.isEmpty {
                            // Choice fields: label and menu on one row when both fit,
                            // else stacked, rather than a fixed 150-pt label that
                            // squeezed long option names.
                            AdaptiveMenuRow(field.label) {
                                HStack {
                                    Picker(field.label, selection: Binding(
                                        get: {
                                            let index = Int(Double(values[field.id] ?? "") ?? field.defaultValue)
                                            return max(0, min(options.count - 1, index))
                                        },
                                        set: { values[field.id] = String($0) }
                                    )) {
                                        ForEach(Array(options.enumerated()), id: \.offset) { index, label in
                                            Text(LocalizedStringKey(label)).tag(index)
                                        }
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.menu)
                                    let unit = conversion(field)?.shown ?? field.unit
                                    if !unit.isEmpty { Text(unit).foregroundStyle(ODTheme.muted) }
                                }
                            }
                        } else {
                            HStack {
                                Text(LocalizedStringKey(field.label)).frame(width: 150, alignment: .leading)
                                if field.isText {
                                    let initial = field.defaultText ?? String(field.defaultValue)
                                    TextField(initial, text: Binding(
                                        get: { values[field.id] ?? initial },
                                        set: { values[field.id] = $0 }
                                    ))
                                    .textFieldStyle(.odField)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                } else if let conv = conversion(field) {
                                    let stored = Double(values[field.id] ?? "") ?? field.defaultValue
                                    let initial = String(format: "%g", conv.toShown(stored))
                                    TextField(String(format: "%g", conv.toShown(field.defaultValue)), text: Binding(
                                        get: { shownText[field.id] ?? initial },
                                        set: { text in
                                            shownText[field.id] = text
                                            if let v = Double(text.replacingOccurrences(of: ",", with: ".")) {
                                                values[field.id] = String(conv.toStored(v))
                                            }
                                        }
                                    ))
                                    .textFieldStyle(.odField)
                                    .keyboardType(.numbersAndPunctuation)
                                } else {
                                    TextField(String(field.defaultValue), text: Binding(
                                        get: { values[field.id] ?? String(field.defaultValue) },
                                        set: { values[field.id] = $0 }
                                    ))
                                    .textFieldStyle(.odField)
                                    .keyboardType(.numbersAndPunctuation)
                                }
                                Text(conversion(field)?.shown ?? field.unit).foregroundStyle(ODTheme.muted).frame(width: 65, alignment: .leading)
                            }
                        }
                    }
                    Divider()
                    Text(String(localized: "Result")).font(.headline)
                    ForEach(results) { result in
                        HStack(alignment: .firstTextBaseline) {
                            Text(LocalizedStringKey(result.label)).foregroundStyle(ODTheme.muted).frame(width: 155, alignment: .leading)
                            VStack(alignment: .leading) {
                                Text(display(result.value)).font(.body.monospacedDigit())
                                if !result.note.isEmpty { Text(display(result.note)).font(.caption).foregroundStyle(ODTheme.muted) }
                            }
                        }
                    }
                    if spec.id == "stateVector" { stateVectorExport }
                    }
                }
                .padding().odPanel().padding()
            }
    }

    /// Export controls for the State-vector → GP tool: add the derived orbit to
    /// the catalog (epoch = now, TEME) or share its element set.
    @ViewBuilder private var stateVectorExport: some View {
        let def = BenchTools.stateVectorDefinition(
            rx: numeric["rx"] ?? 0, ry: numeric["ry"] ?? 0, rz: numeric["rz"] ?? 0,
            vx: numeric["vx"] ?? 0, vy: numeric["vy"] ?? 0, vz: numeric["vz"] ?? 0,
            frame: Int(numeric["frame"] ?? 0), epoch: Date())
        Divider()
        if let def {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "Derived orbit epoch is set to now (TEME). Add it to track it, or share the element set."))
                    .font(.caption).foregroundStyle(ODTheme.muted)
                HStack {
                    Button {
                        store.saveManualSatellite(def)
                        exportMessage = String(format: String(localized: "Added %@ to My Satellites (NORAD %lld)."), def.name, Int64(def.norad))
                    } label: { Label(String(localized: "Add to My Satellites"), systemImage: "plus.circle") }
                        .buttonStyle(.borderedProminent)
                    ShareLink(item: Self.elementsText(def)) { Label(String(localized: "Share elements"), systemImage: "square.and.arrow.up") }
                        .buttonStyle(.bordered)
                }
                if !exportMessage.isEmpty {
                    Text(exportMessage).font(.caption).foregroundStyle(ODTheme.good)
                }
            }
        } else {
            Text(String(localized: "Enter a valid elliptical (bound) state vector to enable export."))
                .font(.caption).foregroundStyle(ODTheme.warning)
        }
    }

    private static func elementsText(_ d: ManualSatelliteDefinition) -> String {
        """
        \(d.name) — derived from TEME state vector
        Epoch (UTC): \(ODFormat.utc.string(from: d.epoch))
        Inclination: \(String(format: "%.4f", d.inclinationDeg)) deg
        RAAN: \(String(format: "%.4f", d.raanDeg)) deg
        Eccentricity: \(String(format: "%.7f", d.eccentricity))
        Arg. of perigee: \(String(format: "%.4f", d.argumentOfPerigeeDeg)) deg
        Mean anomaly: \(String(format: "%.4f", d.meanAnomalyDeg)) deg
        Mean motion: \(String(format: "%.8f", d.meanMotionRevPerDay)) rev/day
        Generated by OrbitDeck.
        """
    }
}

/// Traditional "receipt-tape" scientific calculator: type an expression, press =,
/// and each entry+result is appended to a scrolling tape. `Ans` recalls the last
/// result. Shares the whitelisted evaluator (degrees/radians, metric prefixes,
/// RF/orbit helpers).
struct SciCalcView: View {
    private struct Entry: Identifiable { let id = UUID(); let expr: String; let value: String }
    @State private var input = ""
    @State private var tape: [Entry] = []
    @State private var ans = 0.0
    @State private var degrees = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .trailing, spacing: 6) {
                        if tape.isEmpty {
                            Text(String(localized: "Enter an expression and press =. Use Ans for the last result."))
                                .font(.caption).foregroundStyle(ODTheme.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(tape) { row in
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(row.expr).font(.caption.monospaced()).foregroundStyle(ODTheme.muted)
                                Text("= \(row.value)").font(.title3.monospacedDigit().bold())
                            }
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .id(row.id)
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 200)
                .background(ODTheme.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(ODTheme.grid))
                .onChange(of: tape.count) { _, _ in
                    if let last = tape.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(ODTheme.warning) }
            HStack {
                TextField("e.g. porb(500),  100k/2.5,  sin(30)+Ans", text: $input)
                    .textFieldStyle(.odField)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { evaluate() }
                Button { evaluate() } label: { Image(systemName: "equal.circle.fill").font(.title2) }
            }
            HStack(spacing: 10) {
                Picker("Angle", selection: $degrees) { Text("DEG").tag(true); Text("RAD").tag(false) }
                    .pickerStyle(.segmented).fixedSize()
                Button("Ans") { input += "Ans" }.buttonStyle(.bordered).font(.caption)
                Spacer()
                Button(String(localized: "Clear tape")) { tape = []; ans = 0; error = nil }.buttonStyle(.bordered).font(.caption)
            }
            Text(String(format: String(localized: "Infix, %@. Metric prefixes (100k, 2.2n, 5M). Ans = last result. Same functions/constants as listed for the Scientific calculator tool."), degrees ? String(localized: "degrees") : String(localized: "radians")))
                .font(.caption2).foregroundStyle(ODTheme.muted)
        }
    }

    private func evaluate() {
        let expr = input.trimmingCharacters(in: .whitespaces)
        guard !expr.isEmpty else { return }
        do {
            let v = try SafeMathEvaluator().evaluate(expr, variables: ["ans": ans], degrees: degrees)
            ans = v
            tape.append(Entry(expr: expr, value: format(v)))
            input = ""; error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func format(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e15 { return String(format: "%.0f", v) }
        return String(format: "%g", v)
    }
}

// MARK: - Tiny BASIC deep parity

private let deepTinyBasicSample = """
10 REM OrbitDeck Tiny BASIC
20 DIM A(12),@(6)
30 DATA 2,3,5,7,11,13
40 FOR I=0 TO 5: READ @(I): NEXT
50 CLS
60 FOR I=0 TO 11
70 A(I)=50+20*SIN(I*30)
80 LINE 120,67,120+95*COS(I*30),67+A(I)*SIN(I*30),3
90 NEXT
100 CIRCLE 120,67,30,5
110 TEXT 70,4,"ORBITDECK BASIC"
120 PRINT "MY GRID DATA: LAT=",MYLAT," LON=",MYLON
130 IF SATOK=0 THEN 160
140 PRINT "SAT ",SATNOR," AZ=",ROUND(SATAZ)," EL=",ROUND(SATEL)
150 PRINT "NEXT AOS IN ",ROUND(AOSIN)," MIN"
160 SHOW
170 END
"""

struct DeepTinyBasicView: View {
    @EnvironmentObject private var store: OrbitStore
    @State private var source = deepTinyBasicSample
    @State private var output = ""
    @State private var ops: [BasicGraphicOp] = []
    @State private var status = ""
    @State private var inputText: [String: String] = [:]
    @State private var importing = false
    @State private var shareURL: URL?

    private var prompts: [BasicInputPrompt] { CardSatTinyBasicEngine.inputPrompts(in: source) }

    var body: some View {
        GeometryReader { geo in
            // Single scroll container with padding INSIDE it, so the scroll
            // indicator lives in the outer margin and never overlaps the boxes.
            ScrollView {
                Group {
                    if geo.size.width > 820 {
                        HStack(alignment: .top, spacing: 12) { editor; display }
                    } else {
                        VStack(spacing: 12) { editor; display }
                    }
                }
                .padding()
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                if let text = try? String(contentsOf: url, encoding: .utf8) {
                    source = text; status = String(localized: "Opened \(url.lastPathComponent)")
                }
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { run() } label: { Label(String(localized: "Run"), systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent)
                Button { output = ""; ops = []; status = "" } label: { Label(String(localized: "Clear"), systemImage: "trash") }
                    .buttonStyle(.bordered)
                Spacer()
                Menu {
                    Button { importing = true } label: { Label(String(localized: "Open file…"), systemImage: "folder") }
                    Button { source = deepTinyBasicSample } label: { Label(String(localized: "Load sample"), systemImage: "doc.text") }
                    ShareLink(item: source, preview: SharePreview(String(localized: "OrbitDeck BASIC source"))) {
                        Label(String(localized: "Share source"), systemImage: "square.and.arrow.up")
                    }
                } label: { Label(String(localized: "Actions"), systemImage: "ellipsis.circle") }
            }
            .labelStyle(.titleAndIcon)

            Text(String(localized: "Program")).font(.caption.weight(.bold)).foregroundStyle(ODTheme.accent)
            TextEditor(text: $source)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(ODTheme.background)
                .frame(minHeight: 330)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(ODTheme.grid))

            if !prompts.isEmpty {
                DisclosureGroup(String(localized: "INPUT values (collected before RUN)")) {
                    ForEach(Array(prompts.enumerated()), id: \.offset) { index, prompt in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(prompt.label).font(.caption)
                                Text(prompt.variable).font(.caption2.monospaced()).foregroundStyle(ODTheme.muted)
                            }.frame(width: 130, alignment: .leading)
                            TextField(prompt.isString ? String(localized: "text") : String(localized: "0"), text: Binding(
                                get: { inputText["\(index)-\(prompt.variable)"] ?? "" },
                                set: { inputText["\(index)-\(prompt.variable)"] = $0 }
                            ))
                            .textFieldStyle(.odField)
                            .keyboardType(prompt.isString ? .default : .numbersAndPunctuation)
                        }
                    }
                }
            }

            Text(String(localized: "Output")).font(.caption.weight(.bold)).foregroundStyle(ODTheme.accent)
            ScrollView {
                Text(output.isEmpty ? String(localized: "(no output)") : output)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(output.isEmpty ? ODTheme.muted : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(minHeight: 125).odPanel()
            Text(status).font(.caption).foregroundStyle(ODTheme.muted)
        }
        .frame(maxWidth: .infinity)
    }

    private var display: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Display · 240 × 135")).font(.caption.weight(.bold)).foregroundStyle(ODTheme.accent)
            Canvas { context, size in
                let scale = min(size.width / 240, size.height / 135)
                let ox = (size.width - 240 * scale) / 2, oy = (size.height - 135 * scale) / 2
                context.fill(rectPath(CGRect(x: ox, y: oy, width: 240 * scale, height: 135 * scale)), with: .color(.black))
                for op in ops {
                    func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: ox + x * scale, y: oy + y * scale) }
                    let col = Color(hex: CardSatTinyBasicEngine.palette[max(0, min(CardSatTinyBasicEngine.palette.count - 1, op.color))])
                    switch op.kind {
                    case .cls:
                        context.fill(rectPath(CGRect(x: ox, y: oy, width: 240 * scale, height: 135 * scale)), with: .color(.black))
                    case .pset:
                        if op.values.count >= 2 { let q = p(op.values[0], op.values[1]); context.fill(rectPath(CGRect(x: q.x, y: q.y, width: max(1, scale), height: max(1, scale))), with: .color(col)) }
                    case .line:
                        if op.values.count >= 4 { var path = Path(); path.move(to: p(op.values[0], op.values[1])); path.addLine(to: p(op.values[2], op.values[3])); context.stroke(path, with: .color(col), lineWidth: max(1, scale)) }
                    case .circle:
                        if op.values.count >= 3 { let q = p(op.values[0], op.values[1]), rr = op.values[2] * scale; context.stroke(Path(ellipseIn: CGRect(x: q.x - rr, y: q.y - rr, width: 2 * rr, height: 2 * rr)), with: .color(col), lineWidth: max(1, scale)) }
                    case .text:
                        if op.values.count >= 2 { context.draw(Text(op.text).font(.system(size: max(7, 5 * scale), design: .monospaced)).foregroundStyle(.white), at: p(op.values[0], op.values[1]), anchor: .topLeading) }
                    case .show: break
                    }
                }
            }
            .aspectRatio(240 / 135, contentMode: .fit).frame(minHeight: 300).odPanel()

            Text(String(localized: "Supports numeric and A$–Z$ string variables, @()/named arrays with a shared 2048-element budget, DATA/READ/RESTORE, mixed pre-run INPUT, text functions, constants/geometry helpers, PASSAOS/PASSLOS/PASSMAX, ON…GOTO, arbitrary IF…THEN statements, degree trig, SATSEL/TXSEL, LPRINT, graphics, and sandboxed files. Execution is bounded by statement and wall-clock limits."))
                .font(.caption).foregroundStyle(ODTheme.muted)
            Text(String(localized: "BASIC files are confined to OrbitDeck's Application Support/OrbitDeck/Basic directory; programs cannot supply paths or escape that sandbox."))
                .font(.caption).foregroundStyle(ODTheme.muted)
        }
        .frame(maxWidth: .infinity)
    }

    @MainActor private func run() {
        let numericInputs = prompts.enumerated().compactMap { index, prompt -> Double? in
            guard !prompt.isString else { return nil }
            return Double(inputText["\(index)-\(prompt.variable)"] ?? "0") ?? 0
        }
        let stringInputs = prompts.enumerated().compactMap { index, prompt -> String? in
            guard prompt.isString else { return nil }
            return inputText["\(index)-\(prompt.variable)"] ?? ""
        }
        let host = TinyBasicHostContext(observer: store.preferences.observer,
                                        satellites: store.satellites,
                                        selectedNorad: store.preferences.selectedNorad,
                                        favorites: store.preferences.favorites,
                                        weather: store.spaceWeather,
                                        minimumElevation: store.preferences.minElevation,
                                        now: .now)
        do {
            let result = try CardSatTinyBasicEngine().run(source, inputs: numericInputs, stringInputs: stringInputs, host: host, fileDirectory: basicDirectory)
            output = result.output.joined(separator: "\n")
            ops = result.graphics
            status = String(localized: "Executed statements: \(result.steps); graphics calls: \(result.graphics.count).")
        } catch {
            output = "?\(error.localizedDescription)"
            status = error.localizedDescription
        }
    }

    private var basicDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("OrbitDeck", isDirectory: true).appendingPathComponent("Basic", isDirectory: true)
    }
}

// MARK: - Learn deep parity

private struct LearnGeoPoint: Identifiable {
    let id = UUID()
    let latitude: Double
    let longitude: Double
}

private struct LearnEclipseSample: Identifiable {
    let id: Date
    let date: Date
    let sunlit: Bool
}

private struct LearnOrientationPoint: Identifiable {
    let id: Int
    let longitude: Double
    let latitude: Double
}

private enum DeepLearnTopic: String, CaseIterable, Identifiable {
    case kepler = "Kepler / equal area"
    case anomalies = "Orbital anomalies"
    case speed = "Orbital speed"
    case transfer = "Transfers"
    case elementAge = "Element age"
    case decay = "Decay"
    case horizon = "Horizon & footprint"
    case slant = "Slant range"
    case drift = "Track drift"
    case precession = "Precession"
    case orientation = "RAAN / perigee"
    case constellation = "Constellation"
    case coverage = "24 h coverage"
    case eclipse = "Sunlight / eclipse"
    case eclipseTimeline = "Eclipse timeline"
    case pointing = "Pointing"
    case grid = "Grid squares"
    case doppler = "Doppler"
    case duplex = "Duplex practice"
    case transponder = "Transponder"
    case link = "Link budget"
    case antenna = "Antenna pattern"
    case orbitTypes = "Orbit types (animated)"
    case foxAnatomy = "AMSAT Fox anatomy"
    case cubeSatSim = "CubeSat Simulator"
    var id: String { rawValue }
}

struct DeepLearnView: View {
    @EnvironmentObject private var store: OrbitStore
    @State private var topic: DeepLearnTopic = .kepler
    @State private var altitude = 500.0
    @State private var altitude2 = 1200.0
    @State private var elevation = 20.0
    @State private var frequency = 145.8
    @State private var rangeRate = -5.0
    @State private var eirp = 27.0
    @State private var rxGain = 6.0
    @State private var sensitivity = -120.0
    @State private var eccentricity = 0.25
    @State private var anomaly = 45.0
    @State private var planeChange = 10.0
    @State private var raan = 0.0
    @State private var argumentOfPerigee = 0.0
    @State private var gainDBi = 10.0
    @State private var uplink = 145.95
    @State private var downlink = 435.15
    @State private var inverted = true
    @State private var coveragePoints: [LearnGeoPoint] = []
    @State private var eclipseSamples: [LearnEclipseSample] = []
    @State private var pointingPath: [SkyPoint] = []
    @State private var learnStatus = ""
    @State private var gridLatitude = 39.93
    @State private var gridLongitude = -74.89
    @State private var solarIndex = 1.0
    @State private var duplexOffsetKHz = 5.0
    @State private var handoutURL: URL?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Picker(String(localized: "Lesson"), selection: $topic) { ForEach(DeepLearnTopic.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                    .pickerStyle(.menu)
                if let lab = store.preferences.labOrbit {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(String(localized: "Shared OSCARLOCATOR lab orbit")).font(.headline)
                            Text(ODFormat.units(String(format: "%.0f km • e %.3f • i %.1f° • Ω %.1f° • ω %.1f° • M %.1f°", lab.altitudeKm, lab.eccentricity, lab.inclinationDeg, lab.raanDeg, lab.argumentOfPerigeeDeg, lab.meanAnomalyDeg))).font(.caption.monospacedDigit()).foregroundStyle(ODTheme.muted)
                        }
                        Spacer()
                        Button(String(localized: "Use throughout Learn")) {
                            altitude = lab.altitudeKm
                            eccentricity = lab.eccentricity
                            planeChange = lab.inclinationDeg
                            raan = lab.raanDeg
                            argumentOfPerigee = lab.argumentOfPerigeeDeg
                            anomaly = lab.meanAnomalyDeg
                            altitude2 = max(100, lab.altitudeKm * (1 + lab.eccentricity))
                            learnStatus = String(localized: "Loaded all six shared orbital elements into Learn.")
                        }
                    }.padding().odPanel()
                }
                lesson.padding().odPanel()
                HStack {
                    Button(String(localized: "Prepare 4-page classroom handout")) {
                        do { handoutURL = try OrbitExportService.temporaryFile(name: "OrbitDeck-Classroom-Handout.pdf", data: OrbitExportService.learnHandoutPDF(observer: store.preferences.observer, labOrbit: store.preferences.labOrbit)) }
                        catch { learnStatus = error.localizedDescription }
                    }.buttonStyle(.bordered)
                    if let handoutURL { ShareLink(item: handoutURL) { Label(String(localized: "Share PDF"), systemImage: "square.and.arrow.up") } }
                }
                if !learnStatus.isEmpty { Text(learnStatus).font(.caption).foregroundStyle(ODTheme.good) }
                Text(String(localized: "The teaching suite includes coverage, eclipse-timeline, pointing, duplex, decay, grid-square, precession, and orbital-orientation concepts. The shared OSCARLOCATOR lab orbit transfers altitude, eccentricity, inclination, RAAN, argument of perigee, and mean anomaly into Learn, and the classroom handout records all six elements."))
                    .font(.caption).foregroundStyle(ODTheme.muted)
            }.padding()
        }
    }

    @ViewBuilder private var lesson: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch topic {
            case .kepler:
                Text(String(localized: "Kepler's second law: equal areas in equal times")).font(.title2.bold())
                slider(String(localized: "Eccentricity"), $eccentricity, 0...0.8, "")
                slider(String(localized: "Mean anomaly"), $anomaly, 0...360, "°")
                let e = LearnMath.eccentricAnomaly(meanAnomalyRad: anomaly * .pi / 180, eccentricity: eccentricity)
                let nu = LearnMath.trueAnomaly(meanAnomalyDeg: anomaly, eccentricity: eccentricity)
                metric(String(localized: "Eccentric anomaly"), String(format: "%.1f°", e * 180 / .pi))
                metric(String(localized: "True anomaly"), String(format: "%.1f°", nu))
                orbitChart
                Text(String(localized: "The marker advances by mean anomaly—uniform in time—not by true anomaly. It therefore moves faster near perigee and slower near apogee while sweeping equal areas in equal time.")).foregroundStyle(ODTheme.muted)
            case .anomalies:
                Text(String(localized: "Mean, eccentric, and true anomaly")).font(.title2.bold())
                slider(String(localized: "Eccentricity"), $eccentricity, 0...0.85, "")
                slider(String(localized: "Mean anomaly"), $anomaly, 0...360, "°")
                let e = LearnMath.eccentricAnomaly(meanAnomalyRad: anomaly * .pi / 180, eccentricity: eccentricity)
                metric(String(localized: "Mean anomaly M"), String(format: "%.2f°", anomaly))
                metric(String(localized: "Eccentric anomaly E"), String(format: "%.2f°", e * 180 / .pi))
                metric(String(localized: "True anomaly ν"), String(format: "%.2f°", LearnMath.trueAnomaly(meanAnomalyDeg: anomaly, eccentricity: eccentricity)))
                Text(String(localized: "M is the uniform clock angle. E solves Kepler's equation M = E − e·sin(E). ν is the spacecraft's geometric angle from perigee.")).foregroundStyle(ODTheme.muted)
            case .speed:
                Text(String(localized: "Why low satellites move faster")).font(.title2.bold())
                slider(String(localized: "Circular altitude"), $altitude, 100...40000, "km")
                metric(String(localized: "Orbital speed"), ODFormat.units(String(format: "%.3f km/s", LearnMath.circularSpeed(altitudeKm: altitude))))
                metric(String(localized: "Period"), String(format: String(localized: "%.1f min"), LearnMath.circularPeriodMinutes(altitudeKm: altitude)))
                Chart(Array(stride(from: 100, through: 40000, by: 500).enumerated()).map { GraphPoint(id: $0.offset, x: Double($0.element), y: LearnMath.circularSpeed(altitudeKm: Double($0.element))) }) { p in if let y=p.y { LineMark(x:.value("Altitude",p.x),y:.value("Speed",y)) } }.frame(height:260)
            case .transfer:
                Text(String(localized: "Hohmann transfers and plane changes")).font(.title2.bold())
                slider(String(localized: "Initial altitude"), $altitude, 100...36000, "km")
                slider(String(localized: "Final altitude"), $altitude2, 100...42000, "km")
                slider(String(localized: "Plane change"), $planeChange, 0...90, "°")
                let h = LearnMath.hohmannTransfer(r1Km: LearnMath.earthRadiusKm + altitude, r2Km: LearnMath.earthRadiusKm + altitude2)
                let speed = LearnMath.circularSpeed(altitudeKm: altitude2)
                metric(String(localized: "Transfer Δv"), ODFormat.units(String(format: "%.3f km/s", h.total)))
                metric(String(localized: "Transfer time"), String(format: String(localized: "%.1f min"), h.minutes))
                metric(String(localized: "Plane-change Δv"), ODFormat.units(String(format: "%.3f km/s", LearnMath.planeChangeDeltaV(speedKmS: speed, angleDeg: planeChange))))
                Text(String(localized: "Plane changes are cheapest where orbital speed is lowest; large inclination changes can cost more Δv than raising an orbit.")).foregroundStyle(ODTheme.muted)
            case .elementAge:
                Text(String(localized: "Why element age matters")).font(.title2.bold())
                if let sat = store.selectedSatellite {
                    let trust = FeatureEngine.elementTrust(sat)
                    metric(String(localized: "Satellite"), sat.name)
                    metric(String(localized: "Element age"), String(format: String(localized: "%.2f days"), trust.ageDays))
                    metric(String(localized: "Planning level"), trust.level)
                    Text(trust.note).foregroundStyle(ODTheme.muted)
                    Text(String(localized: "Drag, maneuvers, and model error accumulate primarily along track. Precision Doppler and antenna pointing should use fresher elements than broad pass planning.")).foregroundStyle(ODTheme.muted)
                } else { Text(String(localized: "Select a satellite first.")) }
            case .decay:
                Text(String(localized: "Atmospheric decay and why perigee matters")).font(.title2.bold())
                if let sat = store.selectedSatellite {
                    Picker(String(localized: "Solar activity"), selection: $solarIndex) {
                        Text(String(localized: "Low")).tag(0.0); Text(String(localized: "Mean")).tag(1.0); Text(String(localized: "High")).tag(2.0)
                    }.pickerStyle(.segmented)
                    let estimate = LearnMath.decayEstimate(meanMotion: sat.meanMotionRevPerDay, eccentricity: sat.eccentricity, bstar: sat.bstar, solarIndex: Int(solarIndex))
                    metric(String(localized: "Perigee"), ODFormat.units(String(format: "%.0f km", sat.perigeeKm)))
                    metric("B*", String(format: "%.6g", sat.bstar))
                    metric(String(localized: "Anchor"), estimate.source)
                    metric(String(localized: "Lifetime"), estimate.days < 0 ? String(localized: "no usable data") : estimate.days.isInfinite ? String(localized: "effectively stable") : estimate.days < 365.25 ? String(format: String(localized: "%.0f days"), estimate.days) : String(format: String(localized: "%.1f years"), estimate.days/365.25))
                    Text(String(localized: "Drag grows rapidly as perigee enters denser atmosphere. Eccentric satellites spend only a small part of each orbit near perigee, so the decay model includes that dwell-time effect rather than treating the entire orbit as if it were at perigee.")).foregroundStyle(ODTheme.muted)
                } else { Text(String(localized: "Select a satellite first.")) }
            case .horizon:
                Text(String(localized: "How altitude expands the footprint")).font(.title2.bold())
                slider(String(localized: "Altitude"), $altitude, 100...40000, "km")
                metric(String(localized: "Horizon radius"), ODFormat.units(String(format: "%.0f km", LearnMath.horizonRadiusKm(altitudeKm: altitude))))
                metric(String(localized: "Angular radius"), String(format: "%.1f°", LearnMath.horizonRadiusKm(altitudeKm: altitude) / LearnMath.earthRadiusKm * 180 / .pi))
            case .slant:
                Text(String(localized: "Why range changes strongly near the horizon")).font(.title2.bold())
                slider(String(localized: "Altitude"), $altitude, 100...2000, "km")
                slider(String(localized: "Elevation"), $elevation, 0...90, "°")
                metric(String(localized: "Slant range"), ODFormat.units(String(format: "%.0f km", LearnMath.slantRangeKm(altitudeKm: altitude, elevationDeg: elevation))))
                Chart((0...90).enumerated().map { GraphPoint(id:$0.offset,x:Double($0.element),y:LearnMath.slantRangeKm(altitudeKm:altitude,elevationDeg:Double($0.element))) }) { p in if let y=p.y { LineMark(x:.value("Elevation",p.x),y:.value("Range",y)) } }.frame(height:260)
            case .drift:
                Text(String(localized: "Earth turns beneath each orbit")).font(.title2.bold())
                slider(String(localized: "Altitude"), $altitude, 100...40000, "km")
                metric(String(localized: "Orbital period"), String(format: String(localized: "%.1f min"),LearnMath.circularPeriodMinutes(altitudeKm:altitude)))
                metric(String(localized: "Westward shift"), String(format: String(localized: "%.1f° / orbit"),LearnMath.trackDriftDegrees(altitudeKm:altitude)))
            case .precession:
                Text(String(localized: "J2 precession: Earth is not perfectly spherical")).font(.title2.bold())
                slider(String(localized: "Altitude"), $altitude, 200...40000, "km")
                slider(String(localized: "Inclination"), $planeChange, 0...180, "°")
                slider(String(localized: "Eccentricity"), $eccentricity, 0...0.7, "")
                let mm = 1440 / LearnMath.circularPeriodMinutes(altitudeKm: altitude)
                let rates = LearnMath.j2Rates(meanMotionRevDay: mm, inclinationDeg: planeChange, eccentricity: eccentricity)
                metric(String(localized: "RAAN drift"), String(format: String(localized: "%+.3f°/day"), rates.nodeDegDay))
                metric(String(localized: "Perigee drift"), String(format: String(localized: "%+.3f°/day"), rates.perigeeDegDay))
                metric(String(localized: "Sun-sync target"), String(format: String(localized: "error %+.3f°/day"), rates.nodeDegDay - 0.9856))
                Text(String(localized: "J2 rotates the orbital plane and the line of apsides. Near-polar retrograde LEOs can use this naturally to keep the orbital plane aligned with the Sun.")).foregroundStyle(ODTheme.muted)
            case .orientation:
                Text(String(localized: "RAAN, argument of perigee, and position")).font(.title2.bold())
                slider(String(localized: "Inclination"), $planeChange, 0...180, "°")
                slider(String(localized: "RAAN Ω"), $raan, 0...360, "°")
                slider(String(localized: "Arg. perigee ω"), $argumentOfPerigee, 0...360, "°")
                slider(String(localized: "Eccentricity"), $eccentricity, 0...0.8, "")
                slider(String(localized: "Mean anomaly M"), $anomaly, 0...360, "°")
                Chart(orientationPath) { point in
                    LineMark(
                        x: .value("Inertial longitude", point.longitude),
                        y: .value("Geocentric latitude", point.latitude),
                        series: .value("Orbit", "Path")
                    )
                }
                .chartXScale(domain: -180...180)
                .chartYScale(domain: -90...90)
                .frame(height: 260)
                let perigee = orientationPoint(trueAnomalyDeg: 0)
                let currentNu = LearnMath.trueAnomaly(meanAnomalyDeg: anomaly, eccentricity: eccentricity)
                let current = orientationPoint(trueAnomalyDeg: currentNu)
                metric(String(localized: "Ascending node"), String(format: String(localized: "Ω ≈ %.1f° inertial longitude"), normalized360(raan)))
                metric(String(localized: "Perigee point"), String(format: String(localized: "%+.1f° lat / %+.1f° lon"), perigee.latitude, perigee.longitude))
                metric(String(localized: "Current ν"), String(format: "%.1f°", currentNu))
                metric(String(localized: "Current point"), String(format: String(localized: "%+.1f° lat / %+.1f° lon"), current.latitude, current.longitude))
                Text(String(localized: "RAAN rotates the entire orbital plane around Earth's spin axis. Argument of perigee rotates the ellipse within that plane, moving the low/high apsides without changing the plane itself. Mean anomaly advances the spacecraft around the ellipse. This is an inertial orientation sketch: Earth rotation and J2 drift are intentionally omitted so each element's role stays visible.")).foregroundStyle(ODTheme.muted)
            case .constellation:
                Text(String(localized: "Continuous-coverage intuition")).font(.title2.bold())
                slider(String(localized: "Altitude"), $altitude, 200...36000, "km")
                slider(String(localized: "Minimum elevation"), $elevation, 0...30, "°")
                let n = LearnMath.constellationSatellites(altitudeKm: altitude, minimumElevationDeg: elevation)
                metric(String(localized: "Idealized ring minimum"), n == Int.max ? "—" : String(localized: "~\(n) satellites"))
                Text(String(localized: "This is a geometry-only ring estimate. Real constellations need multiple planes, overlap, phasing, capacity, and outage margin.")).foregroundStyle(ODTheme.muted)
            case .coverage:
                Text(String(localized: "Accumulated footprint over 24 hours")).font(.title2.bold())
                if let sat = store.selectedSatellite {
                    metric(String(localized: "Satellite"), sat.name)
                    Button(String(localized: "Compute 24 h coverage")) { Task { await computeCoverage(sat) } }.buttonStyle(.borderedProminent)
                    if coveragePoints.isEmpty {
                        Text(learnStatus.isEmpty ? String(localized: "Compute to sample the satellite sub-point every three minutes.") : learnStatus).foregroundStyle(ODTheme.muted)
                    } else {
                        coverageMap
                        Text(String(localized: "Each point is a three-minute sub-satellite sample. Polar/high-inclination orbits spread coverage across latitude; low-inclination orbits remain confined to a belt.")).foregroundStyle(ODTheme.muted)
                    }
                } else { Text(String(localized: "Select a satellite first.")) }
            case .eclipse:
                Text(String(localized: "Beta angle and eclipse seasons")).font(.title2.bold())
                slider(String(localized: "Altitude"), $altitude, 100...40000, "km")
                let threshold = LearnMath.eclipseBetaThresholdDeg(altitudeKm: altitude)
                metric(String(localized: "Eclipse possible"), String(format:"|β| < %.1f°",threshold))
                metric(String(localized: "Continuous sunlight"), String(format:"|β| ≥ %.1f°",threshold))
                Text(String(localized: "When the orbital plane is tilted far enough toward the Sun, Earth's shadow misses the orbit entirely.")).foregroundStyle(ODTheme.muted)
            case .eclipseTimeline:
                Text(String(localized: "Sunlight and shadow over several orbits")).font(.title2.bold())
                if let sat = store.selectedSatellite {
                    Button(String(localized: "Compute next six orbits")) { Task { await computeEclipseTimeline(sat) } }.buttonStyle(.borderedProminent)
                    if !eclipseSamples.isEmpty {
                        Chart(eclipseSamples) { sample in
                            LineMark(x: .value("Time", sample.date), y: .value("Sunlit", sample.sunlit ? 1 : 0), series: .value("State", "Sunlight"))
                        }.chartYScale(domain: -0.1...1.1).frame(height: 220)
                        metric(String(localized: "Samples"), "\(eclipseSamples.count)")
                    } else { Text(learnStatus.isEmpty ? String(localized: "Compute a timeline from the propagated Sun/shadow state.") : learnStatus).foregroundStyle(ODTheme.muted) }
                } else { Text(String(localized: "Select a satellite first.")) }
            case .pointing:
                Text("Pointing through the next visible pass").font(.title2.bold())
                if let sat = store.selectedSatellite {
                    Button("Load next pass") { Task { await computePointing(sat) } }.buttonStyle(.borderedProminent)
                    if !pointingPath.isEmpty {
                        Chart(pointingPath) { p in
                            LineMark(x: .value("Time", p.date), y: .value("Elevation", p.elevation))
                        }.frame(height: 230)
                        metric("Start azimuth", String(format: "%.0f°", pointingPath.first?.azimuth ?? 0))
                        metric("End azimuth", String(format: "%.0f°", pointingPath.last?.azimuth ?? 0))
                    } else { Text(learnStatus.isEmpty ? String(localized: "Load a pass to see how antenna elevation changes from AOS through TCA to LOS.") : learnStatus).foregroundStyle(ODTheme.muted) }
                } else { Text(String(localized: "Select a satellite first.")) }
            case .grid:
                Text("Maidenhead grid squares").font(.title2.bold())
                slider("Latitude", $gridLatitude, -90...90, "°")
                slider("Longitude", $gridLongitude, -180...180, "°")
                metric("4-character grid", FeatureEngine.latLonToGrid4(latitude: gridLatitude, longitude: gridLongitude))
                metric("Your QTH", FeatureEngine.latLonToGrid4(latitude: store.preferences.observer.latitude, longitude: store.preferences.observer.longitude))
                Text("Maidenhead turns latitude/longitude into compact radio locators. Four-character fields are convenient for broad satellite footprint exercises; six-character locators add local precision.").foregroundStyle(ODTheme.muted)
            case .doppler:
                Text("Range rate becomes frequency shift").font(.title2.bold())
                slider("Frequency", $frequency, 29...2400, "MHz")
                slider("Range rate", $rangeRate, -8...8, "km/s")
                metric("One-way Doppler", String(format:"%+.0f Hz",LearnMath.dopplerHz(freqMHz:frequency,rangeRateKmS:rangeRate)))
                Chart((-80...80).enumerated().map { GraphPoint(id:$0.offset,x:Double($0.element)/10,y:LearnMath.dopplerHz(freqMHz:frequency,rangeRateKmS:Double($0.element)/10)) }) { p in if let y=p.y { LineMark(x:.value("Range rate",p.x),y:.value("Shift",y)) } }.frame(height:260)
            case .transponder:
                Text("Linear transponder passband mapping").font(.title2.bold())
                slider("Uplink center", $uplink, 100...2500, "MHz")
                slider("Downlink center", $downlink, 100...2500, "MHz")
                Toggle("Inverting transponder", isOn: $inverted)
                slider("Dial offset", $elevation, -50...50, "kHz")
                let mapped = inverted ? -elevation : elevation
                metric("Uplink", String(format:"%.6f MHz",uplink + elevation/1000))
                metric("Downlink", String(format:"%.6f MHz",downlink + mapped/1000))
                Text(LocalizedStringKey(inverted ? "Moving up in frequency on the uplink moves down by the same passband offset on the downlink." : "Non-inverting transponders preserve the passband offset direction.")).foregroundStyle(ODTheme.muted)
            case .link:
                Text("Free-space link budget sandbox").font(.title2.bold())
                slider("Frequency", $frequency, 29...2400, "MHz")
                slider("Range", $altitude, 100...5000, "km")
                slider("TX EIRP", $eirp, -10...50, "dBm")
                slider("RX gain", $rxGain, -5...25, "dBi")
                slider("Sensitivity", $sensitivity, -145 ... -80, "dBm")
                let loss=LearnMath.fsplDb(rangeKm:altitude,freqMHz:frequency),rx=eirp-loss+rxGain,margin=rx-sensitivity
                metric("Path loss",String(format:"%.1f dB",loss));metric("RX power",String(format:"%.1f dBm",rx));metric("Margin",String(format:"%+.1f dB",margin))
            case .duplex:
                Text("Full-duplex linear-transponder tuning").font(.title2.bold())
                slider("Range rate", $rangeRate, -8...8, "km/s")
                slider("Downlink offset", $duplexOffsetKHz, -20...20, "kHz")
                if let tp = store.selectedSatellite?.transponders.first(where: { $0.isLinear && $0.uplinkCenter > 0 && $0.downlinkCenter > 0 }) {
                    let offsetHz = duplexOffsetKHz * 1000
                    let parked = Double(tp.downlinkCenter) + offsetHz
                    let ideal = LearnMath.fixedDownlinkUplinkHz(downlinkCenterHz: tp.downlinkCenter, uplinkCenterHz: tp.uplinkCenter, downlinkOffsetHz: offsetHz, rangeRateKmS: rangeRate, inverted: tp.invert)
                    metric("Transponder", tp.description.isEmpty ? tp.kind : tp.description)
                    metric("Passband", tp.invert ? "inverting" : "non-inverting")
                    metric("Park receiver", String(format: "%.6f MHz", parked/1e6))
                    metric("Tune transmitter", String(format: "%.6f MHz", Double(ideal)/1e6))
                    metric("TX offset", String(format: "%+.0f Hz", Double(ideal - tp.uplinkCenter)))
                    Text("For linear satellites, full-duplex operating means listening to your own signal while correcting the transmitting leg. The sign reverses across the pass as range rate changes.").foregroundStyle(ODTheme.muted)
                } else {
                    Text("Select a satellite with a loaded linear transponder to practice fixed-downlink tuning.").foregroundStyle(ODTheme.muted)
                }
            case .antenna:
                Text("Gain and beamwidth tradeoff").font(.title2.bold())
                slider("Antenna gain", $gainDBi, 0...30, "dBi")
                let bw = LearnMath.antennaBeamwidthApprox(gainDBi: gainDBi)
                metric("Approx. HPBW", String(format:"%.1f°",bw))
                Chart((-900...900).enumerated().map { item -> GraphPoint in
                    let angle=Double(item.element)/10, sigma=max(1,bw/2.355), level=exp(-0.5*pow(angle/sigma,2)); return GraphPoint(id:item.offset,x:angle,y:level)
                }) { p in if let y=p.y { LineMark(x:.value("Angle",p.x),y:.value("Relative gain",y)) } }.frame(height:260)
                Text("Higher gain concentrates energy into a narrower beam, improving link margin at the cost of more demanding pointing.").foregroundStyle(ODTheme.muted)
            case .orbitTypes:
                Text("Orbit types, animated").font(.title2.bold())
                OrbitArchetypesLesson()
            case .foxAnatomy:
                Text("Inside an AMSAT Fox CubeSat").font(.title2.bold())
                FoxAnatomyLesson()
            case .cubeSatSim:
                Text("The AMSAT CubeSat Simulator").font(.title2.bold())
                CubeSatSimLesson()
            }
        }
    }

    private var orientationPath: [LearnOrientationPoint] {
        stride(from: 0.0, through: 360.0, by: 3.0).enumerated().map { item in
            let p = orientationPoint(trueAnomalyDeg: item.element)
            return LearnOrientationPoint(id: item.offset, longitude: p.longitude, latitude: p.latitude)
        }
    }

    private func orientationPoint(trueAnomalyDeg: Double) -> (longitude: Double, latitude: Double) {
        let omega = raan * .pi / 180
        let inc = planeChange * .pi / 180
        let u = (argumentOfPerigee + trueAnomalyDeg) * .pi / 180
        let x = cos(omega) * cos(u) - sin(omega) * sin(u) * cos(inc)
        let y = sin(omega) * cos(u) + cos(omega) * sin(u) * cos(inc)
        let z = sin(u) * sin(inc)
        let latitude = asin(max(-1, min(1, z))) * 180 / .pi
        let longitude = normalized180(atan2(y, x) * 180 / .pi)
        return (longitude, latitude)
    }

    private func normalized180(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value <= -180 { value += 360 }
        return value
    }

    private func normalized360(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value < 0 { value += 360 }
        return value
    }

    private var coverageMap: some View {
        Canvas { context, size in
            var grid = Path()
            for lon in stride(from: -180.0, through: 180.0, by: 30.0) {
                let x = (lon + 180) / 360 * size.width
                grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: size.height))
            }
            for lat in stride(from: -90.0, through: 90.0, by: 30.0) {
                let y = (90 - lat) / 180 * size.height
                grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(ODTheme.grid), lineWidth: 0.5)
            for p in coveragePoints {
                let x = (p.longitude + 180) / 360 * size.width
                let y = (90 - p.latitude) / 180 * size.height
                context.fill(Path(ellipseIn: CGRect(x: x-1.5, y: y-1.5, width: 3, height: 3)), with: .color(ODTheme.accent.opacity(0.75)))
            }
        }.frame(height: 260).background(ODTheme.panel)
    }

    @MainActor private func computeCoverage(_ sat: SatelliteRecord) async {
        learnStatus = String(localized: "Computing…")
        do {
            var points: [LearnGeoPoint] = []
            let start = Date()
            for minute in stride(from: 0.0, through: 1440.0, by: 3.0) {
                let p = try OrbitPredictor.subpoint(sat, at: start.addingTimeInterval(minute*60))
                points.append(.init(latitude: p.latitude, longitude: p.longitude))
            }
            coveragePoints = points; learnStatus = String(localized: "\(points.count) samples")
        } catch { learnStatus = error.localizedDescription }
    }

    @MainActor private func computeEclipseTimeline(_ sat: SatelliteRecord) async {
        learnStatus = String(localized: "Computing…")
        do {
            let start = Date(), duration = max(1, sat.periodMinutes) * 6 * 60
            var samples: [LearnEclipseSample] = []
            var t = 0.0
            while t <= duration {
                let date = start.addingTimeInterval(t)
                let look = try OrbitPredictor.look(sat, observer: store.preferences.observer, at: date)
                samples.append(.init(id: date, date: date, sunlit: look.sunlit))
                t += 60
            }
            eclipseSamples = samples; learnStatus = String(localized: "\(samples.count) one-minute samples")
        } catch { learnStatus = error.localizedDescription }
    }

    @MainActor private func computePointing(_ sat: SatelliteRecord) async {
        learnStatus = String(localized: "Finding pass…")
        do {
            let passes = try OrbitPredictor.predictPasses(sat, observer: store.preferences.observer, minElevation: store.preferences.minElevation, maxCount: 1, horizonDays: 3)
            guard let pass = passes.first else { learnStatus = String(localized: "No qualifying pass in the next three days."); return }
            pointingPath = try OrbitPredictor.skyPath(sat, observer: store.preferences.observer, pass: pass, step: 20)
            learnStatus = String(format: String(localized: "Max elevation %@"), ODFormat.angle(pass.maxElevation))
        } catch { learnStatus = error.localizedDescription }
    }

    private var orbitChart: some View {
        let a = 1.0, b = sqrt(max(0.001, 1 - eccentricity*eccentricity)), focus = eccentricity
        let points = (0...180).map { i -> GraphPoint in let t = Double(i) * 2 * .pi / 180; return GraphPoint(id:i,x:a*cos(t)-focus,y:b*sin(t)) }
        let nu = LearnMath.trueAnomaly(meanAnomalyDeg: anomaly, eccentricity: eccentricity) * .pi / 180
        let r=(1-eccentricity*eccentricity)/(1+eccentricity*cos(nu))
        let sx=r*cos(nu),sy=r*sin(nu)
        return Chart {
            ForEach(points) { p in if let y=p.y { LineMark(x:.value("x",p.x),y:.value("y",y)) } }
            PointMark(x:.value("Spacecraft",sx),y:.value("Spacecraft",sy)).symbolSize(80).foregroundStyle(ODTheme.warning)
            PointMark(x:.value("Earth",0),y:.value("Earth",0)).symbolSize(100).foregroundStyle(ODTheme.accent)
        }
        // Equal spans on both axes and a square plot area, so the ellipse is drawn
        // true to shape. The fixed domain covers x from −1.8 (apogee at e = 0.8) to
        // +1 (the circle at e = 0) and keeps Earth still while the slider moves.
        .chartXScale(domain:-1.9...1.1).chartYScale(domain:-1.5...1.5)
        .chartPlotStyle { plot in plot.aspectRatio(1, contentMode: .fit) }
        .frame(height:280)
    }

    @ViewBuilder private func slider(_ label:String,_ value:Binding<Double>,_ range:ClosedRange<Double>,_ unit:String)->some View {
        let localizedLabel = String(localized: LocalizedStringResource(stringLiteral: label))
        let formattedValue = String(format: "%.1f", value.wrappedValue) + (unit.isEmpty ? "" : " \(unit)")
        VStack(alignment:.leading){Text(String(format: String(localized: "%@: %@"), localizedLabel, formattedValue)).font(.caption.monospacedDigit());Slider(value:value,in:range)}
    }
    private func metric(_ label: String, _ value: String) -> some View {
        HStack {
            Text(LocalizedStringKey(label)).foregroundStyle(ODTheme.muted)
            Spacer()
            Text(ODFormat.units(String(localized: String.LocalizationValue(value))))
                .font(.body.monospacedDigit())
        }
    }
}

// MARK: - Learn: orbit archetypes, Fox anatomy, CubeSatSim (CardSat parity)

/// Animated orbit archetypes (CardSat Help → o): each ellipse drawn to scale with
/// Earth at the focus, the satellite advancing by Kepler's equation (one orbit
/// every ~8 s, so it visibly speeds up at perigee).
struct OrbitArchetypesLesson: View {
    private struct Archetype: Identifiable {
        let id: String
        let perigeeKm: Double, apogeeKm: Double, inclination: Double
        let use: String, caption: String
    }
    // Shapes and uses ported from CardSat's OZ_ARCH table.
    private let archetypes: [Archetype] = [
        .init(id: "LEO", perigeeKm: 500, apogeeKm: 500, inclination: 51, use: "ISS, most CubeSats, weather",
              caption: "Low Earth orbit: a few hundred km up, about 90–100 minutes per lap. Passes last 10–15 minutes with fast Doppler, but path loss is low — a handheld and a small Yagi work FM birds."),
        .init(id: "Polar / SSO", perigeeKm: 700, apogeeKm: 700, inclination: 98, use: "Imaging, sun-synchronous",
              caption: "A slightly retrograde polar orbit whose plane precesses ~1°/day (J2) to keep pace with the Sun, so it crosses each latitude at the same local time every day. Polar orbits see every point on Earth."),
        .init(id: "MEO", perigeeKm: 20_200, apogeeKm: 20_200, inclination: 55, use: "GPS / GNSS navigation",
              caption: "Medium Earth orbit: 2,000–35,786 km. GNSS satellites at ~20,200 km circle twice a sidereal day; each one is visible for hours at a time."),
        .init(id: "GEO", perigeeKm: 35_786, apogeeKm: 35_786, inclination: 0, use: "TV, weather, comms (QO-100)",
              caption: "Geostationary: one lap per sidereal day over the equator, so the satellite hangs still in your sky — no tracking or Doppler. QO-100 at 25.9° E is the amateur one."),
        .init(id: "Molniya / HEO", perigeeKm: 500, apogeeKm: 39_900, inclination: 63.4, use: "High-latitude comms, long dwell",
              caption: "Highly elliptical, 12 h period at the critical 63.4° inclination (apogee doesn't drift). The satellite races through perigee and loiters for hours near apogee — the AO-10/AO-13/AO-40 style of amateur orbit."),
        .init(id: "Amateur MEO", perigeeKm: 5_900, apogeeKm: 5_900, inclination: 71, use: "GreenCube (IO-117) digipeater",
              caption: "A rare amateur bird above LEO: at ~5,900 km GreenCube's footprint spans continents, giving long, slow passes and intercontinental digital contacts.")
    ]
    @State private var selected = "LEO"
    @State private var start = Date()

    var body: some View {
        let arch = archetypes.first { $0.id == selected } ?? archetypes[0]
        VStack(alignment: .leading, spacing: 10) {
            // Six orbit names ("Molniya / HEO", "Amateur MEO") don't fit segments on a
            // phone, so pick from a compact menu.
            HStack {
                Text("Orbit").foregroundStyle(ODTheme.muted)
                Spacer()
                Picker("Orbit", selection: $selected) { ForEach(archetypes) { Text(LocalizedStringKey($0.id)).tag($0.id) } }
                    .pickerStyle(.menu).labelsHidden().fixedSize()
            }
            .onChange(of: selected) { _, _ in start = Date() }
            TimelineView(.animation) { context in
                Canvas { ctx, size in draw(arch, in: &ctx, size: size, t: context.date.timeIntervalSince(start)) }
            }
            .frame(height: 260)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 10))
            .accessibilityLabel("Animation of a \(arch.id) orbit around Earth, drawn to scale")
            let a = 6378.137 + (arch.perigeeKm + arch.apogeeKm) / 2
            let period = 2 * Double.pi * sqrt(a * a * a / 398_600.4418) / 60
            HStack {
                Text(ODFormat.units(String(format: "%.0f × %.0f km", arch.perigeeKm, arch.apogeeKm)))
                Spacer()
                Text(String(format: "i %.1f°", arch.inclination))
                Spacer()
                Text(period < 120 ? String(format: String(localized: "%.0f min"), period) : String(format: "%.1f h", period / 60))
            }
            .font(.caption.monospacedDigit())
            Text(LocalizedStringKey(arch.use)).font(.subheadline.bold())
            Text(LocalizedStringKey(arch.caption)).foregroundStyle(ODTheme.muted)
            Text("Drawn to scale (Earth radius 6,378 km); the dot runs one orbit every 8 seconds, so speed changes around an ellipse are real.")
                .font(.caption).foregroundStyle(ODTheme.muted)
        }
    }

    private func draw(_ arch: Archetype, in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let re = 6378.137
        let rp = re + arch.perigeeKm, ra = re + arch.apogeeKm
        let a = (rp + ra) / 2, e = (ra - rp) / (ra + rp), b = a * sqrt(1 - e * e)
        // Fit the whole ellipse (focus at Earth's center) into the canvas.
        let scale = min((size.width - 24) / (2 * a), (size.height - 24) / (2 * b))
        let earthCenter = CGPoint(x: size.width / 2 - (a * e) * scale, y: size.height / 2)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        ctx.stroke(Path(ellipseIn: CGRect(x: center.x - a * scale, y: center.y - b * scale, width: 2 * a * scale, height: 2 * b * scale)),
                   with: .color(ODTheme.grid), lineWidth: 1)
        let er = max(3, re * scale)
        ctx.fill(Path(ellipseIn: CGRect(x: earthCenter.x - er, y: earthCenter.y - er, width: 2 * er, height: 2 * er)),
                 with: .color(ODTheme.mapLand))
        ctx.stroke(Path(ellipseIn: CGRect(x: earthCenter.x - er, y: earthCenter.y - er, width: 2 * er, height: 2 * er)),
                   with: .color(ODTheme.good), lineWidth: 1)
        // Position from mean anomaly (perigee on the left, toward −x from the focus).
        func point(_ m: Double) -> CGPoint {
            var ecc = m
            for _ in 0..<12 { ecc -= (ecc - e * sin(ecc) - m) / (1 - e * cos(ecc)) }
            let x = a * (cos(ecc) - e), y = b * sin(ecc)
            return CGPoint(x: earthCenter.x - x * scale, y: earthCenter.y - y * scale)
        }
        let m = (t / 8).truncatingRemainder(dividingBy: 1) * 2 * Double.pi
        for k in 1...24 {
            let p = point(m - Double(k) * 0.03)
            let r = 2.5 * (1 - Double(k) / 26)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                     with: .color(ODTheme.warning.opacity(0.6 * (1 - Double(k) / 25))))
        }
        let p = point(m)
        ctx.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)), with: .color(ODTheme.warning))
    }
}

/// Rotating 1U Fox CubeSat with cycling callouts (CardSat Help → a). Labels and
/// facts as verified in CardSat against AMSAT's Fox documentation (amsat.org).
struct FoxAnatomyLesson: View {
    private struct Callout { let title: String; let text: String; let anchor: (Double, Double, Double) }
    private let callouts: [Callout] = [
        .init(title: "Deployable antennas", text: "70 cm receive and 2 m transmit whips — the only deployables on the spacecraft.", anchor: (0, 1, 0)),
        .init(title: "Solar panels", text: "Fixed cells on all six sides, so it makes power in any attitude.", anchor: (0, 0, 1)),
        .init(title: "Battery", text: "Rechargeable; runs the satellite through eclipse.", anchor: (-0.3, -0.3, 0)),
        .init(title: "IHU computer", text: "The Internal Housekeeping Unit — the hub that runs every subsystem.", anchor: (0.3, 0.2, 0)),
        .init(title: "FM transponder", text: "70 cm up, 2 m down: a repeater in the sky, with 200 bps telemetry under the voice.", anchor: (0, -0.4, 0.3)),
        .init(title: "Magnetic stabilization", text: "Permanent magnets align the cube with Earth's magnetic field.", anchor: (-0.4, 0.5, -0.2)),
        .init(title: "Experiment bay", text: "Student science payloads, e.g. a MEMS-gyro attitude experiment.", anchor: (0.4, -0.4, -0.3))
    ]
    @State private var spinning = true
    @State private var labelOffset = 0
    @State private var start = Date()
    @State private var frozenAngle = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TimelineView(.animation(paused: !spinning)) { context in
                let elapsed = context.date.timeIntervalSince(start)
                let theta = spinning ? frozenAngle + elapsed * 0.45 : frozenAngle
                // Clamp and wrap non-negatively: `start` is reset on Spin, and a timeline
                // date just before it would otherwise give a negative index.
                let step = Int(max(0, elapsed) / 4.5) + labelOffset
                let index = ((step % callouts.count) + callouts.count) % callouts.count
                let callout = callouts[index]
                VStack(alignment: .leading, spacing: 6) {
                    Canvas { ctx, size in draw(&ctx, size: size, theta: theta, anchor: callout.anchor) }
                        .frame(height: 230)
                        .background(Color.black, in: RoundedRectangle(cornerRadius: 10))
                    Text(LocalizedStringKey(callout.title)).font(.headline).foregroundStyle(ODTheme.warning)
                    Text(LocalizedStringKey(callout.text)).foregroundStyle(ODTheme.muted).frame(minHeight: 40, alignment: .top)
                }
            }
            .onTapGesture { labelOffset += 1 }
            .accessibilityLabel("Rotating Fox CubeSat with labeled parts. Tap for the next label.")
            HStack {
                Button(spinning ? "Pause spin" : "Spin") {
                    if spinning { frozenAngle += Date().timeIntervalSince(start) * 0.45 } else { start = Date() }
                    spinning.toggle()
                }
                Button("Next label") { labelOffset += 1 }
            }
            .buttonStyle(.bordered)
            Text("1U CubeSat · 10 × 10 × 10 cm").font(.caption.monospaced())
            Text("What is a CubeSat?").font(.headline)
            Text("A tiny standardized satellite built from 10 cm cubes (“1U”). Standard sizes and deployers let students and small teams fly as secondary payloads on big launches — space at a classroom scale.")
                .foregroundStyle(ODTheme.muted)
            Text("AMSAT's Fox series").font(.headline)
            Text("Fox is AMSAT's line of 1U CubeSats: a complete working satellite — radios, computer, power, antennas — in one 10 cm cube. Their mission is to keep FM satellite contacts easy: each Fox flies an FM voice repeater you can work with simple gear, plus 200 bps telemetry hidden under the voice audio. Fox birds also host student experiments, like the MEMS-gyro attitude sensor — the CubeSat as a teaching platform in orbit.")
                .foregroundStyle(ODTheme.muted)
            Text("Hear the same Fox-style telemetry on your bench with the CubeSat Simulator lesson.")
                .font(.caption).foregroundStyle(ODTheme.muted)
        }
    }

    private func draw(_ ctx: inout GraphicsContext, size: CGSize, theta: Double, anchor: (Double, Double, Double)) {
        let s = min(size.width, size.height) * 0.2
        let cx = size.width * 0.42, cy = size.height * 0.58
        let tilt = 0.35, ct = cos(theta), st = sin(theta), cp = cos(tilt), sp = sin(tilt)
        // Body → screen: spin about Y, tilt about X, orthographic; z kept for painter order.
        func project(_ x: Double, _ y: Double, _ z: Double) -> (CGPoint, Double) {
            let x1 = x * ct + z * st, z1 = -x * st + z * ct
            return (CGPoint(x: cx + x1 * s, y: cy - (y * cp - z1 * sp) * s), y * sp + z1 * cp)
        }
        var v: [(CGPoint, Double)] = []
        for ix in [-1.0, 1.0] { for iy in [-1.0, 1.0] { for iz in [-1.0, 1.0] { v.append(project(ix, iy, iz)) } } }
        let faces = [[0, 1, 3, 2], [4, 5, 7, 6], [0, 1, 5, 4], [2, 3, 7, 6], [0, 2, 6, 4], [1, 3, 7, 5]]
        let ordered = faces.sorted { a, b in a.map { v[$0].1 }.reduce(0, +) < b.map { v[$0].1 }.reduce(0, +) }
        for (n, face) in ordered.enumerated() {
            var path = Path()
            path.move(to: v[face[0]].0)
            for k in face.dropFirst() { path.addLine(to: v[k].0) }
            path.closeSubpath()
            let front = n >= 3
            ctx.fill(path, with: .color(front ? Color(red: 0.10, green: 0.16, blue: 0.30) : Color(red: 0.05, green: 0.07, blue: 0.12)))
            if front {   // solar-cell grid on the visible faces
                for g in 1...2 {
                    let t = Double(g) / 3
                    func lerp(_ p: CGPoint, _ q: CGPoint) -> CGPoint { CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t) }
                    var grid = Path()
                    grid.move(to: lerp(v[face[0]].0, v[face[1]].0)); grid.addLine(to: lerp(v[face[3]].0, v[face[2]].0))
                    grid.move(to: lerp(v[face[0]].0, v[face[3]].0)); grid.addLine(to: lerp(v[face[1]].0, v[face[2]].0))
                    ctx.stroke(grid, with: .color(ODTheme.accent.opacity(0.7)), lineWidth: 0.8)
                }
            }
            ctx.stroke(path, with: .color(.cyan), lineWidth: 1.2)
        }
        // Deployable whips rotate with the body.
        let base = project(0, 1, 0).0
        var whips = Path()
        whips.move(to: base); whips.addLine(to: project(1.4, 2.3, 0.15).0)
        whips.move(to: base); whips.addLine(to: project(-0.7, 2.5, -0.1).0)
        ctx.stroke(whips, with: .color(.yellow), lineWidth: 1.5)
        // Leader from the label corner to the rotating anchor.
        let target = project(anchor.0, anchor.1, anchor.2).0
        var leader = Path()
        leader.move(to: CGPoint(x: size.width - 16, y: 18)); leader.addLine(to: target)
        ctx.stroke(leader, with: .color(ODTheme.warning), lineWidth: 1)
        ctx.fill(Path(ellipseIn: CGRect(x: target.x - 3, y: target.y - 3, width: 6, height: 6)), with: .color(ODTheme.warning))
    }
}

/// CubeSat Simulator intro (CardSat Help → c; facts from cubesatsim.com via CardSat).
struct CubeSatSimLesson: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                Text("What it is").font(.headline)
                Text("The AMSAT CubeSatSim is a fully open-source, low-cost working model of a satellite — solar panels, battery, UHF radio and a 3D-printed frame — built for STEM and ham education. Inside are a Raspberry Pi Zero 2 and a Raspberry Pi Pico on three custom boards (Main, Battery, Solar).")
                Text("What it does").font(.headline)
                Text("Everything a real bird does, on a desk: the panels charge the battery, sensors read the spacecraft, and it beacons real telemetry formats — APRS, Fox-style DUV FSK, BPSK, SSTV images and CW — on about 434.9 MHz FM.")
                Text("Why it matters").font(.headline)
                Text("Power budgets, telemetry and command & control — hands-on satellite systems with no launch required. You can command it over the air with DTMF, APRS or a brief carrier; the commands and mode numbers are in References → CubeSatSim C2C.")
                Text("Get one, build one").font(.headline)
                Text("No-solder kits and bare PCBs are sold through the AMSAT Store; documentation and build guides are at cubesatsim.com, and the source is at github.com/alanbjohnston/CubeSatSim.")
            }
            .foregroundStyle(.primary)
            HStack {
                Link("cubesatsim.com", destination: URL(string: "https://cubesatsim.com")!)
                Spacer()
                Link("AMSAT", destination: URL(string: "https://www.amsat.org")!)
            }
            .font(.callout)
        }
    }
}

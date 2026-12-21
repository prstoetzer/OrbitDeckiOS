import SwiftUI
import UniformTypeIdentifiers

private enum SatMode: String, CaseIterable, Identifiable {
    case catalog = "Catalog"
    case visible = "Visible now"
    case byType = "By type"
    var id: String { rawValue }
}

private struct VisibleSat: Identifiable, Sendable {
    let satellite: SatelliteRecord
    let elevation: Double
    let azimuth: Double
    var id: UInt { satellite.id }
}

struct SatellitesView: View {
    @EnvironmentObject private var store: OrbitStore
    @State private var searchText = ""
    @State private var favoritesOnly = false
    @State private var showingImporter = false
    @State private var showingImportedElements = false
    @State private var showingManualEditor = false
    @State private var manualEditorRecord: SatelliteRecord?
    @State private var showingTransponderManager = false
    @State private var showingOnlineSearch = false
    @State private var mode: SatMode = .catalog
    @State private var visibleNow: [VisibleSat] = []
    @State private var visibleScanning = false
    @State private var visibleScannedAt: Date?
    /// NORAD → newest AMSAT "Heard" report (last 24 h), from the cached summary.
    @State private var heardByNorad: [UInt: Date] = [:]
    /// The satellite whose operating note is being edited (context menu).
    @State private var noteEditorSatellite: SatelliteRecord?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Toggle("Favorites", isOn: $favoritesOnly)
                    .toggleStyle(.button)

                Spacer()

                Menu {
                    Button {
                        showingOnlineSearch = true
                    } label: {
                        Label("Search CelesTrak Online", systemImage: "magnifyingglass.circle")
                    }
                    Button {
                        manualEditorRecord = nil
                        showingManualEditor = true
                    } label: {
                        Label("Add Manual Satellite", systemImage: "plus.circle")
                    }
                    Button {
                        showingTransponderManager = true
                    } label: {
                        Label("Manual Transponders", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .disabled(store.selectedSatellite == nil)
                    Button {
                        showingImporter = true
                    } label: {
                        Label("Import Elements (OMM / TLE)", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        showingImportedElements = true
                    } label: {
                        Label("Imported Elements (\(store.importedElements.count))", systemImage: "tray.full")
                    }
                    .disabled(store.importedElements.isEmpty)
                    Divider()
                    Button {
                        Task { await store.refreshAllTransponders() }
                    } label: {
                        Label("Cache all transponders (SatNOGS)", systemImage: "square.and.arrow.down.on.square")
                    }
                    .disabled(store.isRefreshingTransponders)
                } label: {
                    Label("Add", systemImage: "plus")
                }

                Button {
                    Task { await store.refreshGP() }
                } label: {
                    if store.isRefreshingGP {
                        ProgressView()
                    } else {
                        Label("Update GP", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .disabled(store.isRefreshingGP)
            }
            .padding()

            if let age = store.catalogAgeDays {
                // One line when it fits; otherwise the catalog stats and the status
                // message each get their own line, so the strip wraps between items
                // rather than inside "0.53 days old" or the status text.
                let stats = Text(String(format: NSLocalizedString("%lld objects · freshest elements %.2f days old", comment: "Satellite catalog age"), Int64(store.satellites.count), age))
                ViewThatFits(in: .horizontal) {
                    HStack {
                        stats.lineLimit(1)
                        Spacer()
                        Text(store.statusMessage).lineLimit(1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        stats.lineLimit(1).minimumScaleFactor(0.8)
                        if !store.statusMessage.isEmpty {
                            Text(store.statusMessage)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
                .foregroundStyle(age > 14 ? ODTheme.warning : ODTheme.muted)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }

            Picker("Mode", selection: $mode) {
                ForEach(SatMode.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.bottom, 6)

            modeContent
                .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name, NORAD, or designator")
                .task(id: visibleScanKey) { if mode == .visible { await scanVisible() } }
                // `.task(id:)` does not reliably re-fire when `mode` (local Picker
                // state) changes, so scan explicitly when switching to "What's up".
                .onChange(of: mode) { _, _ in if mode == .visible { Task { await scanVisible() } } }
                .task(id: store.satellites.count) { await loadHeardMarks() }
        }
        .sheet(item: $noteEditorSatellite) { satellite in
            SatelliteNoteEditor(satellite: satellite)
                .environmentObject(store)
        }
        .sheet(isPresented: $showingImportedElements) {
            ImportedElementsSheet()
                .environmentObject(store)
        }
        .sheet(isPresented: $showingOnlineSearch) {
            CelesTrakSearchSheet()
                .environmentObject(store)
        }
        .sheet(isPresented: $showingManualEditor) {
            ManualSatelliteEditor(record: manualEditorRecord)
                .environmentObject(store)
        }
        .sheet(isPresented: $showingTransponderManager) {
            if let sat = store.selectedSatellite {
                ManualTransponderManager(satellite: sat)
                    .environmentObject(store)
            }
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.plainText, .text, .json, .xml, .commaSeparatedText, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let text = try String(contentsOf: url, encoding: .utf8)
                    store.importTLEText(text)
                } catch {
                    store.lastError = String(localized: "Could not read the elements file: \(error.localizedDescription)")
                }
            case .failure(let error):
                store.lastError = error.localizedDescription
            }
        }
    }

    @ViewBuilder private var modeContent: some View {
        switch mode {
        case .catalog:
            List(filteredSatellites) { catalogRow($0) }
                .listStyle(.plain)
        case .visible:
            List {
                Section {
                    ForEach(filteredVisible) { visibleRow($0) }
                    if filteredVisible.isEmpty && !visibleScanning {
                        Text("No catalog satellites are above the horizon right now.")
                            .foregroundStyle(ODTheme.muted)
                    }
                } header: {
                    if visibleScanning {
                        Label("Scanning \(store.satellites.count) objects…", systemImage: "clock")
                    } else {
                        Text(String(format: NSLocalizedString("%lld above horizon%@", comment: "Visible satellite count"),
                                    Int64(visibleNow.count),
                                    visibleScannedAt.map { " · \(ODFormat.utcShort.string(from: $0))" } ?? ""))
                    }
                }
            }
            .listStyle(.plain)
        case .byType:
            List {
                ForEach(typeGroups, id: \.name) { group in
                    Section("\(group.name) (\(group.satellites.count))") {
                        ForEach(group.satellites) { catalogRow($0) }
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder private func catalogRow(_ satellite: SatelliteRecord) -> some View {
        Button {
            store.select(satellite.id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: store.selectedSatellite?.id == satellite.id ? "scope" : "satellite")
                    .foregroundStyle(store.selectedSatellite?.id == satellite.id ? ODTheme.accent : ODTheme.muted)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(satellite.name)
                            .foregroundStyle(.primary)
                        if satellite.isManual {
                            Text("MANUAL")
                                .font(.caption2.bold())
                                .foregroundStyle(ODTheme.warning)
                        }
                        heardMark(satellite.id)
                        SatelliteNoticeBadge(notices: store.notices(for: satellite.id))
                    }
                    catalogMetadata(satellite)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(ODTheme.muted)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    Text(String(format: "%.1f°", satellite.inclinationDeg))
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
                    Text(ODFormat.units(String(format: "%.0f–%.0f km", satellite.perigeeKm, satellite.apogeeKm)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(ODTheme.muted)
                        .lineLimit(1)
                }
                .fixedSize()

                Button {
                    store.toggleFavorite(satellite.id)
                } label: {
                    Image(systemName: store.preferences.favorites.contains(satellite.id) ? "star.fill" : "star")
                        .foregroundStyle(store.preferences.favorites.contains(satellite.id) ? ODTheme.warning : ODTheme.muted)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(store.preferences.favorites.contains(satellite.id) ? "Remove favorite" : "Add favorite")
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if satellite.isManual {
                Button {
                    manualEditorRecord = satellite
                    showingManualEditor = true
                } label: {
                    Label("Edit Manual Satellite", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    store.deleteManualSatellite(satellite.id)
                } label: {
                    Label("Delete Manual Satellite", systemImage: "trash")
                }
            }
            // A short label: the context menu is narrow, and "Manual Transponders"
            // hyphenated there.
            Button {
                store.select(satellite.id)
                showingTransponderManager = true
            } label: {
                Label("Transponders", systemImage: "antenna.radiowaves.left.and.right")
            }
            Button {
                noteEditorSatellite = satellite
            } label: {
                Label(store.userNote(for: satellite.id) == nil ? "Add Note" : "Edit Note", systemImage: "square.and.pencil")
            }
        }
    }

    /// NORAD, designator and period as unbreakable tokens: one line when they fit,
    /// otherwise the period drops to a second line instead of a token splitting
    /// ("NORAD / 7530").
    private func catalogMetadata(_ satellite: SatelliteRecord) -> some View {
        let norad = Text(verbatim: "NORAD \(satellite.id)").lineLimit(1).fixedSize()
        let designator = Text(verbatim: satellite.internationalDesignator).lineLimit(1).fixedSize()
        let period = Text(String(format: String(localized: "%.1f min"), satellite.periodMinutes)).lineLimit(1).fixedSize()
        let hasDesignator = !satellite.internationalDesignator.isEmpty
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                norad
                if hasDesignator { designator }
                period
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    norad
                    if hasDesignator { designator }
                }
                period
            }
            VStack(alignment: .leading, spacing: 1) {
                norad
                if hasDesignator { designator }
                period
            }
        }
    }

    @ViewBuilder private func visibleRow(_ entry: VisibleSat) -> some View {
        Button {
            store.select(entry.satellite.id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: store.selectedSatellite?.id == entry.satellite.id ? "scope" : "satellite")
                    .foregroundStyle(store.selectedSatellite?.id == entry.satellite.id ? ODTheme.accent : ODTheme.good)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(entry.satellite.name).foregroundStyle(.primary)
                        heardMark(entry.satellite.id)
                        SatelliteNoticeBadge(notices: store.notices(for: entry.satellite.id))
                    }
                    Text(verbatim: "NORAD \(entry.satellite.id)")
                        .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.muted)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text("el \(ODFormat.angle(entry.elevation))")
                        .font(.caption.monospacedDigit()).foregroundStyle(ODTheme.good)
                    Text("az \(ODFormat.angle(entry.azimuth, decimals: 0)) \(ODFormat.compass(entry.azimuth))")
                        .font(.caption2.monospacedDigit()).foregroundStyle(ODTheme.muted)
                }
                Button {
                    store.toggleFavorite(entry.satellite.id)
                } label: {
                    Image(systemName: store.preferences.favorites.contains(entry.satellite.id) ? "star.fill" : "star")
                        .foregroundStyle(store.preferences.favorites.contains(entry.satellite.id) ? ODTheme.warning : ODTheme.muted)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(store.preferences.favorites.contains(entry.satellite.id) ? "Remove favorite" : "Add favorite")
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Small green dot + age when the AMSAT status board has a "Heard" report.
    @ViewBuilder private func heardMark(_ norad: UInt) -> some View {
        if let heard = heardByNorad[norad] {
            HStack(spacing: 3) {
                Circle().fill(ODTheme.good).frame(width: 6, height: 6)
                Text(AmsatStatusService.ageText(heard))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(ODTheme.good)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Heard on AMSAT status \(AmsatStatusService.ageText(heard))")
        }
    }

    /// Map the cached AMSAT heard list (refreshed at most every 10 min) onto the
    /// catalog. Name matching runs off the main actor — the catalog can be large.
    @MainActor
    private func loadHeardMarks() async {
        let heard = await AmsatStatusService.recentlyHeard()
        guard !heard.isEmpty else { heardByNorad = [:]; return }
        let catalog = store.satellites.map { ($0.id, $0.name) }
        heardByNorad = await Task.detached(priority: .utility) { () -> [UInt: Date] in
            let names = catalog.map(\.1)
            var out: [UInt: Date] = [:]
            for (apiName, date) in heard {
                guard let i = SatelliteNameMatch.matchIndex(apiName: apiName, in: names) else { continue }
                let id = catalog[i].0
                if date > out[id] ?? .distantPast { out[id] = date }
            }
            return out
        }.value
    }

    private var filteredVisible: [VisibleSat] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return visibleNow }
        return visibleNow.filter {
            $0.satellite.name.lowercased().contains(needle) || String($0.satellite.id).contains(needle)
        }
    }

    private var typeGroups: [(name: String, satellites: [SatelliteRecord])] {
        let grouped = Dictionary(grouping: filteredSatellites) { $0.transponders.first?.kind ?? "No transponder" }
        return grouped
            .map { (name: $0.key, satellites: $0.value) }
            .sorted { $0.satellites.count > $1.satellites.count }
    }

    private var visibleScanKey: String {
        let o = store.preferences.observer
        return "\(mode.rawValue)-\(o.latitude)-\(o.longitude)-\(store.satellites.count)"
    }

    @MainActor
    private func scanVisible() async {
        let satellites = store.satellites
        let observer = store.preferences.observer
        guard !satellites.isEmpty else { visibleNow = []; return }
        visibleScanning = true
        let now = Date()
        let result = await Task.detached(priority: .userInitiated) { () -> [VisibleSat] in
            var output: [VisibleSat] = []
            for satellite in satellites {
                if let look = try? OrbitPredictor.look(satellite, observer: observer, at: now), look.elevation >= 0 {
                    output.append(VisibleSat(satellite: satellite, elevation: look.elevation, azimuth: look.azimuth))
                }
            }
            return output.sorted { $0.elevation > $1.elevation }
        }.value
        if Task.isCancelled { return }
        visibleScanning = false
        visibleScannedAt = now
        visibleNow = result
    }

    private var filteredSatellites: [SatelliteRecord] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.satellites.filter { satellite in
            if favoritesOnly && !store.preferences.favorites.contains(satellite.id) {
                return false
            }
            guard !needle.isEmpty else { return true }
            return satellite.name.lowercased().contains(needle)
                || String(satellite.id).contains(needle)
                || satellite.internationalDesignator.lowercased().contains(needle)
        }
    }
}

/// Searches CelesTrak's live catalog by name or NORAD ID and adds results to the
/// user's satellites (they then stay on the normal GP refresh path).
struct CelesTrakSearchSheet: View {
    @EnvironmentObject private var store: OrbitStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [SatelliteRecord] = []
    @State private var isSearching = false
    @State private var message: String?
    @State private var addedIDs: Set<UInt> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Search CelesTrak's live catalog by satellite name or NORAD ID, then add a result to your satellites. Added objects are refreshed on the normal GP-update path.")
                        .font(.caption)
                        .foregroundStyle(ODTheme.muted)
                }
                if isSearching {
                    HStack { Spacer(); ProgressView(); Spacer() }
                }
                if let message {
                    Text(message).foregroundStyle(ODTheme.warning)
                }
                if !results.isEmpty {
                    Section("\(results.count) result(s)") {
                        ForEach(results) { record in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.name)
                                    Text(verbatim: "NORAD \(record.id)\(record.internationalDesignator.isEmpty ? "" : " · \(record.internationalDesignator)")")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(ODTheme.muted)
                                }
                                Spacer()
                                if store.satellites.contains(where: { $0.id == record.id }) || addedIDs.contains(record.id) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(ODTheme.good)
                                } else {
                                    Button("Add") { add(record) }
                                        .buttonStyle(.borderedProminent)
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Name or NORAD ID")
            .onSubmit(of: .search) { Task { await runSearch() } }
            .navigationTitle("Search CelesTrak")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    @MainActor
    private func runSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearching = true
        message = nil
        results = []
        defer { isSearching = false }
        do {
            let found = try await ActivationService.searchCelesTrak(trimmed)
            results = found
            if found.isEmpty { message = String(localized: "No matching objects found in CelesTrak.") }
        } catch {
            message = error.localizedDescription
        }
    }

    private func add(_ record: SatelliteRecord) {
        store.addExtraSatellite(record, transponders: record.transponders)
        addedIDs.insert(record.id)
        Task { await store.loadTransponders(for: record.id) }
    }
}

/// Lists the persisted imported element sets (provenance "Imported" with their
/// epoch). Swipe to remove one; the downloaded elements then take over.
private struct ImportedElementsSheet: View {
    @EnvironmentObject private var store: OrbitStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Imported elements are kept across launches and GP updates. Each one is used only while its epoch is newer than the downloaded elements for that satellite; once the feed catches up it is removed automatically. Imports for a manual satellite update that satellite instead.")
                        .font(.caption)
                        .foregroundStyle(ODTheme.muted)
                }
                Section {
                    ForEach(store.importedElements) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                            Text("Imported · NORAD \(entry.norad) · epoch \(ODFormat.utcStamp(entry.epoch))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(ODTheme.muted)
                        }
                    }
                    .onDelete { offsets in
                        let ids = Set(offsets.map { store.importedElements[$0].norad })
                        store.removeImportedElements(ids)
                    }
                    if store.importedElements.isEmpty {
                        Text("No imported elements.").foregroundStyle(ODTheme.muted)
                    }
                }
            }
            .navigationTitle("Imported Elements")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

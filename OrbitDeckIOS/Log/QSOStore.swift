import Foundation
import Combine

// ===========================================================================
//  QSOStore.swift — the QSO log + recordings/SSTV index + uploads
//
//  A @MainActor ObservableObject holding the log (JSON file), the recording and
//  SSTV image indexes, and the logging configuration (own UserDefaults key).
//  Orchestrates LoTW and Cloudlog uploads, marking each QSO's upload flags on
//  success. Secrets stay in the Keychain (OrbitSecretStore).
// ===========================================================================

/// A callsign (and the mode it was heard in) for the Home quick-log card to pick up.
struct QuickLogPrefill: Equatable, Identifiable {
    let id = UUID()
    let call: String
    let mode: String
}

@MainActor
final class QSOStore: ObservableObject {
    @Published var qsos: [QSORecord] = [] { didSet { workedIndexCache = nil } }
    @Published var recordings: [RecordingEntry] = []
    @Published var sstvImages: [SSTVImageEntry] = []
    @Published var ft4Traffic: [FT4TrafficEntry] = []
    @Published var config = LoggingConfig()
    /// One-shot hand-off to the Home quick-log card (a callsign tapped in a decoder's
    /// transcript). The card takes it and clears it. Not persisted.
    @Published var quickLogPrefill: QuickLogPrefill?
    /// The last failed write of a persisted file, shown as a banner on the Log screen
    /// until dismissed or until that file saves successfully again.
    @Published var lastSaveError: String?
    /// Files found unreadable at launch and set aside (or, if that failed, left alone
    /// and never overwritten), shown as banners on the Log screen.
    @Published var preservedFiles: [PreservedFile] = []

    struct PreservedFile: Identifiable, Equatable {
        let id = UUID()
        let name: String             // e.g. "QSOLog.json"
        let preservedAt: URL?        // nil: it couldn't be moved, so writes to it are blocked
        let message: String
    }
    private var lastSaveErrorFile: String?
    /// Files whose unreadable contents couldn't be set aside: never written this session.
    private var unwritable: Set<String> = []

    /// Cap on the persisted FT4 activity log (oldest lines drop off).
    private static let ft4TrafficCap = 4000

    private static let configKey = "orbitdeck.loggingConfig"

    // MARK: Lifecycle

    func attach() {
        if let data = UserDefaults.standard.data(forKey: Self.configKey),
           let saved = try? JSONDecoder().decode(LoggingConfig.self, from: data) {
            config = saved
        }
        // Keep the credential flag honest with what's actually on disk.
        config.hasLoTWCredential = LoTW.hasCredential()
        // A station location set up before the entity picker existed may have a US state
        // but no DXCC; it was always meant as the USA, so store that (the picker showed it
        // as the USA, and the LoTW upload needs the entity, not just the display).
        if config.station.dxcc.trimmingCharacters(in: .whitespaces).isEmpty,
           !config.station.usState.trimmingCharacters(in: .whitespaces).isEmpty {
            config.station.dxcc = "291"
            persistConfig()
        }
        qsos = loadPersisted([QSORecord].self, "QSOLog.json") ?? []
        recordings = loadPersisted([RecordingEntry].self, "Recordings.json") ?? []
        sstvImages = loadPersisted([SSTVImageEntry].self, "SSTVImages.json") ?? []
        ft4Traffic = loadPersisted([FT4TrafficEntry].self, "FT4Traffic.json") ?? []
        backfillDXCCOnce()
    }

    func persistConfig() {
        guard !FactoryResetService.didReset else { return }
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Self.configKey)
        }
    }

    /// Put `call` in the Home quick-log card's Call field, logged as `mode`.
    func prefillQuickLog(call: String, mode: String) {
        quickLogPrefill = QuickLogPrefill(call: call.uppercased(), mode: mode)
    }

    // MARK: QSOs

    // Every logging path (Home card, editor, FT4 and packet auto-log) goes through
    // add/update, so the DXCC fill and QRZ name lookup live here (ADIF import fills
    // DXCC itself and deliberately skips QRZ, which would flood it for a big file).
    /// Add a new QSO. Its empty own award references take the per-log defaults (Log
    /// settings) unless `applyDefaultRefs` is false — the editor applies them itself when
    /// it opens, so a reference the operator cleared there stays cleared.
    func add(_ q: QSORecord, applyDefaultRefs: Bool = true) {
        var q = q
        if applyDefaultRefs { config.applyDefaultRefs(to: &q) }
        Self.fillDXCC(&q)
        qsos.insert(q, at: 0); saveQSOs()
        requestName(for: q)
    }
    /// Replace a QSO. Unless `keepUploadFlags` (the editor's flag toggles were set by
    /// hand), changing a field an upload carries clears that service's uploaded flag so
    /// the corrected QSO is sent again.
    func update(_ q: QSORecord, keepUploadFlags: Bool = false) {
        var q = q
        Self.fillDXCC(&q)
        guard let i = qsos.firstIndex(where: { $0.id == q.id }) else { return }
        replace(at: i, with: q, keepUploadFlags: keepUploadFlags)
        requestName(for: q)
    }
    /// The one place a stored QSO is replaced (editor and QRZ fill alike), so a changed
    /// upload field always clears the matching uploaded flag.
    private func replace(at i: Int, with q: QSORecord, keepUploadFlags: Bool) {
        var q = q
        if !keepUploadFlags { q.uploaded.subtract(q.uploadFlagsInvalidated(from: qsos[i])) }
        qsos[i] = q; saveQSOs()
    }
    func delete(_ q: QSORecord) { qsos.removeAll { $0.id == q.id }; saveQSOs() }
    func delete(at offsets: IndexSet) { qsos.remove(atOffsets: offsets); saveQSOs() }
    func delete(ids: Set<UUID>) { qsos.removeAll { ids.contains($0.id) }; saveQSOs() }

    /// Clear an upload flag on the given QSOs (all when nil) so the next upload re-sends them.
    func clearUploaded(_ flag: UploadFlags, ids: Set<UUID>? = nil) {
        for i in qsos.indices where ids?.contains(qsos[i].id) ?? true { qsos[i].uploaded.remove(flag) }
        saveQSOs()
    }

    // Stubs (voice-memo QSOs without a call yet) are never uploaded.
    func countUnuploaded(_ flag: UploadFlags) -> Int { qsos.filter { !$0.isStub && !$0.uploaded.contains(flag) }.count }

    private func saveQSOs() { save(qsos, "QSOLog.json") }

    // MARK: Worked-before index

    /// Calls and grids already in the log, built once per change of `qsos` (dropped by its
    /// didSet, rebuilt on the next read) so decode lists look calls up in a set instead of
    /// scanning the log per row. Lazy: a big ADIF import mutates `qsos` many times.
    private var workedIndexCache: WorkedIndex?
    var workedIndex: WorkedIndex {
        if let cached = workedIndexCache { return cached }
        let index = WorkedIndex(qsos)
        workedIndexCache = index
        return index
    }

    // MARK: Media indexes (populated by Phase 4 / 5b)

    func addRecording(_ r: RecordingEntry) { recordings.insert(r, at: 0); save(recordings, "Recordings.json") }

    /// Register a finished voice memo and log the QSO stub that goes with it (the stub
    /// carries the memo's filename; the operator completes the contact later).
    func addVoiceMemo(_ r: RecordingEntry, stub: QSORecord) {
        addRecording(r)
        var q = stub
        q.memoFile = r.filename
        if q.notes.isEmpty { q.notes = "Voice memo" }
        add(q)
    }
    func deleteRecording(_ r: RecordingEntry) {
        recordings.removeAll { $0.id == r.id }
        let url = Self.recordingsDir.appendingPathComponent(r.filename)
        try? FileManager.default.removeItem(at: url)
        // The Audio Explorer's cached waveform and markers sidecar go with the clip.
        for companion in AudioEnvelopeCache.companionURLs(for: url) { try? FileManager.default.removeItem(at: companion) }
        save(recordings, "Recordings.json")
    }
    /// Append a batch of FT4 activity lines (once per slot) and persist, oldest-first
    /// with a cap. Batched so we write the JSON at most once per 7.5 s slot.
    func addFT4Traffic(_ entries: [FT4TrafficEntry]) {
        guard !entries.isEmpty else { return }
        ft4Traffic.append(contentsOf: entries)
        if ft4Traffic.count > Self.ft4TrafficCap { ft4Traffic.removeFirst(ft4Traffic.count - Self.ft4TrafficCap) }
        scheduleFT4TrafficSave()
    }
    func clearFT4Traffic() {
        ft4Traffic.removeAll()
        ft4TrafficSavePending = true
        flushFT4Traffic()
    }

    // FT4 activity persistence is coalesced and written off the main thread: encoding up to
    // `ft4TrafficCap` lines on every slot (two or three batches per slot with TX and
    // subtraction) stalled the UI for tens of milliseconds each time.
    private var ft4TrafficSavePending = false
    /// Serial, so background writes land in the order they were queued.
    private nonisolated static let ioQueue = DispatchQueue(label: "org.orbitdeck.qsostore.io", qos: .utility)

    private func scheduleFT4TrafficSave() {
        guard !ft4TrafficSavePending else { return }
        ft4TrafficSavePending = true
        PacketEngine.mainAfter(3) { [weak self] in self?.flushFT4Traffic() }
    }

    /// Write any pending FT4 activity now (encoded and written in the background).
    func flushFT4Traffic() {
        guard ft4TrafficSavePending else { return }
        ft4TrafficSavePending = false
        guard !FactoryResetService.didReset else { return }
        let name = "FT4Traffic.json"
        guard !unwritable.contains(name) else { return }     // its banner already says so
        Self.writeInBackground(ft4Traffic, to: Self.appSupport.appendingPathComponent(name)) { [weak self] error in
            Task { @MainActor in
                if let error { self?.saveFailed(name, error) } else { self?.saveSucceeded(name) }
            }
        }
    }

    /// Encode and write atomically on the I/O queue; `done` gets nil on success or the
    /// error text (not called when a factory reset made the write moot).
    private nonisolated static func writeInBackground<T: Encodable & Sendable>(
        _ value: T, to url: URL, done: @escaping @Sendable (String?) -> Void) {
        ioQueue.async {
            let data: Data
            do { data = try JSONEncoder().encode(value) } catch { done(error.localizedDescription); return }
            // A factory reset may have run while this was encoding: don't write erased data back.
            let reset = DispatchQueue.main.sync { MainActor.assumeIsolated { FactoryResetService.didReset } }
            guard !reset else { return }
            do { try data.write(to: url, options: .atomic); done(nil) } catch { done(error.localizedDescription) }
        }
    }

    func addSSTVImage(_ s: SSTVImageEntry) { sstvImages.insert(s, at: 0); save(sstvImages, "SSTVImages.json") }
    func deleteSSTVImage(_ s: SSTVImageEntry) {
        sstvImages.removeAll { $0.id == s.id }
        try? FileManager.default.removeItem(at: Self.sstvDir.appendingPathComponent(s.filename))
        // Remove the captured re-decode audio unless another image still references it
        // (multiple images from one listening session share the recording).
        if let audio = s.audioFile, !sstvImages.contains(where: { $0.audioFile == audio }) {
            try? FileManager.default.removeItem(at: Self.sstvDir.appendingPathComponent(audio))
        }
        save(sstvImages, "SSTVImages.json")
    }

    // MARK: ADIF import/export

    // Memo stubs without a call would be invalid ADIF records; they stay on device.
    func adifExport() -> String { ADIF.export(qsos.filter { !$0.isStub }) }

    /// Outcome of an ADIF import: records added as new QSOs, existing QSOs updated
    /// (LoTW confirmation or empty fields filled) and records that matched an existing
    /// QSO with nothing new to add.
    struct ImportResult: Equatable {
        var added = 0
        var updated = 0
        var unchanged = 0
    }

    /// Import an ADIF file. A record that matches a QSO already in the log (same base
    /// call, same satellite, same mode family, within ±2 min) is merged instead of
    /// inserted — so importing a LoTW confirmations download marks the logged QSOs
    /// confirmed rather than duplicating them. Unmatched records are added.
    @discardableResult
    func adifImport(_ text: String) -> ImportResult {
        var parsed = ADIF.parse(text)
        var result = ImportResult()
        guard !parsed.isEmpty else { return result }
        for i in parsed.indices { Self.fillDXCC(&parsed[i]) }

        // Index the existing log by base call so matching stays linear-ish for big files.
        var byCall: [String: [Int]] = [:]
        for (i, q) in qsos.enumerated() where !q.isStub {
            byCall[DXCCLookup.baseCall(q.call), default: []].append(i)
        }
        var added: [QSORecord] = []
        for record in parsed {
            let call = DXCCLookup.baseCall(record.call)
            let match = call.isEmpty ? nil : (byCall[call] ?? [])
                .filter { Self.importMatches(qsos[$0], record) }
                .min { abs(qsos[$0].utc.timeIntervalSince(record.utc)) < abs(qsos[$1].utc.timeIntervalSince(record.utc)) }
            guard let i = match else { added.append(record); continue }
            if Self.merge(record, into: &qsos[i]) { result.updated += 1 } else { result.unchanged += 1 }
        }
        result.added = added.count
        if !added.isEmpty { qsos.insert(contentsOf: added, at: 0) }
        if result.added > 0 || result.updated > 0 { saveQSOs() }
        return result
    }

    /// Whether an imported record is the same contact as a logged QSO (base call is
    /// compared by the caller).
    private static func importMatches(_ q: QSORecord, _ r: QSORecord) -> Bool {
        abs(q.utc.timeIntervalSince(r.utc)) <= 120
            && normalizedSat(q.sat) == normalizedSat(r.sat)
            && modeFamily(q.mode) == modeFamily(r.mode)
    }

    /// Satellite name in LoTW's naming (so "FOX-1B (AO-91)" matches "AO-91"), without
    /// case, spaces or hyphens.
    nonisolated static func normalizedSat(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        return LoTWSatName.resolve(trimmed).uppercased().filter { $0.isLetter || $0.isNumber }
    }

    /// LoTW's mode groups: phone, CW and data (everything else).
    private static func modeFamily(_ mode: String) -> String {
        let m = mode.uppercased()
        if m == "CW" { return "CW" }
        if ["SSB", "USB", "LSB", "FM", "FM-N", "FMN", "AM", "DV", "PHONE", "C4FM", "DSTAR"].contains(m) { return "PHONE" }
        return "DATA"
    }

    /// Merge an imported record into a matching QSO: take the LoTW confirmation and
    /// fill fields the log doesn't have yet. Never overwrites what the operator logged
    /// and keeps the upload flags. Returns whether anything changed.
    private static func merge(_ r: QSORecord, into q: inout QSORecord) -> Bool {
        let before = q
        if r.lotwConfirmed { q.lotwConfirmed = true }
        if q.state.isEmpty { q.state = r.state }
        if q.grid.isEmpty { q.grid = r.grid }
        if q.name.isEmpty { q.name = r.name }
        if q.satMode.isEmpty { q.satMode = r.satMode }
        if q.myPotaRef.isEmpty { q.myPotaRef = r.myPotaRef }
        if q.mySotaRef.isEmpty { q.mySotaRef = r.mySotaRef }
        if q.myWwffRef.isEmpty { q.myWwffRef = r.myWwffRef }
        if q.potaRef.isEmpty { q.potaRef = r.potaRef }
        if q.sotaRef.isEmpty { q.sotaRef = r.sotaRef }
        if q.wwffRef.isEmpty { q.wwffRef = r.wwffRef }
        if q.dxcc == nil, let dxcc = r.dxcc {
            q.dxcc = dxcc
            if q.country.isEmpty { q.country = r.country }
        }
        return q != before
    }

    // MARK: DXCC entity

    /// Resolve the worked station's DXCC entity from its callsign when not yet set
    /// (an ADIF import or the editor may already have supplied one).
    static func fillDXCC(_ q: inout QSORecord) {
        guard q.dxcc == nil, let match = DXCCLookup.entity(for: q.call) else { return }
        q.dxcc = match.code
        if q.country.isEmpty { q.country = match.name }
    }

    private static let dxccBackfillKey = "orbitdeck.qsoDXCCBackfill.v1"

    /// One-time pass giving QSOs logged before the DXCC field existed an entity.
    private func backfillDXCCOnce() {
        guard !UserDefaults.standard.bool(forKey: Self.dxccBackfillKey) else { return }
        var changed = false
        for i in qsos.indices where qsos[i].dxcc == nil {
            Self.fillDXCC(&qsos[i])
            changed = changed || qsos[i].dxcc != nil
        }
        if changed { saveQSOs() }
        UserDefaults.standard.set(true, forKey: Self.dxccBackfillKey)
    }

    // MARK: QRZ name / state lookup

    // Fills an empty `name` (and, for US contacts, an empty `state`) from QRZ XML in the
    // background: one request at a time, at most one per second, results cached in
    // memory for the session (including "nothing"), and a back-off after login/network
    // failures. Logging never waits.
    private struct QRZFill { var name = ""; var state = "" }
    private let qrz = QRZService()
    private var nameCache: [String: QRZFill] = [:]    // base call → QRZ name/state
    private var nameQueue: [UUID] = []
    private var nameWorker: Task<Void, Never>?
    private var lastQRZRequest: Date?
    private var qrzBackoffUntil: Date?

    /// QRZ XML username (Settings, stored in the main preferences blob) and the
    /// Keychain password, or nil when either is missing.
    func qrzCredentials() -> (username: String, password: String)? {
        struct Prefs: Decodable { var qrzUsername: String? }
        guard let data = UserDefaults.standard.data(forKey: "OrbitDeckIOS.preferences.v1"),
              let user = (try? JSONDecoder().decode(Prefs.self, from: data))?.qrzUsername?
                .trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty else { return nil }
        let password = OrbitSecretStore.get(.qrzPassword)
        return password.isEmpty ? nil : (user, password)
    }

    /// DXCC entities whose STATE is a US state (WAS): USA, Alaska, Hawaii.
    nonisolated static let usEntities: Set<Int> = [291, 6, 110]

    /// Whether QRZ could still add something to this QSO.
    private func needsLookup(_ q: QSORecord) -> Bool {
        q.name.isEmpty || (q.state.isEmpty && Self.usEntities.contains(q.dxcc ?? -1))
    }

    private func requestName(for q: QSORecord) {
        guard config.qrzNameLookup, needsLookup(q) else { return }
        let call = DXCCLookup.baseCall(q.call)
        guard call.count >= 3 else { return }
        if let cached = nameCache[call] { applyLookup(cached, to: q.id, call: call); return }
        if let until = qrzBackoffUntil, until > Date() { return }
        guard qrzCredentials() != nil else { return }
        if !nameQueue.contains(q.id) { nameQueue.append(q.id) }
        if nameWorker == nil { nameWorker = Task { await drainNameQueue() } }
    }

    /// Queue every US contact without a state for a QRZ lookup (for WAS). Returns how
    /// many were queued; they fill in at one lookup per second.
    @discardableResult
    func fillMissingStatesFromQRZ() -> Int {
        guard config.qrzNameLookup, qrzCredentials() != nil else { return 0 }
        qrzBackoffUntil = nil
        let pending = qsos.filter { !$0.isStub && $0.state.isEmpty && Self.usEntities.contains($0.dxcc ?? -1) }
        for q in pending { requestName(for: q) }
        return pending.count
    }

    private func drainNameQueue() async {
        defer { nameWorker = nil }
        while !nameQueue.isEmpty {
            let id = nameQueue.removeFirst()
            guard let q = qsos.first(where: { $0.id == id }), needsLookup(q), config.qrzNameLookup else { continue }
            let call = DXCCLookup.baseCall(q.call)
            if let cached = nameCache[call] { applyLookup(cached, to: id, call: call); continue }
            guard let creds = qrzCredentials() else { nameQueue.removeAll(); return }
            if let last = lastQRZRequest {
                let wait = 1.0 - Date().timeIntervalSince(last)
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            }
            lastQRZRequest = Date()
            do {
                let info = try await qrz.operatorInfo(username: creds.username, password: creds.password, callsign: call)
                let fill = QRZFill(name: info.name, state: info.state)
                nameCache[call] = fill
                applyLookup(fill, to: id, call: call)
            } catch let error as NSError where error.domain == "QRZ" && error.code == 2 {
                nameCache[call] = QRZFill()              // not on QRZ: don't ask again this session
            } catch {
                // Bad credentials or no network: stop and wait before trying again.
                let ns = error as NSError
                let credentialProblem = ns.domain == "QRZ" && ns.code == 1
                qrzBackoffUntil = Date().addingTimeInterval(credentialProblem ? 600 : 60)
                nameQueue.removeAll()
                return
            }
        }
    }

    /// Store a looked-up name / state unless the operator has since typed one or changed
    /// the call. The state is only taken for a US contact and only when it's a real
    /// US state code (QRZ also returns provinces and free text for other countries).
    private func applyLookup(_ fill: QRZFill, to id: UUID, call: String) {
        guard let i = qsos.firstIndex(where: { $0.id == id }), DXCCLookup.baseCall(qsos[i].call) == call else { return }
        var q = qsos[i]
        if !fill.name.isEmpty, q.name.isEmpty { q.name = fill.name }
        if q.state.isEmpty, Self.usEntities.contains(q.dxcc ?? -1), LogAwards.usStateCodes.contains(fill.state) {
            q.state = fill.state
        }
        // Through replace() so a name/state filled after a Cloudlog upload clears that
        // flag and the completed record is sent again.
        if q != qsos[i] { replace(at: i, with: q, keepUploadFlags: false) }
    }

    /// Factory reset: stop the QRZ worker and, unless the log is kept, drop the log and
    /// media indexes from memory so nothing on screen or in flight refers to deleted files.
    func prepareForFactoryReset(keepLog: Bool) {
        nameWorker?.cancel(); nameWorker = nil
        nameQueue.removeAll()
        config = LoggingConfig()
        guard !keepLog else { return }
        qsos = []; recordings = []; sstvImages = []; ft4Traffic = []
    }

    // MARK: Uploads

    /// Sign + upload the not-yet-LoTW'd QSOs (or, with `ids`, exactly those QSOs,
    /// already-uploaded or not — the "re-send" path); mark them on success. Stubs
    /// without a callsign are never sent. Returns a human-readable status.
    func uploadLoTW(ids: Set<UUID>? = nil) async -> String {
        let pending = qsos.filter { q in !q.isStub && (ids.map { $0.contains(q.id) } ?? !q.uploaded.contains(.lotw)) }
        guard !pending.isEmpty else {
            return ids == nil ? String(localized: "Nothing to upload — all QSOs already sent to LoTW.") : String(localized: "No QSOs with a callsign to send.")
        }
        let station = config.station
        do {
            // Sign + gzip off the main actor — RSA signing every QSO on the main
            // thread would freeze the UI for a large log.
            let tq8 = try await Task.detached(priority: .userInitiated) {
                try LoTW.buildTQ8(pending, station: station)
            }.value
            let result = try await LoTW.upload(tq8)
            if result.ok {
                return String(localized: "Uploaded \(pending.count) QSO(s) to LoTW.") + mark(pending, flag: .lotw)
            }
            return String(localized: "LoTW response: \(result.message)")
        } catch {
            return error.localizedDescription
        }
    }

    /// Upload the not-yet-Cloudlog'd QSOs (or exactly `ids`, re-sending); mark them on success.
    func uploadCloudlog(ids: Set<UUID>? = nil) async -> String {
        let pending = qsos.filter { q in !q.isStub && (ids.map { $0.contains(q.id) } ?? !q.uploaded.contains(.cloudlog)) }
        guard !pending.isEmpty else {
            return ids == nil ? String(localized: "Nothing to upload — all QSOs already sent to Cloudlog.") : String(localized: "No QSOs with a callsign to send.")
        }
        let key = OrbitSecretStore.get(.cloudlogKey)
        do {
            let n = try await Cloudlog.upload(pending, config: config.cloudlog, apiKey: key)
            return String(localized: "Uploaded \(n) QSO(s) to Cloudlog.") + mark(pending, flag: .cloudlog)
        } catch {
            return error.localizedDescription
        }
    }

    /// Flag the uploaded QSOs; returns a note for the status message when some were
    /// edited while the upload was in flight and so stay unflagged.
    private func mark(_ sent: [QSORecord], flag: UploadFlags) -> String {
        let marked = Self.markUploaded(&qsos, sent: sent, flag: flag)
        saveQSOs()
        let skipped = sent.count - marked
        return skipped > 0 ? String(localized: " \(skipped) QSO(s) changed during the upload and will be sent again next time.") : ""
    }

    /// Set `flag` on each QSO in `qsos` that was in `sent`, but only where the stored QSO
    /// still has the upload fields that were sent: one edited (or QRZ-filled) during the
    /// upload stays unflagged, so the corrected version goes next time. A deleted QSO is
    /// simply absent. Returns how many were flagged.
    @discardableResult
    nonisolated static func markUploaded(_ qsos: inout [QSORecord], sent: [QSORecord], flag: UploadFlags) -> Int {
        let snapshot = Dictionary(sent.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var marked = 0
        for i in qsos.indices {
            guard let sentVersion = snapshot[qsos[i].id],
                  !qsos[i].uploadFlagsInvalidated(from: sentVersion).contains(flag) else { continue }
            qsos[i].uploaded.insert(flag)
            marked += 1
        }
        return marked
    }

    // MARK: File storage

    static var appSupport: URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return dir
    }
    static var recordingsDir: URL { subdir("Recordings") }
    static var sstvDir: URL { subdir("SSTV") }

    private static func subdir(_ name: String) -> URL {
        let url = appSupport.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    enum LoadResult<T> {
        case missing                              // no file yet (first launch)
        case loaded(T)
        case preserved(URL, reason: String)       // unreadable; moved aside to this URL
        case unmovable(reason: String)            // unreadable and couldn't be moved
    }

    /// Read and decode a persisted file. When it exists but can't be read or decoded it
    /// is moved aside to `<name>.corrupt-<UTC timestamp>.<ext>` in the same directory, so
    /// starting empty can never overwrite (and lose) it.
    nonisolated static func loadOrPreserve<T: Decodable>(_ type: T.Type, at url: URL, now: Date = Date()) -> LoadResult<T> {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return .missing }
        let reason: String
        do {
            let data = try Data(contentsOf: url)
            return .loaded(try JSONDecoder().decode(T.self, from: data))
        } catch let e as DecodingError {
            reason = String(localized: "its contents are damaged (\(Self.describe(e)))")
        } catch {
            reason = String(localized: "it couldn't be opened (\(error.localizedDescription))")
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        var dest = dir.appendingPathComponent("\(stem).corrupt-\(f.string(from: now)).\(ext)")
        var n = 1
        while fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(stem).corrupt-\(f.string(from: now))-\(n).\(ext)"); n += 1
        }
        do {
            try fm.moveItem(at: url, to: dest)
            return .preserved(dest, reason: reason)
        } catch {
            return .unmovable(reason: reason)
        }
    }

    private nonisolated static func describe(_ e: DecodingError) -> String {
        switch e {
        case .dataCorrupted(let c), .keyNotFound(_, let c), .typeMismatch(_, let c), .valueNotFound(_, let c):
            return c.debugDescription
        @unknown default:
            return e.localizedDescription
        }
    }

    private static func displayName(_ file: String) -> String {
        switch file {
        case "QSOLog.json": String(localized: "QSO log")
        case "Recordings.json": String(localized: "recordings list")
        case "SSTVImages.json": String(localized: "SSTV image list")
        case "FT4Traffic.json": String(localized: "FT4 activity log")
        default: file
        }
    }

    private func loadPersisted<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        let what = Self.displayName(name)
        switch Self.loadOrPreserve(type, at: Self.appSupport.appendingPathComponent(name)) {
        case .missing:
            return nil
        case .loaded(let value):
            return value
        case .preserved(let dest, let reason):
            ODLog.shared.log("\(name) unreadable (\(reason)); preserved as \(dest.lastPathComponent)", category: "log")
            preservedFiles.append(PreservedFile(name: name, preservedAt: dest, message:
                String(localized: "Your \(what) couldn't be read because \(reason). It was set aside, not deleted, as \(dest.lastPathComponent) in OrbitDeck's Application Support folder, and a new, empty \(what) was started.")))
            return nil
        case .unmovable(let reason):
            ODLog.shared.log("\(name) unreadable (\(reason)) and couldn't be moved aside; writes blocked", category: "log")
            unwritable.insert(name)
            preservedFiles.append(PreservedFile(name: name, preservedAt: nil, message:
                String(localized: "Your \(what) couldn't be read because \(reason), and it couldn't be set aside. OrbitDeck won't save over it, so changes to the \(what) made now aren't saved. Restart the app to try again.")))
            return nil
        }
    }

    private func save<T: Encodable>(_ value: T, _ name: String) {
        guard !FactoryResetService.didReset else { return }
        guard !unwritable.contains(name) else { return }     // its banner already says so
        let url = Self.appSupport.appendingPathComponent(name)
        do {
            try JSONEncoder().encode(value).write(to: url, options: .atomic)   // atomic: never a half-written file
            saveSucceeded(name)
        } catch {
            saveFailed(name, error.localizedDescription)
        }
    }

    private func saveFailed(_ name: String, _ reason: String) {
        ODLog.shared.log("save \(name) failed: \(reason)", category: "log")
        lastSaveErrorFile = name
        lastSaveError = String(localized: "Couldn't save the \(Self.displayName(name)): \(reason). The latest changes are kept in memory and saved with the next successful write.")
    }

    private func saveSucceeded(_ name: String) {
        guard lastSaveErrorFile == name else { return }
        lastSaveError = nil; lastSaveErrorFile = nil
    }

    func dismissSaveError() { lastSaveError = nil; lastSaveErrorFile = nil }
    func dismissPreservedFile(_ id: UUID) { preservedFiles.removeAll { $0.id == id } }
}

// MARK: - Awards

/// Worked (and, where the log carries LoTW QSL status, confirmed) award totals
/// computed from the log: QSOs, satellites, VUCC grids, WAS states (50 + DC) and
/// DXCC entities, overall and per satellite. Recomputed on demand — it's a pass over
/// an in-memory array. Voice-memo stubs without a call are left out.
///
/// States come only from each QSO's STATE field (editor, ADIF import or QRZ); they
/// are never guessed from a grid, since a grid square can straddle state lines.
struct LogAwards {
    struct Tally {
        var qsos = 0
        var grids: Set<String> = []
        var states: Set<String> = []
        var dxcc: Set<Int> = []
        var confirmedGrids: Set<String> = []
        var confirmedStates: Set<String> = []
        var confirmedDXCC: Set<Int> = []
        var confirmedQSOs = 0
    }

    struct SatelliteTally: Identifiable {
        let name: String
        var tally = Tally()
        var id: String { name }
    }

    var all = Tally()
    var satellites: [SatelliteTally] = []     // most QSOs first
    /// The log has LoTW QSL data (any QSO marked confirmed), so "confirmed" is meaningful.
    var hasConfirmations = false
    /// US contacts with no STATE, which can't count toward WAS until one is set.
    var usWithoutState = 0

    static let wasTotal = 51                  // 50 states + DC
    static let usStateCodes: Set<String> = Set(LoTWSubdivisions.usStates.map(\.code))

    /// VUCC credits the 4-character grid field; anything not shaped like one is skipped.
    static func vuccGrid(_ raw: String) -> String? {
        let g = Array(raw.uppercased().unicodeScalars.prefix(4))
        guard g.count == 4, ("A"..."R").contains(g[0]), ("A"..."R").contains(g[1]),
              ("0"..."9").contains(g[2]), ("0"..."9").contains(g[3]) else { return nil }
        return String(String.UnicodeScalarView(g))
    }

    static func stateName(_ code: String) -> String {
        LoTWSubdivisions.usStates.first { $0.code == code }?.name ?? code
    }

    static func entityName(_ code: Int) -> String {
        DXCCNumericData.nameByCode[code] ?? LoTWSubdivisions.entity(code)?.name.capitalized ?? "DXCC \(code)"
    }

    init(_ qsos: [QSORecord]) {
        var bySat: [String: SatelliteTally] = [:]
        for q in qsos where !q.isStub {
            let sat = q.sat.trimmingCharacters(in: .whitespaces).isEmpty ? "(no satellite)" : q.sat.trimmingCharacters(in: .whitespaces)
            let grids = Set(q.gridList.compactMap(Self.vuccGrid))
            let st = q.state.trimmingCharacters(in: .whitespaces).uppercased()
            // A US state only for a US entity (or an unresolved one), and only a real code.
            let isUS = q.dxcc.map { QSOStore.usEntities.contains($0) } ?? true
            let state: String? = (isUS && Self.usStateCodes.contains(st)) ? st : nil
            if state == nil, st.isEmpty, let d = q.dxcc, QSOStore.usEntities.contains(d) { usWithoutState += 1 }
            let entity: Int? = (q.dxcc ?? 0) > 0 ? q.dxcc : nil
            if q.lotwConfirmed { hasConfirmations = true }

            func add(_ t: inout Tally) {
                t.qsos += 1
                t.grids.formUnion(grids)
                if let state { t.states.insert(state) }
                if let entity { t.dxcc.insert(entity) }
                if q.lotwConfirmed {
                    t.confirmedQSOs += 1
                    t.confirmedGrids.formUnion(grids)
                    if let state { t.confirmedStates.insert(state) }
                    if let entity { t.confirmedDXCC.insert(entity) }
                }
            }
            add(&all)
            let key = sat.uppercased()
            var s = bySat[key] ?? SatelliteTally(name: sat)
            add(&s.tally)
            bySat[key] = s
        }
        satellites = bySat.values.sorted { $0.tally.qsos != $1.tally.qsos ? $0.tally.qsos > $1.tally.qsos : $0.name < $1.name }
    }

    // MARK: Export

    /// CSV: a totals block, then one row per worked grid / state / entity (with the
    /// satellites it was worked on), then the per-satellite tally.
    func csv() -> String {
        func esc(_ s: String) -> String {
            s.contains(where: { ",\"\n".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }
        var out = "Award,Worked,Confirmed\n"
        out += "QSOs,\(all.qsos),\(hasConfirmations ? String(all.confirmedQSOs) : "")\n"
        out += "Satellites,\(satellites.count),\n"
        out += "VUCC grids,\(all.grids.count),\(hasConfirmations ? String(all.confirmedGrids.count) : "")\n"
        out += "WAS states (of \(Self.wasTotal)),\(all.states.count),\(hasConfirmations ? String(all.confirmedStates.count) : "")\n"
        out += "DXCC entities,\(all.dxcc.count),\(hasConfirmations ? String(all.confirmedDXCC.count) : "")\n"
        out += "\nType,Item,Name,Confirmed,Satellites\n"
        func sats(_ has: (Tally) -> Bool) -> String { esc(satellites.filter { has($0.tally) }.map(\.name).joined(separator: "; ")) }
        for g in all.grids.sorted() {
            out += "Grid,\(g),,\(all.confirmedGrids.contains(g) ? "Y" : "N"),\(sats { $0.grids.contains(g) })\n"
        }
        for s in all.states.sorted() {
            out += "State,\(s),\(esc(Self.stateName(s))),\(all.confirmedStates.contains(s) ? "Y" : "N"),\(sats { $0.states.contains(s) })\n"
        }
        for d in all.dxcc.sorted(by: { Self.entityName($0) < Self.entityName($1) }) {
            out += "DXCC,\(d),\(esc(Self.entityName(d))),\(all.confirmedDXCC.contains(d) ? "Y" : "N"),\(sats { $0.dxcc.contains(d) })\n"
        }
        out += "\nSatellite,QSOs,Grids,States,DXCC\n"
        for s in satellites {
            out += "\(esc(s.name)),\(s.tally.qsos),\(s.tally.grids.count),\(s.tally.states.count),\(s.tally.dxcc.count)\n"
        }
        return out
    }
}

// MARK: - Worked before

/// Which calls (and VUCC grids) the log already holds, overall and per satellite, for
/// the FT4 decode list's "new" and "worked before" marks. Built in one pass over the
/// log (see `QSOStore.workedIndex`); lookups are set membership.
///
/// A call is indexed as logged and by its base (the longest `/` part, so `W1AW/P` and
/// `VE3/W1AW` count as W1AW). Satellites are keyed by `QSOStore.normalizedSat`, so
/// "FOX-1B (AO-91)" and "AO-91" are the same bird.
struct WorkedIndex: Equatable, Sendable {
    /// How the FT4 decode list marks stations already in the log.
    enum Scope: String, CaseIterable, Sendable {
        case off, anySatellite = "any", thisSatellite = "sat"
        var label: String {
            switch self {
            case .off: String(localized: "Off")
            case .anySatellite: String(localized: "Any satellite")
            case .thisSatellite: String(localized: "This satellite")
            }
        }
    }

    private(set) var calls: Set<String> = []
    private(set) var grids: Set<String> = []
    private(set) var callsBySatellite: [String: Set<String>] = [:]

    init(_ qsos: [QSORecord] = []) {
        for q in qsos {
            let keys = Self.keys(q.call)
            if !keys.isEmpty {
                calls.formUnion(keys)
                callsBySatellite[QSOStore.normalizedSat(q.sat), default: []].formUnion(keys)
            }
            for g in q.grid.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                let g4 = String(g.prefix(4))
                if FT4Engine.isGrid(g4) { grids.insert(g4) }
            }
        }
    }

    /// The calls worked in `scope` (`satellite` names the current one for `.thisSatellite`).
    func calls(in scope: Scope, satellite: String) -> Set<String> {
        switch scope {
        case .off: return []
        case .anySatellite: return calls
        case .thisSatellite: return callsBySatellite[QSOStore.normalizedSat(satellite)] ?? []
        }
    }

    /// Whether `call` is in `set` (as given or by its base call).
    static func contains(_ set: Set<String>, call: String) -> Bool {
        guard !set.isEmpty else { return false }
        return !keys(call).isDisjoint(with: set)
    }

    /// Whether `call` was worked (any satellite, or on `satellite` when given).
    func isWorked(_ call: String, satellite: String? = nil) -> Bool {
        Self.contains(satellite.map { calls(in: .thisSatellite, satellite: $0) } ?? calls, call: call)
    }

    /// The call as given plus its base call (longest `/` component), uppercased.
    private static func keys(_ raw: String) -> Set<String> {
        let call = raw.trimmingCharacters(in: .whitespaces).uppercased()
        guard !call.isEmpty, call != "<...>" else { return [] }
        var out: Set<String> = [call]
        if call.contains("/"), let base = call.split(separator: "/").max(by: { $0.count < $1.count }) {
            out.insert(String(base))
        }
        return out
    }
}

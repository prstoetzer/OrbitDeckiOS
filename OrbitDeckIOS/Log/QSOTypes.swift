import Foundation

// ===========================================================================
//  QSOTypes.swift — QSO log data model
//
//  Ported from CardSat's PendingQso (src/app.h) with iOS-appropriate types. The
//  log is a flat array of these, persisted as JSON (see QSOStore) — no Core Data.
//  Uploads target LoTW (on-device TQ8 signing) and Cloudlog/Wavelog.
// ===========================================================================

/// Which services a QSO has been uploaded to (bit flags, matching CardSat).
struct UploadFlags: OptionSet, Codable, Sendable, Hashable {
    let rawValue: Int
    static let lotw = UploadFlags(rawValue: 1 << 0)
    static let cloudlog = UploadFlags(rawValue: 1 << 1)
}

/// One logged contact. Frequencies are Hz (uplink/downlink dial). `grid` may hold
/// several space/slash-separated grids for a rover (VUCC).
struct QSORecord: Identifiable, Codable, Sendable, Equatable {
    var id = UUID()
    var utc: Date
    var call = ""
    var sat = ""                 // satellite name (also the LoTW SAT_NAME source)
    var mode = "SSB"
    var dlHz: Int64 = 0          // downlink (RX) frequency
    var ulHz: Int64 = 0          // uplink (TX) frequency
    var myGrid = ""
    var myCall = ""
    var rstSent = ""
    var rstRcvd = ""
    var grid = ""                // worked station grid(s)
    var notes = ""
    var uploaded: UploadFlags = []
    // Added in 0.9.14 (tolerant decoding below keeps older logs loading).
    // Per-leg modes for cross-mode contacts (e.g. FM up / SSB down); nil means
    // "same as `mode`", which stays the primary for ADIF MODE, LoTW and Cloudlog.
    var uplinkMode: String?
    var downlinkMode: String?
    var name = ""                // worked operator's first name / nickname (QRZ fill)
    var dxcc: Int?               // ARRL DXCC entity code; nil = not resolved, 0 = none (/MM)
    var country = ""             // DXCC entity name
    // Added in 1.1 (tolerant decoding below). `state` is the worked station's ADIF
    // STATE (US state for WAS; other entities' primary subdivision as given), from the
    // editor, an ADIF import or QRZ. `memoFile` links a voice memo (a file under
    // Recordings) to a QSO stub logged with it. `lotwConfirmed` is LoTW QSL status as
    // imported from an ADIF (LOTW_QSL_RCVD) — the only confirmation source on device.
    var state = ""
    var memoFile: String?
    var lotwConfirmed = false
    // Added in 1.2 (tolerant decoding below). `satMode` is an explicit ADIF SAT_MODE
    // (from an import or the editor); empty means "derive it from the frequencies" on
    // export (see `ADIF.satMode`). The award references are the operator's own
    // (MY_POTA_REF / MY_SOTA_REF / MY_WWFF_REF) and the worked station's (POTA_REF /
    // SOTA_REF / WWFF_REF); empty means none. A POTA ref may be a comma-separated list.
    var satMode = ""
    var myPotaRef = ""
    var mySotaRef = ""
    var myWwffRef = ""
    var potaRef = ""
    var sotaRef = ""
    var wwffRef = ""

    /// SAT_MODE as exported: the stored one, else derived from the uplink/downlink bands.
    var effectiveSatMode: String {
        let stored = satMode.trimmingCharacters(in: .whitespaces)
        return stored.isEmpty ? ADIF.satMode(ulHz: ulHz, dlHz: dlHz) : stored
    }

    /// Worked-station grids split for VUCC (comma/slash/space separated).
    var gridList: [String] {
        grid.split(whereSeparator: { ",/ ".contains($0) }).map { String($0).uppercased() }
    }

    var effectiveUplinkMode: String { uplinkMode ?? mode }
    var effectiveDownlinkMode: String { downlinkMode ?? mode }

    /// A voice-memo stub the operator hasn't completed yet (no callsign). Stubs are
    /// kept out of uploads and award totals until a call is entered.
    var isStub: Bool { call.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Which upload flags an edit from `old` to this record invalidates, so the QSO is
    /// sent again. LoTW signs only the contact fields (call, time, band/frequency, mode,
    /// satellite); Cloudlog gets the whole ADIF record, so any exported field counts.
    func uploadFlagsInvalidated(from old: QSORecord) -> UploadFlags {
        let lotwChanged = call != old.call || utc != old.utc || mode != old.mode || sat != old.sat
            || ulHz != old.ulHz || dlHz != old.dlHz
        if lotwChanged { return [.lotw, .cloudlog] }
        let adifChanged = rstSent != old.rstSent || rstRcvd != old.rstRcvd || grid != old.grid
            || myGrid != old.myGrid || myCall != old.myCall || name != old.name || dxcc != old.dxcc
            || country != old.country || state != old.state || notes != old.notes
            || uplinkMode != old.uplinkMode || downlinkMode != old.downlinkMode
            || satMode != old.satMode || myPotaRef != old.myPotaRef || mySotaRef != old.mySotaRef
            || myWwffRef != old.myWwffRef || potaRef != old.potaRef || sotaRef != old.sotaRef
            || wwffRef != old.wwffRef
        return adifChanged ? [.cloudlog] : []
    }
}

/// A recorded pass audio clip, listed on the Log screen (Phase 4 populates it).
struct RecordingEntry: Identifiable, Codable, Sendable, Equatable {
    var id = UUID()
    var sat = ""
    var start: Date
    var duration: TimeInterval = 0
    var filename = ""            // file under Application Support/Recordings
    var isMemo: Bool?            // a voice memo rather than pass audio (nil in older saves)
}

/// A decoded SSTV image, listed on the Log screen (Phase 5b populates it).
struct SSTVImageEntry: Identifiable, Codable, Sendable, Equatable {
    var id = UUID()
    var sat = ""
    var date: Date
    var mode = ""
    var filename = ""            // file under Application Support/SSTV
    // The pass audio captured during the live decode, so the image can be re-decoded
    // later with different slant/tuning (a full demod-domain fix, unlike the raster
    // editor). Optional keeps older saved blobs decodable. `audioRate` is the capture
    // rate the file was recorded at.
    var audioFile: String?
    var audioRate: Double?
    // Seconds into the recording where this image's transmission began, so a session
    // that decoded several images re-decodes the right one.
    var audioStartSec: Double?
}

/// One line of FT4 activity (a decode or our own transmission), persisted so the
/// full pass traffic can be reviewed later on the Log screen.
struct FT4TrafficEntry: Identifiable, Codable, Sendable, Equatable {
    var id = UUID()
    var date: Date               // UTC start of the slot
    var sat = ""
    var text = ""
    var snr = 0
    var freqHz = 0
    var sent = false             // true = our transmission
}

/// Station-location fields LoTW needs beyond the per-QSO data (see LoTW.swift).
/// US path: set `usState` (+ optional `usCounty` name). Non-US primary
/// subdivision: set `subdivField` (e.g. "CA_PROVINCE") and `subdiv` (the code).
struct LoTWStation: Codable, Sendable, Equatable {
    var call = ""
    var dxcc = ""
    var grid = ""
    var cqz = ""
    var ituz = ""
    var usState = ""             // US_STATE
    var usCounty = ""            // US_COUNTY — county NAME alone
    var subdivField = ""         // e.g. "CA_PROVINCE"
    var subdiv = ""              // subdivision code/value
    var iota = ""
    // Secondary subdivision other than the US county (today only JA_CITY_GUN_KU).
    var subdiv2Field = ""
    var subdiv2 = ""
}

/// Cloudlog / Wavelog JSON-API target (self-hosted). API key lives in the Keychain.
struct CloudlogConfig: Codable, Sendable, Equatable {
    var url = ""                 // base URL, e.g. https://host/index.php
    var stationProfileId = ""
}

/// Persisted logging settings (own UserDefaults key). Secrets (LoTW .p12
/// passphrase, Cloudlog key) are in the Keychain, never here.
struct LoggingConfig: Codable, Sendable, Equatable {
    var enabled = false
    var myCall = ""
    var defaultRst = "59"           // phone report; CW/data add the tone digit (see rst(for:))
    var station = LoTWStation()
    var cloudlog = CloudlogConfig()
    var hasLoTWCredential = false   // a .p12 has been imported into the app
    var qrzNameLookup = true        // fill empty names from QRZ (only when credentials are set)
    // Added in 1.2. Show the POTA/SOTA/WWFF fields in the QSO editor (off keeps it short),
    // and the operator's own references applied to every new QSO (set once for an
    // activation, cleared afterwards).
    var showAwardRefs = false
    var myPotaRef = ""
    var mySotaRef = ""
    var myWwffRef = ""

    /// Fill a new QSO's empty own-reference fields from the defaults above.
    func applyDefaultRefs(to q: inout QSORecord) {
        func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces).uppercased() }
        if q.myPotaRef.isEmpty { q.myPotaRef = clean(myPotaRef) }
        if q.mySotaRef.isEmpty { q.mySotaRef = clean(mySotaRef) }
        if q.myWwffRef.isEmpty { q.myWwffRef = clean(myWwffRef) }
    }

    /// Default report for a mode: RS (59) for voice, RST (599) for CW and data,
    /// and empty for the WSJT modes, which log a dB report instead.
    func rst(for mode: String) -> String { Self.rst(for: mode, base: defaultRst) }

    static func rst(for mode: String, base: String) -> String {
        let m = mode.uppercased()
        if ["FT4", "FT8", "JS8", "MFSK", "Q65", "MSK144", "JT65", "JT9"].contains(m) { return "" }
        // Only reshape a plain RS/RST default; leave anything else (e.g. "-10") alone.
        let digits = base.filter(\.isNumber)
        guard digits == base, (2...3).contains(digits.count) else { return base }
        let rs = String(digits.prefix(2))
        let usesTone = ["CW", "PKT", "PACKET", "RTTY", "PSK", "PSK31", "PSK63", "BPSK", "FSK", "DATA",
                        "AFSK", "GMSK", "BPSK1200", "OLIVIA", "HELL", "DIGI"].contains(m)
        return usesTone ? rs + (digits.count == 3 ? String(digits.suffix(1)) : "9") : rs
    }
}

// MARK: - Tolerant Codable for the config structs (add fields without breaking saves)

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ type: T.Type, _ key: Key, _ def: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? def
    }
}

extension LoTWStation {
    enum CK: String, CodingKey { case call, dxcc, grid, cqz, ituz, usState, usCounty, subdivField, subdiv, iota, subdiv2Field, subdiv2 }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CK.self)
        var s = LoTWStation()
        s.call = c.value(String.self, .call, s.call)
        s.dxcc = c.value(String.self, .dxcc, s.dxcc)
        s.grid = c.value(String.self, .grid, s.grid)
        s.cqz = c.value(String.self, .cqz, s.cqz)
        s.ituz = c.value(String.self, .ituz, s.ituz)
        s.usState = c.value(String.self, .usState, s.usState)
        s.usCounty = c.value(String.self, .usCounty, s.usCounty)
        s.subdivField = c.value(String.self, .subdivField, s.subdivField)
        s.subdiv = c.value(String.self, .subdiv, s.subdiv)
        s.iota = c.value(String.self, .iota, s.iota)
        s.subdiv2Field = c.value(String.self, .subdiv2Field, s.subdiv2Field)
        s.subdiv2 = c.value(String.self, .subdiv2, s.subdiv2)
        self = s
    }
}

extension CloudlogConfig {
    enum CK: String, CodingKey { case url, stationProfileId }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CK.self)
        var s = CloudlogConfig()
        s.url = c.value(String.self, .url, s.url)
        s.stationProfileId = c.value(String.self, .stationProfileId, s.stationProfileId)
        self = s
    }
}

extension QSORecord {
    // Every field tolerant: QSOLog.json written by any earlier build (which lacks
    // the 0.9.14 fields) must keep loading, and one odd record must not sink the log.
    enum CK: String, CodingKey {
        case id, utc, call, sat, mode, dlHz, ulHz, myGrid, myCall, rstSent, rstRcvd, grid, notes, uploaded
        case uplinkMode, downlinkMode, name, dxcc, country
        case state, memoFile, lotwConfirmed
        case satMode, myPotaRef, mySotaRef, myWwffRef, potaRef, sotaRef, wwffRef
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CK.self)
        var q = QSORecord(utc: c.value(Date.self, .utc, Date(timeIntervalSince1970: 0)))
        q.id = c.value(UUID.self, .id, q.id)
        q.call = c.value(String.self, .call, q.call)
        q.sat = c.value(String.self, .sat, q.sat)
        q.mode = c.value(String.self, .mode, q.mode)
        q.dlHz = c.value(Int64.self, .dlHz, q.dlHz)
        q.ulHz = c.value(Int64.self, .ulHz, q.ulHz)
        q.myGrid = c.value(String.self, .myGrid, q.myGrid)
        q.myCall = c.value(String.self, .myCall, q.myCall)
        q.rstSent = c.value(String.self, .rstSent, q.rstSent)
        q.rstRcvd = c.value(String.self, .rstRcvd, q.rstRcvd)
        q.grid = c.value(String.self, .grid, q.grid)
        q.notes = c.value(String.self, .notes, q.notes)
        q.uploaded = c.value(UploadFlags.self, .uploaded, q.uploaded)
        q.uplinkMode = (try? c.decodeIfPresent(String.self, forKey: .uplinkMode)) ?? nil
        q.downlinkMode = (try? c.decodeIfPresent(String.self, forKey: .downlinkMode)) ?? nil
        q.name = c.value(String.self, .name, q.name)
        q.dxcc = (try? c.decodeIfPresent(Int.self, forKey: .dxcc)) ?? nil
        q.country = c.value(String.self, .country, q.country)
        q.state = c.value(String.self, .state, q.state)
        q.memoFile = (try? c.decodeIfPresent(String.self, forKey: .memoFile)) ?? nil
        q.lotwConfirmed = c.value(Bool.self, .lotwConfirmed, q.lotwConfirmed)
        q.satMode = c.value(String.self, .satMode, q.satMode)
        q.myPotaRef = c.value(String.self, .myPotaRef, q.myPotaRef)
        q.mySotaRef = c.value(String.self, .mySotaRef, q.mySotaRef)
        q.myWwffRef = c.value(String.self, .myWwffRef, q.myWwffRef)
        q.potaRef = c.value(String.self, .potaRef, q.potaRef)
        q.sotaRef = c.value(String.self, .sotaRef, q.sotaRef)
        q.wwffRef = c.value(String.self, .wwffRef, q.wwffRef)
        self = q
    }
}

extension LoggingConfig {
    enum CK: String, CodingKey { case enabled, myCall, defaultRst, station, cloudlog, hasLoTWCredential, qrzNameLookup
        case showAwardRefs, myPotaRef, mySotaRef, myWwffRef }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CK.self)
        var s = LoggingConfig()
        s.enabled = c.value(Bool.self, .enabled, s.enabled)
        s.myCall = c.value(String.self, .myCall, s.myCall)
        s.defaultRst = c.value(String.self, .defaultRst, s.defaultRst)
        s.station = c.value(LoTWStation.self, .station, s.station)
        s.cloudlog = c.value(CloudlogConfig.self, .cloudlog, s.cloudlog)
        s.hasLoTWCredential = c.value(Bool.self, .hasLoTWCredential, s.hasLoTWCredential)
        s.qrzNameLookup = c.value(Bool.self, .qrzNameLookup, s.qrzNameLookup)
        s.showAwardRefs = c.value(Bool.self, .showAwardRefs, s.showAwardRefs)
        s.myPotaRef = c.value(String.self, .myPotaRef, s.myPotaRef)
        s.mySotaRef = c.value(String.self, .mySotaRef, s.mySotaRef)
        s.myWwffRef = c.value(String.self, .myWwffRef, s.myWwffRef)
        self = s
    }
}

// MARK: - Award references (POTA / SOTA / WWFF)

/// Light format checks for the award reference fields. The editor and Log settings
/// show a warning for a reference that doesn't look right but never block saving:
/// the programs add prefixes and formats over time.
enum AwardRef {
    enum Program: String, CaseIterable, Sendable { case pota = "POTA", sota = "SOTA", wwff = "WWFF" }

    /// POTA `US-1234`, `K-1234`, `VE-0001` (4 or 5 digits), optionally with a location
    /// (`K-0059@US-ME`); a comma-separated list (a two-fer) checks each part.
    /// SOTA `W4C/CM-001`, `G/LD-001`. WWFF `KFF-1234`, `DLFF-0001`. Empty is fine.
    static func isPlausible(_ raw: String, _ program: Program) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespaces).uppercased()
        guard !s.isEmpty else { return true }
        switch program {
        case .pota:
            let parts = s.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.allSatisfy { matches($0, #"^[A-Z0-9]{1,4}-[0-9]{4,5}(@[A-Z0-9]{1,4}-[A-Z0-9]{1,3})?$"#) }
        case .sota:
            return matches(s, #"^[A-Z0-9]{1,4}/[A-Z0-9]{2}-[0-9]{3}$"#)
        case .wwff:
            return matches(s, #"^[A-Z0-9]{1,3}FF-[0-9]{4}$"#)
        }
    }

    /// A short warning for an implausible reference, or nil.
    static func warning(_ raw: String, _ program: Program) -> String? {
        guard !isPlausible(raw, program) else { return nil }
        switch program {
        case .pota: return String(localized: "Doesn't look like a POTA park (e.g. US-1234 or K-1234).")
        case .sota: return String(localized: "Doesn't look like a SOTA summit (e.g. W4C/CM-001).")
        case .wwff: return String(localized: "Doesn't look like a WWFF reference (e.g. KFF-1234).")
        }
    }

    /// Stored form: trimmed, uppercased, no spaces around list commas.
    static func normalized(_ raw: String) -> String {
        raw.uppercased().split(separator: ",", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .joined(separator: ",")
    }

    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }
}

import Foundation
import SatelliteKit

struct ObserverSite: Codable, Equatable, Sendable {
    var name: String = "Home"
    var latitude: Double = 39.93
    var longitude: Double = -74.89
    var altitudeMeters: Double = 20

    var displayName: String {
        switch name {
        case "Current location": String(localized: "Current location")
        case "Home": String(localized: "Home station")
        default: name
        }
    }

    var satelliteKitLocation: LatLonAlt {
        LatLonAlt(latitude, longitude, altitudeMeters / 1000.0)
    }

    /// Location rounded to ~100 m, used in `.task(id:)` recompute keys so that
    /// sub-meter GPS jitter (while following the device) doesn't constantly
    /// restart heavy recomputes and make live screens flash.
    var coarseKey: String { String(format: "%.3f,%.3f", latitude, longitude) }

    /// Location rounded to ~1 km, for the heaviest recomputes (pass lists, daily
    /// schedule). While following the device at coarse GPS precision the fix can
    /// jitter by hundreds of meters each second — enough to flip `coarseKey` and
    /// keep canceling multi-second loads before they finish. Passes don't change
    /// meaningfully over ~1 km, so this key stays stable while stationary.
    var stableKey: String { String(format: "%.2f,%.2f", latitude, longitude) }
}

struct TransponderRecord: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var description: String
    var downlinkLow: Int64
    var downlinkHigh: Int64
    var uplinkLow: Int64
    var uplinkHigh: Int64
    var mode: String
    var invert: Bool
    var type: String
    var baud: Double
    var service: String
    /// SatNOGS `alive` flag (status active vs inactive). Optional so transmitter
    /// caches written before it existed still decode; nil (and manual entries)
    /// count as active.
    var alive: Bool? = nil
    /// SatNOGS `uplink_mode` when it differs from or adds to `mode` (e.g. FM down,
    /// AFSK up). Optional for older caches; nil means "same as the downlink".
    var uplinkMode: String? = nil
    /// SatNOGS transmitter `status` ("active", "inactive" or "invalid"). Optional
    /// for older caches and manual entries; nil means unknown.
    var status: String? = nil

    var isActive: Bool { alive ?? true }
    /// SatNOGS flags the entry itself as wrong ("invalid"), not just off the air.
    var isFlaggedInvalid: Bool { status?.lowercased() == "invalid" }

    // A true linear transponder has an uplink passband and a downlink passband.
    // Requiring an uplink (and a Transponder type or ≥5 kHz width) stops wide
    // beacon/data transmitters from being mislabeled "Linear", which corrupted
    // passband and Doppler math. Matches CardSat's classification.
    var isLinear: Bool {
        guard downlinkLow > 0, downlinkHigh > downlinkLow, uplinkLow > 0 else { return false }
        return type.localizedCaseInsensitiveContains("transponder") || (downlinkHigh - downlinkLow) >= 5000
    }
    var bandwidth: Int64 { isLinear ? downlinkHigh - downlinkLow : 0 }

    // A two-way transponder has both an uplink and a downlink passband (a linear
    // transponder or an FM repeater) — the kind you actually work through.
    // Beacons and telemetry are downlink-only, so they are one-way. Two-way
    // transponders are listed first.
    var isTwoWay: Bool { uplinkLow > 0 && downlinkLow > 0 }

    var downlinkCenter: Int64 {
        downlinkHigh > downlinkLow ? (downlinkLow + downlinkHigh) / 2 : downlinkLow
    }

    var uplinkCenter: Int64 {
        uplinkHigh > uplinkLow ? (uplinkLow + uplinkHigh) / 2 : uplinkLow
    }

    // CAT mode detection and exports rely on the original, unlocalized type.
    var kind: String { kindLabel(localized: false) }
    var localizedKind: String { kindLabel(localized: true) }

    private func kindLabel(localized: Bool) -> String {
        if isLinear {
            if localized { return invert ? String(localized: "Linear (inverting)") : String(localized: "Linear") }
            return invert ? "Linear (inverting)" : "Linear"
        }
        let haystack = "\(mode) \(description)".uppercased()
        // SSTV and DUV are received in FM but deserve their own label.
        if haystack.contains("SSTV") { return "SSTV (FM)" }
        if haystack.contains("DUV") { return "FM (DUV)" }
        if haystack.contains("FM") { return "FM" }
        if haystack.contains("CW") || haystack.contains("BEACON") { return localized ? String(localized: "CW / Beacon") : "CW / Beacon" }
        for tag in ["BPSK", "GMSK", "FSK", "AFSK", "GFSK", "QPSK", "MSK", "LORA", "APRS", "AX.25"] {
            if haystack.contains(tag) { return localized ? String(localized: "Data (\(tag))") : "Data (\(tag))" }
        }
        if !type.isEmpty { return localized ? String(localized: String.LocalizationValue(type)) : type }
        if !mode.isEmpty { return mode }
        return localized ? String(localized: "Transmitter") : "Transmitter"
    }

    var displayName: String { description.isEmpty ? kind : description }
}

struct SatelliteRecord: Identifiable, Sendable {
    let id: UInt
    // Mutable so new-launch records can carry SatNOGS's amateur name in place of
    // CelesTrak's interim "OBJECT A" designation.
    var name: String
    let internationalDesignator: String
    let epoch: Date
    let meanMotionRevPerDay: Double
    let eccentricity: Double
    let inclinationDeg: Double
    let raanDeg: Double
    let argumentOfPerigeeDeg: Double
    let meanAnomalyDeg: Double
    let bstar: Double
    let elements: Elements
    var transponders: [TransponderRecord] = []
    var isManual: Bool = false

    static func == (lhs: SatelliteRecord, rhs: SatelliteRecord) -> Bool {
        lhs.id == rhs.id && lhs.epoch == rhs.epoch
    }

    var periodMinutes: Double {
        meanMotionRevPerDay > 0 ? 1440.0 / meanMotionRevPerDay : 0
    }

    var semiMajorAxisKm: Double {
        let mu = 398600.8
        let n = meanMotionRevPerDay * 2.0 * .pi / 86400.0
        guard n > 0 else { return 0 }
        return pow(mu / (n * n), 1.0 / 3.0)
    }

    var apogeeKm: Double {
        semiMajorAxisKm * (1.0 + eccentricity) - 6378.135
    }

    var perigeeKm: Double {
        semiMajorAxisKm * (1.0 - eccentricity) - 6378.135
    }

    var elementAgeDays: Double {
        Date().timeIntervalSince(epoch) / 86400.0
    }
}

struct LiveLook: Sendable {
    var date: Date
    var azimuth: Double
    var elevation: Double
    var rangeKm: Double
    var rangeRateKmS: Double
    var subLatitude: Double
    var subLongitude: Double
    var altitudeKm: Double
    var sunlit: Bool
    var betaAngleDeg: Double
    var footprintRadiusKm: Double

    var visible: Bool { elevation > 0 }
}

/// One point of a pass's elevation-vs-time profile.
struct ElevationSample: Sendable {
    let date: Date
    let elevation: Double
    let sunlit: Bool
}

struct PredictedPass: Identifiable, Sendable {
    let id: Date
    let aos: Date
    let los: Date
    let tca: Date
    let maxElevation: Double
    let aosAzimuth: Double
    let losAzimuth: Double

    var duration: TimeInterval { max(0, los.timeIntervalSince(aos)) }
}

struct SkyPoint: Identifiable, Sendable {
    let id: Date
    let date: Date
    let azimuth: Double
    let elevation: Double
}

enum GPSourceKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case amsat
    case celestrak
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .amsat: "AMSAT Daily Bulletin"
        case .celestrak: "CelesTrak Group"
        case .custom: "Custom OMM JSON URL"
        }
    }
}

/// A per-radio frequency-error correction for one satellite. These are the
/// operator's own transceiver offsets (in Hz), applied only to the operator's own
/// tuned dials — never the DX station's — as a final correction on top of the
/// Doppler/passband solution.
struct RadioCalibration: Codable, Sendable, Equatable {
    var downlinkHz: Double = 0
    var uplinkHz: Double = 0

    var isZero: Bool { downlinkHz == 0 && uplinkHz == 0 }
}

struct StorePreferences: Codable, Sendable {
    var observer = ObserverSite()
    var minElevation = 0.0          // default elevation mask: show the whole visible pass
    var selectedNorad: UInt?
    var favorites: Set<UInt> = []
    var sourceKind: GPSourceKind = .amsat
    var celestrakGroup = "amateur"
    var customURL = ""

    // Added after the original preference schema. Optional storage preserves
    // decoding of 0.1-0.3 preference blobs without a migration failure.
    var callsign: String?
    var qrzUsername: String?
    var savedSites: [ObserverSite]?
    var manualSatellites: [ManualSatelliteDefinition]?
    // Extra catalog objects added from New Launches. Stored as a last-known
    // element snapshot so they survive offline launches, then refreshed by
    // NORAD from CelesTrak on the normal GP-update path.
    var extraSatellites: [ManualSatelliteDefinition]?
    var manualTransponders: [String: [TransponderRecord]]?
    // Per-satellite radio calibration (operator's own transceiver offsets),
    // keyed by NORAD id string. Optional preserves decoding of older blobs.
    var satelliteCalibrations: [String: RadioCalibration]?
    var passAlarmLeadMinutes: Int?
    var labOrbit: LabOrbitDefinition?
    // Whether observer-relative screens use the fixed primary site or continuously
    // follow the device's current location. Optional preserves decoding of older
    // preference blobs; nil is treated as .fixed.
    var locationMode: LocationMode?
    // While following the device, `observer` holds the live "Current location"
    // site; the operator's real fixed primary site is preserved here so switching
    // back to Fixed restores it intact.
    var savedFixedSite: ObserverSite?
    // Display all times in the device's local zone instead of UTC. Optional
    // preserves decoding of older preference blobs; nil is treated as UTC.
    var useLocalTime: Bool?
    // Operator overrides of the built-in GP source URLs (nil = default). The
    // CelesTrak override replaces the whole group URL. Optional for old blobs.
    var amsatURLOverride: String?
    /// Metric / US customary display preference (nil = follow the device region).
    var unitSystem: UnitSystem?
    var celestrakURLOverride: String?
    /// The operator's own operating note per satellite (keyed by NORAD id string),
    /// shown with the database notices. Optional for older blobs.
    var satelliteNotes: [String: SatelliteUserNote]?
    /// Per-satellite TX delay overrides (packet TXD, FT4 audio start), keyed by
    /// NORAD id string. Optional for older blobs; a missing entry uses the global.
    var satelliteTxDelays: [String: SatelliteTxDelayOverride]?
    // NOTE: CAT (rig control) configuration is intentionally NOT stored here.
    // It lives in its own UserDefaults key (see RigController) so that evolving
    // its schema can never break decoding of the main preferences blob and reset
    // the user's settings.
}

// MARK: - Satellite operating notices

/// How much a notice matters to someone about to operate. Ordered: a higher raw
/// value outranks a lower one.
enum SatelliteNoticeSeverity: Int, Codable, CaseIterable, Comparable, Identifiable, Sendable {
    case info = 0
    case warning = 1
    case inactive = 2

    var id: Int { rawValue }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var label: String {
        switch self {
        case .info: String(localized: "Info")
        case .warning: String(localized: "Warning")
        case .inactive: String(localized: "Inactive")
        }
    }

    var systemImage: String {
        switch self {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .inactive: "xmark.octagon.fill"
        }
    }
}

/// Where a notice came from.
enum SatelliteNoticeSource: String, Codable, CaseIterable, Sendable {
    case database      // SatNOGS satellite / transmitter fields
    case amsatStatus   // heuristic from the AMSAT status board
    case user          // the operator's own note

    var label: String {
        switch self {
        case .database: "SatNOGS"
        case .amsatStatus: String(localized: "AMSAT status")
        case .user: String(localized: "My note")
        }
    }
}

/// One operating notice for a satellite: it's off, in another mode, on a
/// schedule, or a transmitter is out of service.
struct SatelliteNotice: Identifiable, Codable, Equatable, Sendable {
    /// Stable per (satellite, source, kind) so merging can drop duplicates.
    var id: String
    var norad: UInt
    var text: String
    var severity: SatelliteNoticeSeverity
    var start: Date?
    var end: Date?
    var source: SatelliteNoticeSource

    /// In effect at `date`: no window, or inside it (both ends inclusive).
    func isCurrent(at date: Date = .now) -> Bool {
        if let start, date < start { return false }
        if let end, date > end { return false }
        return true
    }

    /// A VoiceOver sentence: "Warning from SatNOGS: …".
    var accessibilityText: String { "\(severity.label) from \(source.label): \(text)" }
}

/// The operator's note for one satellite. Decoded key by key so a note saved by
/// an older or newer build never fails the whole preferences blob.
struct SatelliteUserNote: Codable, Equatable, Sendable {
    var text: String = ""
    var severity: SatelliteNoticeSeverity = .info
    var start: Date?
    var end: Date?

    init(text: String = "", severity: SatelliteNoticeSeverity = .info, start: Date? = nil, end: Date? = nil) {
        self.text = text; self.severity = severity; self.start = start; self.end = end
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        severity = ((try? c.decodeIfPresent(Int.self, forKey: .severity)) ?? nil)
            .flatMap(SatelliteNoticeSeverity.init(rawValue:)) ?? .info
        start = (try? c.decodeIfPresent(Date.self, forKey: .start)) ?? nil
        end = (try? c.decodeIfPresent(Date.self, forKey: .end)) ?? nil
    }

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func notice(norad: UInt) -> SatelliteNotice {
        SatelliteNotice(id: "\(norad)-user", norad: norad,
                        text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                        severity: severity, start: start, end: end, source: .user)
    }
}

/// Derives and merges operating notices. Pure, so it's shared by the store and tests.
enum SatelliteNotices {
    /// Notices from what the SatNOGS database says: the satellite's status
    /// ("alive", "dead", "re-entered", "future") and its transmitters' status.
    /// Manual transmitters (alive nil) count as active, so the operator's own
    /// entry suppresses "no active transmitters".
    nonisolated static func derive(norad: UInt, satelliteStatus: String?, transponders: [TransponderRecord]) -> [SatelliteNotice] {
        var out: [SatelliteNotice] = []
        func add(_ kind: String, _ text: String, _ severity: SatelliteNoticeSeverity) {
            out.append(SatelliteNotice(id: "\(norad)-db-\(kind)", norad: norad, text: text,
                                       severity: severity, source: .database))
        }
        switch satelliteStatus?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "dead": add("status", String(localized: "Listed as dead in SatNOGS; not expected to be heard."), .inactive)
        case "re-entered", "decayed": add("status", String(localized: "Re-entered the atmosphere (SatNOGS)."), .inactive)
        case "future": add("status", String(localized: "Not launched yet (SatNOGS lists it as future)."), .info)
        default: break
        }
        let satelliteIsOff = out.contains { $0.severity == .inactive }
        let listed = transponders.filter { !$0.isFlaggedInvalid }
        let invalid = transponders.filter(\.isFlaggedInvalid)
        let inactive = listed.filter { !$0.isActive }
        if !satelliteIsOff {
            if !listed.isEmpty, inactive.count == listed.count {
                add("tx-all", listed.count == 1
                    ? String(localized: "Its only transmitter is marked inactive in SatNOGS.")
                    : String(localized: "All \(listed.count) transmitters are marked inactive in SatNOGS."), .warning)
            } else {
                // Only two-way (workable) transponders are worth a notice; a dead
                // telemetry beacon on a bird with a live repeater isn't news.
                let deadTwoWay = inactive.filter(\.isTwoWay)
                if !deadTwoWay.isEmpty {
                    add("tx-some", String(localized: "Marked inactive in SatNOGS: \(names(deadTwoWay))."), .info)
                }
            }
            if !invalid.isEmpty {
                add("tx-invalid", String(localized: "Flagged invalid in SatNOGS (frequencies may be wrong): \(names(invalid))."), .info)
            }
        }
        return out
    }

    /// Up to three transmitter descriptions, then "+N more".
    nonisolated static func names(_ list: [TransponderRecord]) -> String {
        let labels = list.map { $0.description.isEmpty ? $0.kind : $0.description }
        let head = labels.prefix(3).joined(separator: ", ")
        return labels.count > 3 ? "\(head) +\(labels.count - 3) more" : head
    }

    /// The AMSAT heuristic: people reported the bird in the window but nobody
    /// heard it. Nil when it was heard, or nobody reported at all (no signal).
    nonisolated static func amsatNotice(norad: UInt, reports: Int, heard: Int, windowHours: Int) -> SatelliteNotice? {
        guard reports > 0, heard == 0 else { return nil }
        let noun = reports == 1 ? String(localized: "report") : String(localized: "reports")
        return SatelliteNotice(id: "\(norad)-amsat", norad: norad,
                               text: String(localized: "No \"Heard\" reports on the AMSAT status board in the last \(windowHours) h (\(reports) \(noun), none heard)."),
                               severity: .info, source: .amsatStatus)
    }

    /// Current notices only, one per id (the first wins), most severe first;
    /// within a severity the operator's own note leads, then the database, then AMSAT.
    nonisolated static func merge(_ lists: [SatelliteNotice]..., at date: Date = .now) -> [SatelliteNotice] {
        var seen = Set<String>()
        var current: [SatelliteNotice] = []
        for notice in lists.joined() where notice.isCurrent(at: date) && !notice.text.isEmpty {
            if seen.insert(notice.id).inserted { current.append(notice) }
        }
        func rank(_ s: SatelliteNoticeSource) -> Int { s == .user ? 0 : (s == .database ? 1 : 2) }
        return current.sorted {
            $0.severity != $1.severity ? $0.severity > $1.severity : rank($0.source) < rank($1.source)
        }
    }

    /// The most severe level among `notices`, or nil when there are none.
    nonisolated static func topSeverity(_ notices: [SatelliteNotice]) -> SatelliteNoticeSeverity? {
        notices.map(\.severity).max()
    }
}

// MARK: - Per-satellite TX delay

/// The operator's per-satellite TX delays. Each field is optional: nil uses the
/// global setting. Decoded key by key so an unreadable field reads as "global".
struct SatelliteTxDelayOverride: Codable, Equatable, Sendable {
    /// Packet TXD (flags before the frame / the KISS TNC's TXDELAY), ms.
    var packetTxDelayMs: Int?
    /// FT4: wait this long after PTT keys before the TX audio starts, ms.
    var ft4AudioDelayMs: Int?

    init(packetTxDelayMs: Int? = nil, ft4AudioDelayMs: Int? = nil) {
        self.packetTxDelayMs = packetTxDelayMs; self.ft4AudioDelayMs = ft4AudioDelayMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        packetTxDelayMs = (try? c.decodeIfPresent(Int.self, forKey: .packetTxDelayMs)) ?? nil
        ft4AudioDelayMs = (try? c.decodeIfPresent(Int.self, forKey: .ft4AudioDelayMs)) ?? nil
    }

    var isEmpty: Bool { packetTxDelayMs == nil && ft4AudioDelayMs == nil }

    static let packetRange = 50...1000
    static let ft4Range = 0...1000

    /// The delay in force: the override when set (clamped to `range`), else the global.
    nonisolated static func resolve(override: Int?, global: Int, range: ClosedRange<Int>) -> Int {
        guard let override else { return global }
        return min(max(override, range.lowerBound), range.upperBound)
    }
}

/// How OrbitDeck resolves the observer station.
enum LocationMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case fixed            // use the entered primary site
    case currentLocation  // always follow the device's current location
    var id: String { rawValue }
}


struct LabOrbitDefinition: Codable, Equatable, Sendable {
    var altitudeKm: Double = 420
    var eccentricity: Double = 0
    var inclinationDeg: Double = 51.6
    var raanDeg: Double = 0
    var argumentOfPerigeeDeg: Double = 0
    var meanAnomalyDeg: Double = 0
}


struct ManualSatelliteDefinition: Identifiable, Codable, Equatable, Sendable {
    var id: UInt { norad }
    var name: String
    var norad: UInt
    var internationalDesignator: String = ""
    var epoch: Date
    var inclinationDeg: Double
    var raanDeg: Double
    var eccentricity: Double
    var argumentOfPerigeeDeg: Double
    var meanAnomalyDeg: Double
    var meanMotionRevPerDay: Double
    var bstar: Double = 0
    // New-launch provenance (extras only). `satnogsID` links the object to its
    // SatNOGS entry, whose transmitters are cached under "satnogs:<id>" because
    // SatNOGS can't yet store six-digit NORAD numbers. `placeholderNorad` means
    // `norad` is SatNOGS's temporary 9xxxx number, so elements refresh from
    // SatNOGS rather than CelesTrak. Optional, so older blobs still decode.
    var satnogsID: String?
    var placeholderNorad: Bool?

    init(record: SatelliteRecord) {
        self.name = record.name
        self.norad = record.id
        self.internationalDesignator = record.internationalDesignator
        self.epoch = record.epoch
        self.inclinationDeg = record.inclinationDeg
        self.raanDeg = record.raanDeg
        self.eccentricity = record.eccentricity
        self.argumentOfPerigeeDeg = record.argumentOfPerigeeDeg
        self.meanAnomalyDeg = record.meanAnomalyDeg
        self.meanMotionRevPerDay = record.meanMotionRevPerDay
        self.bstar = record.bstar
    }

    init(name: String, norad: UInt, internationalDesignator: String = "", epoch: Date,
         inclinationDeg: Double, raanDeg: Double, eccentricity: Double,
         argumentOfPerigeeDeg: Double, meanAnomalyDeg: Double,
         meanMotionRevPerDay: Double, bstar: Double = 0) {
        self.name = name
        self.norad = norad
        self.internationalDesignator = internationalDesignator
        self.epoch = epoch
        self.inclinationDeg = inclinationDeg
        self.raanDeg = raanDeg
        self.eccentricity = eccentricity
        self.argumentOfPerigeeDeg = argumentOfPerigeeDeg
        self.meanAnomalyDeg = meanAnomalyDeg
        self.meanMotionRevPerDay = meanMotionRevPerDay
        self.bstar = bstar
    }
}

// MARK: - Automatic satellite switching (SatPC32 Prior.SQF model)

/// Settings for SatPC32-style automatic satellite switching. Stored under its own
/// UserDefaults key (see AutoSwitchController), never inside StorePreferences, and
/// decoded key-by-key so adding a field later can't reset the operator's list.
struct AutoSwitchSettings: Codable, Equatable, Sendable {
    /// SatPC32's Prior.SQF holds at most 9 priority satellites.
    static let maxPriorities = 9

    /// What happens when a higher-priority satellite rises during a lower one's pass.
    enum Preemption: String, Codable, CaseIterable, Identifiable, Sendable {
        case atRise      // SatPC32: switch as soon as it rises (elevation 0)
        case afterPass   // finish the current pass first
        var id: String { rawValue }
    }

    var enabled = false
    /// NORAD IDs, highest priority (1) first.
    var priorities: [UInt] = []
    var useGlobalMinElevation = true
    var minElevation = 10.0
    var preemption: Preemption = .atRise
    /// Elevation at which a rising higher-priority satellite takes over (rule 2).
    /// SatPC32 uses 0° (AOS); a negative value (e.g. −5°) switches a little before
    /// AOS so the rotator and radio are already there when it clears the horizon.
    var preemptElevation = 0.0
    /// Not in SatPC32 (which always re-asserts priority): after a manual pick, hold
    /// that satellite while it's up, or for 15 minutes if it isn't.
    var holdManualSelection = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        priorities = (try? c.decodeIfPresent([UInt].self, forKey: .priorities)) ?? []
        useGlobalMinElevation = (try? c.decodeIfPresent(Bool.self, forKey: .useGlobalMinElevation)) ?? true
        minElevation = (try? c.decodeIfPresent(Double.self, forKey: .minElevation)) ?? 10
        preemption = (try? c.decodeIfPresent(Preemption.self, forKey: .preemption)) ?? .atRise
        preemptElevation = (try? c.decodeIfPresent(Double.self, forKey: .preemptElevation)) ?? 0
        holdManualSelection = (try? c.decodeIfPresent(Bool.self, forKey: .holdManualSelection)) ?? false
    }
}

extension AutoSwitchSettings {
    /// Where a rising higher-priority satellite takes over, for display:
    /// "at AOS (0°)", "at −5°, before AOS" or "at 5°".
    var takeOverPhrase: String {
        let el = ODFormat.angle(preemptElevation, decimals: 0)
        if preemptElevation == 0 { return String(localized: "at AOS (0°)") }
        return preemptElevation < 0 ? String(localized: "at \(el), before AOS") : String(localized: "at \(el)")
    }
}

/// A priority satellite's state at one instant, as the rules see it.
struct AutoSwitchCandidate: Sendable {
    let norad: UInt
    /// 0 = highest priority.
    let rank: Int
    let elevation: Double
    /// Elevation increasing (approaching AOS/TCA). The pre-AOS margin applies only
    /// to a rising satellite, so a setting one still hands over at LOS.
    var rising = true
}

enum AutoSwitchReason: Equatable, Sendable {
    /// No priority satellite was being tracked in range; this one reached the
    /// switch-in elevation.
    case reachedMinimum
    /// This higher-priority satellite rose during the given one's pass.
    case preempted(UInt)
    /// The given satellite set (LOS); this one was still in range.
    case fellBack(UInt)
}

struct AutoSwitchDecision: Equatable, Sendable {
    let norad: UInt
    let reason: AutoSwitchReason
}

/// SatPC32's automatic-switching rules (manual, "Prior.SQF"):
/// 1. No priority satellite in range: switch to a priority satellite as soon as
///    its elevation reaches the minimum elevation.
/// 2. A higher-priority satellite rises during a priority pass: switch to it at
///    elevation 0, so none of its pass is lost (or, optionally, after the pass).
/// 3. The tracked priority satellite reaches LOS: switch to a lower-priority
///    satellite that is still in range.
/// Pure, so the live controller and the schedule simulator share it exactly.
enum AutoSwitchRules {
    /// `preemptElevation` is where a rising higher-priority satellite takes over
    /// (SatPC32: 0°). When it's negative, a satellite at or above it also counts as
    /// "in range" for the current one, so a bird switched to just before AOS isn't
    /// immediately dropped again for being below the horizon.
    nonisolated static func decide(current: UInt?,
                                   currentWasInRange: Bool,
                                   candidates: [AutoSwitchCandidate],
                                   threshold: Double,
                                   preemption: AutoSwitchSettings.Preemption,
                                   preemptElevation: Double = 0) -> AutoSwitchDecision? {
        let ranked = candidates.sorted { $0.rank < $1.rank }
        let rangeFloor = min(0, preemptElevation)
        func inRange(_ c: AutoSwitchCandidate) -> Bool { c.elevation >= 0 || (c.rising && c.elevation >= rangeFloor) }
        if let cur = ranked.first(where: { $0.norad == current }) {
            if inRange(cur) {
                // Rule 2: only a higher-priority satellite that has risen (to the
                // preempt elevation) takes over.
                guard preemption == .atRise,
                      let higher = ranked.first(where: { $0.rank < cur.rank && $0.elevation >= preemptElevation
                                                         && ($0.elevation >= 0 || $0.rising) }) else { return nil }
                return AutoSwitchDecision(norad: higher.norad, reason: .preempted(cur.norad))
            }
            // Rule 3: on the LOS transition, hand over to whatever is still up.
            if currentWasInRange, let next = ranked.first(where: { $0.norad != cur.norad && $0.elevation >= 0 }) {
                return AutoSwitchDecision(norad: next.norad, reason: .fellBack(cur.norad))
            }
        }
        // Rule 1: nothing (priority) in range is being tracked.
        guard let pick = ranked.first(where: { $0.elevation >= threshold && $0.norad != current }) else { return nil }
        return AutoSwitchDecision(norad: pick.norad, reason: .reachedMinimum)
    }
}

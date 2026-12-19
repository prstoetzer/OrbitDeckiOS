import Foundation

// ===========================================================================
//  RotatorTypes.swift — antenna rotator (az/el) control data model
//
//  Ported from CardSat's rotator.cpp/.h and settings.h. Mirrors the CAT design:
//  a controller drives a transport (BLE serial for GS-232/EasyComm/SPID, or a
//  network socket for rotctld/PstRotator) and points the antenna at the selected
//  satellite. CardSat's hardware-specific paths (I2C→UART bridge, Yaesu-direct
//  via ADC/GPIO) are not applicable on iOS and are excluded.
// ===========================================================================

/// Rotator control protocol. Serial protocols run over a BLE UART adapter;
/// rotctld/PstRotator are network protocols.
enum RotatorProtocolKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case gs232        // Yaesu GS-232A/B (ASCII, "Waaa eee")
    case easycomm1    // Easycomm I  (integer ASCII)
    case easycomm2    // Easycomm II (decimal ASCII)
    case easycomm3    // Easycomm III (II grammar; velocity ignored)
    case spid         // SPID Rot2Prog / MD-01/02 (binary)
    case saebrtrack   // SAEBRTrack (Arduino/SatPC32 compact ASCII, serial)
    case dcu1         // Hy-Gain DCU-1 (ASCII "AP1xxx;AM1;", azimuth only)
    case rt21         // Green Heron RT-21 (DCU-1 superset, tenths; azimuth only)
    case antRunner    // AntRunner (GRBL G-code, serial; X = az, Y = el in degrees)
    case spidNet      // SPID MD-01/02 Ethernet port (Rot2Prog binary over TCP)
    case rotctld      // Hamlib NET rotctl over TCP
    case pstRotator   // PstRotator over UDP
    case urc          // OZ9AAR URC (TCP/JSON)

    var id: String { rawValue }
    var label: String {
        switch self {
        case .gs232: "Yaesu GS-232A/B"
        case .easycomm1: "Easycomm I"
        case .easycomm2: "Easycomm II"
        case .easycomm3: "Easycomm III"
        case .spid: "SPID Rot2Prog (MD-01/02)"
        case .saebrtrack: "SAEBRTrack (serial)"
        case .dcu1: "Hy-Gain DCU-1 (azimuth)"
        case .rt21: "Green Heron RT-21 (azimuth)"
        case .antRunner: "AntRunner (GRBL)"
        case .spidNet: "SPID MD-01/02 (TCP)"
        case .rotctld: "rotctld (Hamlib NET, TCP)"
        case .pstRotator: "PstRotator (UDP)"
        case .urc: "OZ9AAR URC (TCP/JSON)"
        }
    }
    /// Short protocol family name for summaries ("GS-232", "Easycomm", …).
    var familyName: String {
        switch self {
        case .gs232: "GS-232"
        case .easycomm1, .easycomm2, .easycomm3: "Easycomm"
        case .spid, .spidNet: "SPID"
        case .saebrtrack: "SAEBRTrack"
        case .dcu1: "DCU-1"
        case .rt21: "Green Heron RT-21"
        case .antRunner: "AntRunner"
        case .rotctld: "rotctld"
        case .pstRotator: "PstRotator"
        case .urc: "OZ9AAR URC"
        }
    }
    /// The offered serial (BLE) protocol families, e.g. "GS-232, Easycomm, SPID, SAEBRTrack".
    /// Built from `allCases` so the Settings text can't drift from the picker.
    static var serialFamilies: String { families(allCases.filter(\.isSerial)) }
    /// The offered network protocol families, e.g. "rotctld, PstRotator, OZ9AAR URC".
    static var networkFamilies: String { families(allCases.filter(\.isNetwork)) }
    private static func families(_ kinds: [RotatorProtocolKind]) -> String {
        var names: [String] = []
        for k in kinds where !names.contains(k.familyName) { names.append(k.familyName) }
        return names.joined(separator: ", ")
    }
    var isNetwork: Bool { self == .rotctld || self == .pstRotator || self == .urc || self == .spidNet }
    var isSerial: Bool { !isNetwork }
    var usesTCP: Bool { self == .rotctld || self == .urc || self == .spidNet }
    var defaultPort: Int {
        switch self { case .rotctld: 4533; case .urc: 1111; case .spidNet: 23; default: 12000 }
    }
    /// The controller's factory serial rate (informational for BLE: set on the adapter).
    /// DCU-1 and the RT-21 run at 4800 8N1; GRBL at 115200.
    var defaultBaud: Int {
        switch self { case .dcu1, .rt21: 4800; case .antRunner: 115200; default: 9600 }
    }
    /// The SPID Rot2Prog binary protocol, over serial or the MD-01/02 Ethernet port.
    var isSPID: Bool { self == .spid || self == .spidNet }
    /// The controller has no elevation axis on this link (DCU-1, and the RT-21: an
    /// RT-21 Az/El drives elevation from a second controller on its own serial port).
    var azimuthOnlyHardware: Bool { self == .dcu1 || self == .rt21 }
    /// The controller answers a position query we can poll safely. PstRotator's UDP
    /// path is one-way (its reply comes on another port), and SAEBRTrack has no query
    /// that isn't misread as a goto.
    var supportsReadBack: Bool { RotatorCodec.positionQuery(self) != nil }
    /// The protocol has a stop / all-stop command.
    var supportsStop: Bool { !RotatorCodec.stop(self).isEmpty }
}

/// What the pointing loop aims at. Satellite tracking is the normal mode; Sun and Moon
/// are for sun-noise G/T checks and EME; `.fixed` is a manual az/el (true bearing,
/// before alignment offsets) that holds until the target is set back.
enum RotatorTarget: Equatable {
    case satellite
    case sun
    case moon
    case fixed(azimuth: Double, elevation: Double)

    var kind: RotatorTargetKind {
        switch self {
        case .satellite: .satellite
        case .sun: .sun
        case .moon: .moon
        case .fixed: .manual
        }
    }
}

/// The target picker's choices (`.manual` = a fixed az/el at the current position).
enum RotatorTargetKind: String, CaseIterable, Identifiable {
    case satellite, sun, moon, manual
    var id: String { rawValue }
    var label: String {
        switch self { case .satellite: "Satellite"; case .sun: "Sun"; case .moon: "Moon"; case .manual: "Manual" }
    }
}

/// What to do while a Sun/Moon target is below the horizon.
enum RotBelowHorizon: String, Codable, Sendable, CaseIterable, Identifiable {
    case park   // go to the park position and wait for it to rise
    case hold   // stay on the last bearing
    var id: String { rawValue }
    var label: String {
        switch self { case .park: "Park"; case .hold: "Hold last bearing" }
    }
}

/// One line of the rotator monitor (a command sent or a reply received).
struct RotatorMonitorLine: Identifiable, Sendable {
    let id: Int
    let date: Date
    let outgoing: Bool
    let text: String
}

/// One step of the rotator self-test.
struct RotatorSelfTestStep: Identifiable, Sendable {
    enum Result: Sendable { case running, pass, fail, info }
    let id: Int
    let title: String
    var result: Result = .running
    var detail = ""
    var hint = ""
}

/// Azimuth-axis convention of the rotator (matches Gpredict's rotator setting).
enum RotAzRange: String, Codable, Sendable, CaseIterable, Identifiable {
    case az360   // 0…360°, 0 = North (default)
    case az180   // −180…+180°, centered on North
    case az450   // 0…450°, 90° overlap to avoid a North cable-wrap
    var id: String { rawValue }
    var label: String {
        switch self { case .az360: "0–360°"; case .az180: "−180…+180°"; case .az450: "0–450° (overlap)" }
    }
}

/// Persisted rotator configuration — the full set of CardSat options that apply
/// on iOS. Stored in its own UserDefaults key (see RotatorController).
struct RotatorConfig: Codable, Sendable, Equatable {
    var enabled = false
    var proto: RotatorProtocolKind = .gs232
    // Serial (BLE) transport
    var bleIdentifier = ""
    var bleName = ""
    var baud = 9600                 // informational for BLE (set on the adapter)
    // Network transport (rotctld / PstRotator)
    var host = ""
    var port = 4533
    // Behavior / tuning (CardSat parity)
    var leadSec = 120               // pre-position lead before AOS (s; 0 = off)
    var trackLeadSec = 0            // aim this far ahead while tracking (mechanical slew lag; 0 = off)
    var azLookSec = 3               // 450° overlap az lookahead (s; 0 = off)
    var azRange: RotAzRange = .az360
    var azOffsetDeg = 0             // alignment offset added to commanded azimuth
    var elOffsetDeg = 0             // alignment offset added to commanded elevation
    var deadbandDeg = 3             // suppress smaller moves (anti-chatter)
    var magCorrect = false          // send magnetic instead of true (subtract declination)
    var parkAz = 0                  // park azimuth on LOS / when disconnected
    var parkEl = 0                  // park elevation
    var flip = false                // flip mode (az+180, el=180−el) for overhead passes
    var minElevationDeg = 0.0       // only track above this elevation (0 = whole visible pass)
    var updateMs = 1000             // pointing loop period
    var gs232AzOnly = false         // GS-232 azimuth-only controller: send "Maaa", not "Waaa eee"
    var gs232GapMs = 150            // GS-232: minimum gap between commands (slow interfaces; 0 = none)
    var spidNegativeEl = false      // SPID MD-01/02: allow a park (and manual) elevation below the horizon
    var grblFeed = 2000             // AntRunner/GRBL feed rate for G1 moves (degrees per minute)
    var readBack = true             // poll the actual position (protocols with a position query)
    var belowHorizon: RotBelowHorizon = .park   // Sun/Moon target below the horizon

    static let gs232GapRange = 0...1000
    /// Lowest elevation SPID may be sent with `spidNegativeEl` on. The MD-01/02 also
    /// enforces its own configured limits.
    static let spidMinElevation = -30

    /// Azimuth-only pointing is in effect (the GS-232 option, or an azimuth-only protocol).
    var azimuthOnly: Bool { (proto == .gs232 && gs232AzOnly) || proto.azimuthOnlyHardware }
    /// Lowest elevation commanded: 0, or (SPID with below-horizon parking on) the park
    /// elevation when that's negative.
    var minCommandEl: Double {
        guard proto.isSPID, spidNegativeEl else { return 0 }
        return Double(max(Self.spidMinElevation, min(0, parkEl)))
    }
    /// Flip needs an elevation axis that can pass 90°, so it's off for azimuth-only.
    var flipEnabled: Bool { flip && !azimuthOnly }

    var isConfigured: Bool {
        guard enabled else { return false }
        return proto.isNetwork ? !host.isEmpty : !bleIdentifier.isEmpty
    }
}

// MARK: - Tolerant Codable
//
// Decode each field with a default fallback so adding fields later never fails to
// decode a saved config (Swift's synthesized Codable throws on a missing key).

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ type: T.Type, _ key: Key, _ def: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? def
    }
}

extension RotatorConfig {
    enum CK: String, CodingKey {
        case enabled, proto, bleIdentifier, bleName, baud, host, port
        case leadSec, trackLeadSec, azLookSec, azRange, azOffsetDeg, elOffsetDeg, deadbandDeg
        case magCorrect, parkAz, parkEl, flip, minElevationDeg, updateMs, gs232AzOnly
        case readBack, belowHorizon, gs232GapMs, spidNegativeEl, grblFeed
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CK.self)
        var r = RotatorConfig()
        r.enabled = c.value(Bool.self, .enabled, r.enabled)
        r.proto = c.value(RotatorProtocolKind.self, .proto, r.proto)
        r.bleIdentifier = c.value(String.self, .bleIdentifier, r.bleIdentifier)
        r.bleName = c.value(String.self, .bleName, r.bleName)
        r.baud = c.value(Int.self, .baud, r.baud)
        r.host = c.value(String.self, .host, r.host)
        r.port = c.value(Int.self, .port, r.port)
        r.leadSec = c.value(Int.self, .leadSec, r.leadSec)
        r.trackLeadSec = c.value(Int.self, .trackLeadSec, r.trackLeadSec)
        r.azLookSec = c.value(Int.self, .azLookSec, r.azLookSec)
        r.azRange = c.value(RotAzRange.self, .azRange, r.azRange)
        r.azOffsetDeg = c.value(Int.self, .azOffsetDeg, r.azOffsetDeg)
        r.elOffsetDeg = c.value(Int.self, .elOffsetDeg, r.elOffsetDeg)
        r.deadbandDeg = c.value(Int.self, .deadbandDeg, r.deadbandDeg)
        r.magCorrect = c.value(Bool.self, .magCorrect, r.magCorrect)
        r.parkAz = c.value(Int.self, .parkAz, r.parkAz)
        r.parkEl = c.value(Int.self, .parkEl, r.parkEl)
        r.flip = c.value(Bool.self, .flip, r.flip)
        r.minElevationDeg = c.value(Double.self, .minElevationDeg, r.minElevationDeg)
        r.updateMs = c.value(Int.self, .updateMs, r.updateMs)
        r.gs232AzOnly = c.value(Bool.self, .gs232AzOnly, r.gs232AzOnly)
        r.readBack = c.value(Bool.self, .readBack, r.readBack)
        r.belowHorizon = c.value(RotBelowHorizon.self, .belowHorizon, r.belowHorizon)
        r.gs232GapMs = c.value(Int.self, .gs232GapMs, r.gs232GapMs)
        r.spidNegativeEl = c.value(Bool.self, .spidNegativeEl, r.spidNegativeEl)
        r.grblFeed = c.value(Int.self, .grblFeed, r.grblFeed)
        self = r
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CK.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(proto, forKey: .proto)
        try c.encode(bleIdentifier, forKey: .bleIdentifier)
        try c.encode(bleName, forKey: .bleName)
        try c.encode(baud, forKey: .baud)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(leadSec, forKey: .leadSec)
        try c.encode(trackLeadSec, forKey: .trackLeadSec)
        try c.encode(azLookSec, forKey: .azLookSec)
        try c.encode(azRange, forKey: .azRange)
        try c.encode(azOffsetDeg, forKey: .azOffsetDeg)
        try c.encode(elOffsetDeg, forKey: .elOffsetDeg)
        try c.encode(deadbandDeg, forKey: .deadbandDeg)
        try c.encode(magCorrect, forKey: .magCorrect)
        try c.encode(parkAz, forKey: .parkAz)
        try c.encode(parkEl, forKey: .parkEl)
        try c.encode(flip, forKey: .flip)
        try c.encode(minElevationDeg, forKey: .minElevationDeg)
        try c.encode(updateMs, forKey: .updateMs)
        try c.encode(gs232AzOnly, forKey: .gs232AzOnly)
        try c.encode(readBack, forKey: .readBack)
        try c.encode(belowHorizon, forKey: .belowHorizon)
        try c.encode(gs232GapMs, forKey: .gs232GapMs)
        try c.encode(spidNegativeEl, forKey: .spidNegativeEl)
        try c.encode(grblFeed, forKey: .grblFeed)
    }
}

/// When the pointing loop sends a target. A point is resent once the target moves past
/// the deadband, or (PstRotator's one-way UDP) on the keepalive cadence. Only a point
/// that went out successfully moves the deadband reference: after a failed send the same
/// target is retried, backing off from `retryMinSec` up to `retryMaxSec` while failures
/// continue, so a fixed or geostationary target can't be left unpointed by one lost SET.
struct RotatorSendGate: Equatable {
    static let retryMinSec = 2.0
    static let retryMaxSec = 10.0

    /// The last target sent successfully (the deadband reference).
    private(set) var lastAz: Double?
    private(set) var lastEl: Double?
    /// When the last successful send went out (the keepalive reference).
    private(set) var lastSendAt: Date?
    /// Consecutive failed sends since the last success.
    private(set) var failures = 0
    /// While failing: no send (retry or new target) before this time.
    private(set) var retryAt: Date?

    /// Forget the reference so the next target goes out at once (new target, connect,
    /// resume); also drops any retry backoff.
    mutating func reset() {
        lastAz = nil; lastEl = nil; lastSendAt = nil
        failures = 0; retryAt = nil
    }

    /// `keepaliveSec`: resend an unchanged target this often (nil = only on movement).
    func shouldSend(az: Double, el: Double, deadband: Double, azimuthOnly: Bool,
                    keepaliveSec: Double?, now: Date) -> Bool {
        if let retryAt, now < retryAt { return false }
        if failures > 0 { return true }                     // the backoff has run out: retry
        // An azimuth-only controller ignores elevation, so elevation changes alone
        // never warrant a resend.
        let elMoved = !azimuthOnly && abs(el - (lastEl ?? 0)) >= deadband
        let moved = lastAz == nil || abs(az - (lastAz ?? 0)) >= deadband || elMoved
        let keepalive = keepaliveSec.map { k in lastSendAt.map { now.timeIntervalSince($0) >= k } ?? true } ?? false
        return moved || keepalive
    }

    mutating func recordSuccess(az: Double, el: Double, now: Date) {
        lastAz = az; lastEl = el; lastSendAt = now
        failures = 0; retryAt = nil
    }

    mutating func recordFailure(now: Date) {
        failures += 1
        retryAt = now.addingTimeInterval(Self.backoff(failures: failures))
    }

    /// 2, 4, 8, 10, 10, … seconds.
    static func backoff(failures: Int) -> Double {
        min(retryMaxSec, retryMinSec * pow(2, Double(max(0, failures - 1))))
    }
}

/// Azimuth end-stop guard: turns a target azimuth into the position to command on the
/// configured axis, never outside its stops, with hysteresis at the seam.
///
/// Positions are absolute, so a 0…360° rotator going 350° → 10° turns the long way
/// through 180° (it can't cross its North stop) — the guard keeps every command inside
/// 0…360 so no protocol wraps it. Near the seam a target that hovers either side of it
/// (359° ↔ 1°) would command a full rotation each time it crossed: instead the antenna
/// holds at the stop on its current side (`previous`) until the target is clearly past,
/// `hysteresis` degrees beyond it. Once committed to the other side it stays there until
/// the target comes back past the seam by the same margin, so it can't oscillate.
///
/// The seam is North (0/360°) on a 0–360° rotator, South (±180°) on a −180…+180°
/// rotator, and the 0° / 450° stops on a 0–450° rotator, which also prefers the turn
/// nearest its current position in the 0…90° overlap (and honors a lookahead
/// pre-commit: an input ≥ 360° stays on the upper turn).
enum RotatorAzGuard {
    /// How far past the seam a target must be before the antenna swings round.
    static let seamHysteresisDeg = 5.0

    static func resolve(_ az: Double, previous: Double?, range: RotAzRange, hysteresis: Double) -> Double {
        let t = wrap360(az)
        let h = max(0, hysteresis)
        switch range {
        case .az360:
            guard let p = previous, h > 0 else { return t }
            if t < h, p > 180 { return 360 }                // high side: hold at the CW stop
            if t > 360 - h, p < 180 { return 0 }            // low side: hold at the CCW stop
            return t
        case .az180:
            let s = t > 180 ? t - 360 : t                   // (−180, 180]
            guard let p = previous, h > 0 else { return s }
            if s < -180 + h, p > 0 { return 180 }
            if s > 180 - h, p < 0 { return -180 }
            return s
        case .az450:
            var r = t
            if t <= 90 {
                if az >= 360 { r = t + 360 }                 // pre-committed to the upper turn
                else if let p = previous, abs(p - (t + 360)) < abs(p - t) { r = t + 360 }
            }
            guard let p = previous, h > 0 else { return r }
            if r > 90, r < 90 + h, p > 360 { return 450 }   // upper turn: hold at the CW stop
            if r > 360 - h, r < 360, p < 180 { return 0 }   // lower turn: hold at the CCW stop
            return r
        }
    }

    private static func wrap360(_ d: Double) -> Double {
        var a = d.truncatingRemainder(dividingBy: 360)
        if a < 0 { a += 360 }
        return a
    }
}

/// Minimum gap between commands for a slow controller interface (GS-232), with
/// coalescing: each point takes a ticket when it's queued, and after waiting out the
/// gap only the newest ticket is sent — an older target overtaken while it waited is
/// dropped, so the controller only ever gets the latest one.
struct RotatorCommandPacer: Equatable {
    /// When the last command went out.
    private(set) var lastSendAt: Date?
    /// The newest point queued.
    private(set) var latestTicket = 0

    /// Queue a point; returns its ticket.
    mutating func enqueue() -> Int { latestTicket += 1; return latestTicket }

    /// The ticket is still the newest point (not superseded while it waited).
    func isLatest(_ ticket: Int) -> Bool { ticket == latestTicket }

    /// Seconds to wait before the next command may go out.
    func delay(gapSec: Double, now: Date) -> TimeInterval {
        guard gapSec > 0, let last = lastSendAt else { return 0 }
        return max(0, gapSec - now.timeIntervalSince(last))
    }

    mutating func didSend(at now: Date) { lastSendAt = now }
    mutating func reset() { lastSendAt = nil }
}

import Foundation

// ===========================================================================
//  RigTypes.swift — CAT (Computer Aided Transceiver) data model
//
//  Ported from CardSat's radio_profiles.h / settings.h (the bench-validated
//  reference). CardSat speaks three CAT dialect families; OrbitDeck drives the
//  radios that expose a serial CI-V / Yaesu / Kenwood interface over a BLE UART
//  adapter, plus Icom radios with native network (RS-BA1) CAT over Wi-Fi
//  and Icom radios with native bluetooth CAT capability (IC-705/IC-905).
//
//  iOS constraint: generic Bluetooth *Classic* (SPP) serial adapters cannot be
//  opened without MFi. Only BLE (Low Energy) UART adapters work here; the Kenwood
//  B.B. Link and BLE CI-V/serial adapters are BLE. USB-only radios (FT-991/991A/
//  FTX-1) are intentionally excluded — they have no serial or network interface a
//  phone can reach.
// ===========================================================================

/// Operating mode, mapped to each family's wire encoding by `CATCodec`.
enum RigMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case lsb, usb, cw, fm, fmn, am, data
    var id: String { rawValue }
    var label: String {
        switch self {
        case .lsb: "LSB"; case .usb: "USB"; case .cw: "CW"
        case .fm: "FM"; case .fmn: "FM-N"; case .am: "AM"; case .data: "Data"
        }
    }
    /// True for both wide and narrow FM (deadband, tone, "is this an FM bird" checks).
    var isFM: Bool { self == .fm || self == .fmn }

    /// Receiver mode for a transponder/SatNOGS mode string ("USB", "FM", "SSTV",
    /// "AFSK", "GMSK USP", "BPSK", …). SatNOGS names the *modulation*, not the
    /// receiver mode, so each modulation maps to how it is received on an amateur
    /// rig: SSTV, AFSK/APRS packet, FSK/GMSK/G3RUH data, DUV and APT come out of an
    /// FM receiver, while PSK, LoRa, OFDM and WSJT modes are taken in USB. When a
    /// string names several (e.g. "GFSK/BPSK"), the first one wins. Unrecognized
    /// strings return `fallback`.
    static func parse(_ text: String, fallback: RigMode = .usb) -> RigMode {
        let t = text.uppercased()
        // Narrow FM first: every spelling contains "FM".
        if t.contains("FMN") || t.contains("FM-N") || t.contains("NFM") { return .fmn }
        var best: (position: String.Index, mode: RigMode)?
        func consider(_ token: String, _ mode: RigMode) {
            guard let r = t.range(of: token) else { return }
            if best == nil || r.lowerBound < best!.position { best = (r.lowerBound, mode) }
        }
        consider("LSB", .lsb)
        consider("USB", .usb)
        consider("CW", .cw)
        consider("MORSE", .cw)
        // FM-received modulations.
        for token in ["FM", "SSTV", "AFSK", "APRS", "FSK", "GMSK", "GFSK", "MSK", "G3RUH", "AX.25", "AX.100",
                      "DUV", "APT", "DSTAR", "D-STAR", "SSDV"] { consider(token, .fm) }
        // SSB-received modulations. MFSK is checked so it beats the "FSK" inside it.
        for token in ["BPSK", "QPSK", "PSK", "MFSK", "LORA", "FT8", "FT4", "WSJT", "OFDM", "RTTY", "DSB",
                      "SIDLOC", "CERTO", "DOKA"] { consider(token, .usb) }
        // A bare "AM" word (avoid matching inside other words).
        if t.split(whereSeparator: { !$0.isLetter }).contains("AM") { consider("AM", .am) }
        // Earliest token wins; "MFSK" starts before the "FSK" inside it, so it beats it.
        if let best { return best.mode }
        if t.contains("DATA") || t.contains("DIG") { return .data }
        return fallback
    }

    /// Whether a mode string + baud rate is narrow-band enough for FM-N. Voice FM,
    /// SSTV and 1200-baud AFSK/APRS are; 9600-baud (G3RUH/GMSK/GFSK/FSK) data needs
    /// the wide FM filter or it won't decode, and data with an unknown baud is left wide.
    static func narrowFMSuitable(_ text: String, baud: Double) -> Bool {
        if baud >= 4800 { return false }
        let t = text.uppercased()
        if t.contains("G3RUH") || t.contains("9K6") || t.contains("9600") { return false }
        let narrowFamilies = ["SSTV", "AFSK", "APRS", "DUV", "FMN", "FM-N", "NFM"]
        if narrowFamilies.contains(where: { t.contains($0) }) { return true }
        // Plain "FM" voice (not an FSK data mode, which would contain FSK/MSK).
        let words = t.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.contains("FM") { return true }
        // No mode on file: treat as voice FM (the FM fallback in `downlink(for:)`).
        return t.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Receiver mode for a transponder's downlink. Unknown/empty modes fall back to
    /// USB on a linear transponder and FM otherwise (most amateur single-channel
    /// downlinks are FM or FM-received data).
    static func downlink(for tp: TransponderRecord) -> RigMode {
        parse(tp.mode, fallback: tp.isLinear ? .usb : .fm)
    }

    /// Receiver mode for a transponder's uplink. SatNOGS's `uplink_mode` wins when
    /// present. Otherwise the uplink mirrors the downlink, sideband-flipped on an
    /// inverting linear transponder.
    static func uplink(for tp: TransponderRecord, downlink dl: RigMode) -> RigMode {
        if let text = tp.uplinkMode, !text.trimmingCharacters(in: .whitespaces).isEmpty {
            return parse(text, fallback: dl)
        }
        guard tp.isLinear, tp.invert else { return dl }
        switch dl { case .usb: return .lsb; case .lsb: return .usb; default: return dl }
    }
}

/// CAT dialect family. Determines which encoder in `CATCodec` builds the frames.
enum RigFamily: String, Codable, Sendable {
    case civ            // Icom CI-V binary (FE FE … FD)
    case yaesuBinary    // FT-817/818/857/897, FT-847 — 5-byte binary, big-endian BCD
    case yaesuFT100     // FT-100 — 5-byte, little-endian BCD, opcode 0x0A/0x0C
    case yaesuVR5000    // VR-5000 — FT-817 framing, FM = 0x88, no read
    case yaesuFT736     // FT-736R — FT-817 framing, needs CAT-ON, write-only
    case kenwoodBase    // TS-711/811/790/2000 — ASCII FA/FB/MD ';'-terminated
    case kenwoodHandheld // TH-D74/D75 — ASCII "FQ b,hz" / "MD b,m" on band B
    case rigctld        // Hamlib NET rigctl over TCP; Hamlib abstracts the rig
    case flex           // FlexRadio SmartSDR TCP/IP API (text commands over TCP 4992, slices)
}

/// A radio the app can drive. Fields mirror CardSat's RadioProfile / LegProfile.
struct RadioSpec: Identifiable, Sendable, Hashable {
    let id: String          // stable key, e.g. "IC-9700"
    let name: String
    let family: RigFamily
    let civAddr: UInt8      // CI-V address (Icom only)
    let defaultBaud: Int
    let fullDuplex: Bool    // has MAIN/SUB satellite operation (true sat rigs)
    let rxOnly: Bool        // receive-only; cannot be the uplink radio
    let hasLan: Bool        // native Icom network (RS-BA1) CAT available
    let hasBluetooth: Bool  // native Icom BT CAT available
    let canReadFreq: Bool
    let modeFilter: Bool    // append filter byte to CI-V cmd 06
    let hasSatMode: Bool
    let satModeCmd: UInt8   // CI-V satmode command (9100/9700 0x16, 910 0x1A)
    let satModeSub: UInt8   // sub (9100/9700 0x5A, 910 0x07)
    let hasTone: Bool
    let toneEncSub: UInt8   // CI-V tone-encoder sub under 0x16 (0x42 / 0x43)
    let selMain: [UInt8]    // CI-V MAIN band-access bytes (07 D0/D1)
    let selSub: [UInt8]     // CI-V SUB band-access bytes
    let canAssignBand: Bool // CI-V 07 D2 band assignment (9100/9700)
    let wideFreq: Bool      // 6-byte CI-V frequency above 5.85 GHz (IC-905)
    /// CI-V filter byte for narrow FM (FM-N), or 0 if the rig can't select it over CAT.
    /// Amateur FM satellites are narrow-band, so FM birds are commanded with `06 05 <this>`
    /// (e.g. IC-910/9100/9700 → 0x02 = FIL2). 0 falls back to plain FM.
    var fmNarrowFilter: UInt8 = 0
    /// For rigs without mode filter bytes (`modeFilter == false`) whose CI-V table
    /// still lists CW with one (IC-821H: CW = `06 03 01`, CW-N = `06 03 02`).
    var cwNeedsFilter = false
}

// MARK: - Radio catalog

enum RadioCatalog {
    /// Full-duplex satellite transceivers (MAIN/SUB), from CardSat RADIOS[].
    static let fullDuplex: [RadioSpec] = [
        civ("IC-820", 0x42, 9600, selMain: [0x07,0xD1], selSub: [0x07,0xD0], sat: false),
        // IC-821H manual p.42: mode bytes carry no filter byte except CW (06 03 01).
        civ("IC-821", 0x4C, 9600, selMain: [0x07,0xD0], selSub: [0x07,0xD1], sat: false,
            modeFilter: false, cwFilter: true),
        civ("IC-910", 0x60, 19200, selMain: [0x07,0xD1], selSub: [0x07,0xD0], sat: true,
            satCmd: 0x1A, satSub: 0x07, tone: true, toneSub: 0x42, modeFilter: false, fmNarrow: 0x02),
        civ("IC-970", 0x2E, 9600, selMain: [0x07,0xD0], selSub: [0x07,0xD1], sat: false,
            satCmd: 0x16, satSub: 0x5A),
        civ("IC-9100", 0x7C, 19200, selMain: [0x07,0xD0], selSub: [0x07,0xD1], sat: true,
            satCmd: 0x16, satSub: 0x5A, tone: true, toneSub: 0x42, assignBand: true, fmNarrow: 0x02),
        civ("IC-9700", 0xA2, 19200, selMain: [0x07,0xD0], selSub: [0x07,0xD1], sat: true,
            satCmd: 0x16, satSub: 0x5A, tone: true, toneSub: 0x42, assignBand: true, lan: true, fmNarrow: 0x02),
        RadioSpec(id: "FT-847", name: "FT-847", family: .yaesuBinary, civAddr: 0, defaultBaud: 57600,
                  fullDuplex: true, rxOnly: false, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                  hasSatMode: true, satModeCmd: 0, satModeSub: 0, hasTone: true, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false),
        RadioSpec(id: "FT-736R", name: "FT-736R", family: .yaesuFT736, civAddr: 0, defaultBaud: 4800,
                  fullDuplex: true, rxOnly: false, hasLan: false, hasBluetooth: false, canReadFreq: false, modeFilter: false,
                  hasSatMode: true, satModeCmd: 0, satModeSub: 0, hasTone: false, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false),
        RadioSpec(id: "TS-790", name: "TS-790", family: .kenwoodBase, civAddr: 0, defaultBaud: 4800,
                  fullDuplex: true, rxOnly: false, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                  hasSatMode: true, satModeCmd: 0, satModeSub: 0, hasTone: false, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false),
        RadioSpec(id: "TS-2000", name: "TS-2000", family: .kenwoodBase, civAddr: 0, defaultBaud: 57600,
                  fullDuplex: true, rxOnly: false, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                  hasSatMode: true, satModeCmd: 0, satModeSub: 0, hasTone: true, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false),
    ]

    /// Single-VFO ("leg") transceivers and receivers, from CardSat LEG_RADIOS[].
    /// Used for a half-duplex single radio (uplink or downlink) or a two-radio
    /// station. Excludes the FT-991/991A/FTX-1 (USB-only, unreachable on iOS).
    static let mono: [RadioSpec] = [
        // Icom CI-V transceivers
        civLeg("IC-705", 0xA4, 19200, lan: true, bluetooth: true),
        civLeg("IC-905", 0xAC, 19200, lan: true, bluetooth: true, wide: true),
        civLeg("IC-7100", 0x88, 19200),
        civLeg("IC-7000", 0x70, 19200, modeFilter: false, canRead: true),
        // IC-706 family: the CI-V filter byte is 0-based (00 wide / 01 normal / 02 narrow,
        // MKIIG manual), so the generic FIL1 = 01 isn't "default" there — omit it and let
        // the radio keep its own filter. The 2xx/4xx/575/1275 tables are unverified;
        // omitting the optional byte is the safe choice (Hamlib does for the IC-475).
        civLeg("IC-706MKIIG", 0x58, 9600, modeFilter: false),
        civLeg("IC-706MKII", 0x4E, 9600, modeFilter: false),
        civLeg("IC-706", 0x48, 9600, modeFilter: false),
        civLeg("IC-275", 0x10, 9600, modeFilter: false),
        civLeg("IC-475", 0x14, 9600, modeFilter: false),
        civLeg("IC-271", 0x20, 9600, modeFilter: false),
        civLeg("IC-471", 0x22, 9600, modeFilter: false),
        civLeg("IC-575", 0x16, 9600, modeFilter: false),
        civLeg("IC-1275", 0x18, 9600, modeFilter: false),
        // Icom CI-V receivers (RX only)
        civLeg("IC-R10", 0x52, 9600, rxOnly: true),
        civLeg("IC-R20", 0x6C, 9600, rxOnly: true),
        civLeg("IC-R30", 0x9C, 9600, rxOnly: true),
        civLeg("IC-R7000", 0x08, 1200, rxOnly: true),
        civLeg("IC-R7100", 0x34, 9600, rxOnly: true),
        civLeg("IC-R8500", 0x4A, 9600, rxOnly: true),
        civLeg("IC-R8600", 0x96, 19200, rxOnly: true),
        civLeg("IC-R9000", 0x2A, 1200, rxOnly: true),
        civLeg("IC-R9500", 0x72, 19200, rxOnly: true),
        // Yaesu old binary (FT-817 family)
        yaesuLeg("FT-817", .yaesuBinary, 9600),
        yaesuLeg("FT-818", .yaesuBinary, 9600),
        yaesuLeg("FT-857", .yaesuBinary, 9600),
        yaesuLeg("FT-897", .yaesuBinary, 9600),
        yaesuLeg("FT-100", .yaesuFT100, 9600),
        yaesuLeg("VR-5000", .yaesuVR5000, 9600, rxOnly: true, canRead: false),
        // Kenwood all-mode base stations
        RadioSpec(id: "TS-711", name: "TS-711", family: .kenwoodBase, civAddr: 0, defaultBaud: 4800,
                  fullDuplex: false, rxOnly: false, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                  hasSatMode: false, satModeCmd: 0, satModeSub: 0, hasTone: false, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false),
        RadioSpec(id: "TS-811", name: "TS-811", family: .kenwoodBase, civAddr: 0, defaultBaud: 4800,
                  fullDuplex: false, rxOnly: false, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                  hasSatMode: false, satModeCmd: 0, satModeSub: 0, hasTone: false, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false),
        // Kenwood HF/6 m transceivers as a single leg (e.g. a 10 m uplink), RS-232 CAT
        // port via a BLE serial adapter. Base-family ASCII (FA/FB 11 digits, FR/FT split,
        // TX/RX); the TS-890/990 set the mode with OM0 (see `kenwoodModeOM`). Defaults:
        // TS-590S/SG 9600 baud, TS-890S/990S 115200 (set to match the radio's COM menu).
        kenwoodHF("TS-590", "TS-590S", 9600, tone: true),
        kenwoodHF("TS-590SG", "TS-590SG", 9600, tone: true),
        kenwoodHF("TS-890", "TS-890S", 115200, tone: false),
        kenwoodHF("TS-990", "TS-990S", 115200, tone: false),
        // Kenwood handhelds via the B.B. Link BLE adapter (all-mode receiver on band B)
        RadioSpec(id: "TH-D74", name: "TH-D74", family: .kenwoodHandheld, civAddr: 0, defaultBaud: 9600,
                  fullDuplex: false, rxOnly: true, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                  hasSatMode: false, satModeCmd: 0, satModeSub: 0, hasTone: false, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false),
        RadioSpec(id: "TH-D75", name: "TH-D75", family: .kenwoodHandheld, civAddr: 0, defaultBaud: 9600,
                  fullDuplex: false, rxOnly: true, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                  hasSatMode: false, satModeCmd: 0, satModeSub: 0, hasTone: false, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false),
    ]

    /// FlexRadio SmartSDR radios (FLEX-6000/8000 series, Aurora), driven over the LAN with
    /// the SmartSDR TCP/IP API. Treated as full duplex: a receive slice carries the
    /// downlink and a transmit slice the uplink (cross-band full duplex is switched on).
    static let flexRadios: [RadioSpec] = [
        flex("FLEX-6300"), flex("FLEX-6400"), flex("FLEX-6400M"), flex("FLEX-6500"),
        flex("FLEX-6600"), flex("FLEX-6600M"), flex("FLEX-6700"),
        flex("FLEX-8400"), flex("FLEX-8400M"), flex("FLEX-8600"), flex("FLEX-8600M"),
        flex("AU-510", name: "Aurora AU-510"), flex("AU-520", name: "Aurora AU-520"),
    ]

    /// Every radio, full-duplex first, FlexRadio last.
    static let all: [RadioSpec] = fullDuplex + mono + flexRadios

    /// Synthetic spec for a radio driven through a Hamlib `rigctld` server. Hamlib
    /// abstracts the actual rig, so there is no catalog entry — this stands in so
    /// the controller's per-link plumbing (which expects a `RadioSpec`) works. It
    /// is treated as full-duplex-capable (split VFO) and frequency-readable.
    static let rigctld = RadioSpec(id: "RIGCTLD", name: "rigctld", family: .rigctld, civAddr: 0, defaultBaud: 0,
                                   fullDuplex: true, rxOnly: false, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                                   hasSatMode: false, satModeCmd: 0, satModeSub: 0, hasTone: false, toneEncSub: 0,
                                   selMain: [], selSub: [], canAssignBand: false, wideFreq: false)

    static func spec(id: String) -> RadioSpec? {
        id == rigctld.id ? rigctld : all.first { $0.id == id }
    }

    // -- builders ----------------------------------------------------------
    private static func civ(_ name: String, _ addr: UInt8, _ baud: Int,
                            selMain: [UInt8], selSub: [UInt8], sat: Bool,
                            satCmd: UInt8 = 0, satSub: UInt8 = 0,
                            tone: Bool = false, toneSub: UInt8 = 0,
                            modeFilter: Bool = true, assignBand: Bool = false,
                            lan: Bool = false, bluetooth: Bool = false, fmNarrow: UInt8 = 0, cwFilter: Bool = false) -> RadioSpec {
        RadioSpec(id: name, name: name, family: .civ, civAddr: addr, defaultBaud: baud,
                  fullDuplex: true, rxOnly: false, hasLan: lan, hasBluetooth: bluetooth, canReadFreq: true, modeFilter: modeFilter,
                  hasSatMode: sat, satModeCmd: satCmd, satModeSub: satSub, hasTone: tone, toneEncSub: toneSub,
                  selMain: selMain, selSub: selSub, canAssignBand: assignBand, wideFreq: false,
                  fmNarrowFilter: fmNarrow, cwNeedsFilter: cwFilter)
    }
    private static func civLeg(_ name: String, _ addr: UInt8, _ baud: Int,
                               rxOnly: Bool = false, lan: Bool = false, bluetooth: Bool = false, wide: Bool = false,
                               modeFilter: Bool = true, canRead: Bool = true) -> RadioSpec {
        RadioSpec(id: name, name: name, family: .civ, civAddr: addr, defaultBaud: baud,
                  fullDuplex: false, rxOnly: rxOnly, hasLan: lan, hasBluetooth: bluetooth, canReadFreq: canRead, modeFilter: modeFilter,
                  hasSatMode: false, satModeCmd: 0, satModeSub: 0, hasTone: false, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: wide)
    }
    private static func kenwoodHF(_ id: String, _ name: String, _ baud: Int, tone: Bool) -> RadioSpec {
        RadioSpec(id: id, name: name, family: .kenwoodBase, civAddr: 0, defaultBaud: baud,
                  fullDuplex: false, rxOnly: false, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                  hasSatMode: false, satModeCmd: 0, satModeSub: 0, hasTone: tone, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false)
    }
    private static func flex(_ id: String, name: String? = nil) -> RadioSpec {
        RadioSpec(id: id, name: name ?? id, family: .flex, civAddr: 0, defaultBaud: 0,
                  fullDuplex: true, rxOnly: false, hasLan: false, hasBluetooth: false, canReadFreq: true, modeFilter: false,
                  hasSatMode: false, satModeCmd: 0, satModeSub: 0, hasTone: true, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false)
    }
    private static func yaesuLeg(_ name: String, _ family: RigFamily, _ baud: Int,
                                 rxOnly: Bool = false, canRead: Bool = true) -> RadioSpec {
        RadioSpec(id: name, name: name, family: family, civAddr: 0, defaultBaud: baud,
                  fullDuplex: false, rxOnly: rxOnly, hasLan: false, hasBluetooth: false, canReadFreq: canRead, modeFilter: false,
                  hasSatMode: false, satModeCmd: 0, satModeSub: 0, hasTone: false, toneEncSub: 0,
                  selMain: [], selSub: [], canAssignBand: false, wideFreq: false)
    }
}

extension RadioSpec {
    /// Whether the radio can run single-radio split (VFO A receive / VFO B transmit
    /// with SPLIT on) over CAT. Per model, from the radios' CI-V/CAT references and
    /// Hamlib (sources listed per family below). rigctld has its own split toggle.
    var supportsSplit: Bool {
        guard !rxOnly else { return false }
        switch family {
        case .civ:          return Self.civSplitModels.contains(id)
        case .yaesuBinary:  return !fullDuplex      // FT-817/818/857/897 (not FT-847: no CAT split)
        case .yaesuFT100:   return true             // split 01, absolute VFO select 05 (Hamlib ft100.c)
        case .kenwoodBase:  return true             // TS-2000 FR/FT; TS-790/711/811 FN + SP
        default:            return false            // FT-736R (no same-band duplex), VR-5000, handhelds
        }
    }

    /// Icoms with CI-V split (`0F 01`) and VFO A/B (`07 00`/`07 01`):
    /// - IC-705, IC-905, IC-9700, IC-7100: CI-V reference guides.
    /// - IC-7000, IC-706MKIIG: manual command tables; IC-706/MKII: Hamlib ic706.c.
    /// - IC-9100, IC-910H: split on the MAIN band only, satellite mode off (manuals).
    /// - IC-821H: manual pp.26/42.
    /// Excluded: IC-275/475/575/1275/271/471 have no CI-V split command (N1MM,
    /// Hamlib); IC-820H/IC-970 are unverified.
    static let civSplitModels: Set<String> = ["IC-705", "IC-905", "IC-9700", "IC-7100", "IC-7000",
                                              "IC-706", "IC-706MKII", "IC-706MKIIG",
                                              "IC-9100", "IC-910", "IC-821"]

    /// CI-V 0x25/0x26: set the *unselected* VFO's frequency/mode directly, so split
    /// Doppler never has to swap VFOs (which would briefly move the receiver, and is
    /// unsafe mid-transmission). Older rigs fall back to 07 01 … 07 00 swaps. The
    /// IC-9700 accepts them on MAIN in VFO mode with satellite mode off.
    var civUnselectedVFO: Bool { ["IC-705", "IC-905", "IC-9700"].contains(id) }
    /// IC-7100: 0x25/0x26 arrived with firmware E4 (v1.10), so it's probed at engage
    /// (Hamlib's `x25x26_possibly`) and falls back to VFO swaps on older firmware.
    var civUnselectedVFOMaybe: Bool { id == "IC-7100" }

    /// Whether the radio accepts CI-V PTT (`1C 00`). The IC-706 family, IC-820/821H,
    /// IC-970 and the IC-2xx/4xx/575/1275 generation have no 1C command, so they key
    /// by VOX/PTT line only.
    var civHasPTT: Bool {
        family == .civ && !["IC-706", "IC-706MKII", "IC-706MKIIG", "IC-820", "IC-821", "IC-970",
                             "IC-275", "IC-475", "IC-271", "IC-471", "IC-575", "IC-1275"].contains(id)
    }

    /// Kenwood split dialect: the TS-2000 and the TS-590/890/990 HF rigs use FR/FT
    /// (receive/transmit VFO); the TS-790/711/811 select the VFO with FN and switch
    /// split with SP.
    var kenwoodSplitFRFT: Bool { id == "TS-2000" || isKenwoodHF }
    /// The TS-590S/SG/890S/990S single-leg HF rigs.
    var isKenwoodHF: Bool { ["TS-590", "TS-590SG", "TS-890", "TS-990"].contains(id) }
    /// Kenwood mode command. The TS-990S sets the mode with `OM0<m>;` (main band) and has
    /// no `MD`; the TS-890S is sent both `OM0` and `MD` (it answers `?;` to whichever it
    /// doesn't take, which is harmless). Everything else uses `MD<m>;`. Mode digits
    /// 1–5 (LSB/USB/CW/FM/AM) are the same in both forms.
    var kenwoodModeOM: Bool { id == "TS-990" || id == "TS-890" }
    var kenwoodModeMD: Bool { id != "TS-990" }
    /// The radio's built-in keyer that sends text over CAT, or nil (`cwKeyerUnavailableReason`).
    /// Icom CI-V `17` (send CW message) on the CI-V reference guides' models; Kenwood `KY`
    /// on the TS-2000 and the TS-590S/SG/890S/990S. Older Icoms/Kenwoods, the Yaesu binary
    /// protocols, the handhelds and rigctld have no text keyer here.
    var cwKeyer: CWKeyerDialect? {
        guard !rxOnly else { return nil }
        switch family {
        case .civ: return Self.civCWKeyerModels.contains(id) ? .civ : nil
        case .kenwoodBase: return (id == "TS-2000" || isKenwoodHF) ? .kenwood : nil
        case .flex: return .flex
        default: return nil
        }
    }
    static let civCWKeyerModels: Set<String> = ["IC-705", "IC-905", "IC-9700", "IC-9100", "IC-7100"]

    /// Why this radio can't send CW text over CAT (nil when it can).
    var cwKeyerUnavailableReason: String? {
        if cwKeyer != nil { return nil }
        if rxOnly { return "\(name) is a receiver." }
        switch family {
        case .civ: return String(localized: "\(name) has no CI-V command for sending CW text (needs an IC-705, IC-905, IC-9700, IC-9100 or IC-7100).")
        case .kenwoodBase: return String(localized: "\(name) has no KY command for sending CW text (needs a TS-2000 or TS-590/890/990).")
        case .rigctld: return String(localized: "CW text sending over rigctld isn't supported.")
        default: return String(localized: "\(name)'s CAT protocol has no command for sending CW text.")
        }
    }

    /// Kenwood `KS` keyer speed range (WPM): the TS-2000 takes 10–60, the HF rigs 4–60.
    var kenwoodKeyerWPMRange: ClosedRange<Int> { id == "TS-2000" ? 10...60 : 4...60 }

    /// Kenwood `TN` numbering: the TS-590S/SG count from 00 = 67.0 Hz over a 42-tone
    /// list that includes 69.3 Hz; the TS-2000 counts from 01 over the 38 EIA tones.
    var kenwoodToneZeroBased: Bool { id == "TS-590" || id == "TS-590SG" }
}

/// How a radio's built-in keyer takes CW text over CAT.
enum CWKeyerDialect: Sendable {
    /// Icom CI-V `17` (≤ 30 characters per frame, `17 FF` stops), speed `14 0C`.
    case civ
    /// Kenwood `KY` (24 characters per command, `KY;` reports buffer full), speed `KS`.
    case kenwood
    /// FlexRadio SmartSDR CWX: `cwx send "<text>"` (30 characters per command here),
    /// `cwx clear` stops, speed `cwx wpm`.
    case flex
}

// MARK: - Roles / transport

/// Which leg(s) a radio drives.
enum RigRole: String, Codable, Sendable, CaseIterable, Identifiable {
    case both       // one full-duplex radio: uplink + downlink (MAIN/SUB)
    case downlink   // receive leg only
    case uplink     // transmit leg only
    var id: String { rawValue }
    var label: String {
        switch self { case .both: String(localized: "Uplink + downlink"); case .downlink: String(localized: "Downlink only"); case .uplink: String(localized: "Uplink only") }
    }
}

/// How the app reaches the radio.
enum CATTransportKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case ble        // BLE UART adapter (CoreBluetooth)
    case bleicom    // ICOM rigs with native BT
    case network    // Icom RS-BA1 over Wi-Fi
    case rigctld    // Hamlib rigctld server over TCP
    case flex       // FlexRadio SmartSDR TCP/IP API over the LAN
    var id: String { rawValue }
    var label: String {
        switch self {
        case .ble: String(localized: "BLE serial adapter")
        case .bleicom: String(localized: "Icom built-in BT")
        case .network: String(localized: "Icom network (Wi-Fi)")
        case .rigctld: String(localized: "Hamlib rigctld (network)")
        case .flex: String(localized: "FlexRadio SmartSDR (LAN)")
        }
    }
}

/// One configured radio.
struct RigSlot: Codable, Sendable, Equatable {
    var enabled = false
    var radioID = ""                 // RadioSpec.id
    var role: RigRole = .both
    var transport: CATTransportKind = .ble
    var bleIdentifier = ""           // CBPeripheral.identifier UUID string
    var bleName = ""
    var host = ""                    // network host/IP
    var port = 50001
    var username = ""                // Icom Network User1 (password in Keychain)
    var civAddrOverride = 0          // 0 = use radio default
    var baudOverride = 0             // 0 = use radio default (informational; BLE adapters set their own baud)
    /// Single-radio split: VFO A receives the downlink and VFO B transmits the uplink
    /// with the radio's SPLIT on, each Doppler-tracked. For same-band / same-frequency
    /// birds (packet digipeaters, ISS APRS) and plain non-satellite transceivers.
    /// Half duplex: the radio can't hear the satellite while transmitting.
    var splitVFO = false
    /// FlexRadio: the slice (0 = A) carrying the downlink / uplink; -1 = automatic (adopt
    /// the radio's slices — the transmit slice for the uplink — and create any missing one).
    var flexRxSlice = -1
    var flexTxSlice = -1
    /// FlexRadio receive / transmit antenna to set on those slices ("" = leave as set).
    var flexRxAntenna = ""
    var flexTxAntenna = ""
    /// FlexRadio: the SmartSDR/Maestro station to bind to ("" = the first one found).
    var flexStation = ""

    /// The driving radio spec. For a rigctld link there is no catalog radio —
    /// Hamlib abstracts it — so return the synthetic rigctld spec.
    var spec: RadioSpec? { transport == .rigctld ? RadioCatalog.rigctld : RadioCatalog.spec(id: radioID) }
}

/// Live Doppler tune mode (the Home rig card's selector). Changes take effect on the next
/// tick without reconnecting: it only gates which legs the loop writes.
enum CATTuneMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case full           // both legs; One True Rule follows the downlink (when Follow radio tuning is on)
    case fullUplink     // both legs; One True Rule follows the uplink dial
    case downlinkOnly   // Doppler on the downlink only — the uplink is left to the operator
    case uplinkOnly     // Doppler on the uplink only — the downlink is left to the operator
    /// RX isofrequency (opt-in, `CATTuning.isoDoppler`): the downlink dial stays parked like
    /// `uplinkOnly`, and the uplink is set so your own signal comes back on that parked
    /// dial all pass (`IsoDoppler`). Ineligible transponders run as `uplinkOnly`.
    case isoRX
    case hold           // no Doppler writes at all (radio left where it is)
    var id: String { rawValue }
    var label: String {
        switch self {
        case .full: String(localized: "Full (follow downlink)")
        case .fullUplink: String(localized: "Full (follow uplink)")
        case .downlinkOnly: String(localized: "Downlink only")
        case .uplinkOnly: String(localized: "Uplink only")
        case .isoRX: String(localized: "RX isofrequency")
        case .hold: String(localized: "Hold")
        }
    }
    var shortLabel: String {
        switch self {
        case .full: String(localized: "Full ↓"); case .fullUplink: String(localized: "Full ↑"); case .downlinkOnly: String(localized: "DL only")
        case .uplinkOnly: String(localized: "UL only"); case .isoRX: String(localized: "ISO"); case .hold: String(localized: "Hold")
        }
    }
    var drivesDownlink: Bool { self == .full || self == .fullUplink || self == .downlinkOnly }
    var drivesUplink: Bool { self == .full || self == .fullUplink || self == .uplinkOnly || self == .isoRX }
}

/// Persisted CAT configuration. Slot 0 is the primary/downlink radio; slot 1 is
/// the uplink radio in a two-radio station.
struct CATConfig: Codable, Sendable, Equatable {
    var enabled = false
    var twoRadios = false            // false = single radio (slot 0), true = dual
    var slots: [RigSlot] = [RigSlot(), RigSlot()]
    var tuning = CATTuning()

    var isConfigured: Bool {
        guard enabled else { return false }
        guard let s = slots.first, s.enabled else { return false }
        // A rigctld link needs only a host; a catalog radio needs a model.
        if s.transport == .rigctld { return !s.host.isEmpty }
        return !s.radioID.isEmpty
    }

    /// The slowest configured serial rate (BLE UART adapter links only — Icom Wi-Fi,
    /// Icom built-in Bluetooth and rigctld aren't baud-limited), or nil if none.
    var slowestSerialBaud: Int? {
        var active = [slots[0]]
        if twoRadios, slots.count > 1, slots[1].enabled { active.append(slots[1]) }
        let bauds = active.compactMap { slot -> Int? in
            guard slot.transport == .ble, let spec = slot.spec else { return nil }
            return slot.baudOverride > 0 ? slot.baudOverride : spec.defaultBaud
        }
        return bauds.min()
    }

    /// Soft floor on the Doppler update period for slow serial links, so each tick's
    /// frames (and any read-back) fit before the next one: ≤4800 baud → 1000 ms,
    /// ≤9600 → 500 ms. 0 = no floor.
    var serialRateFloorMs: Int {
        guard let baud = slowestSerialBaud, baud > 0 else { return 0 }
        if baud <= 2400 { return 1500 }
        if baud <= 4800 { return 1000 }
        if baud <= 9600 { return 500 }
        return 0
    }

    /// The update period the loop actually runs at.
    var effectiveUpdateMs: Int { max(100, tuning.updateMs, serialRateFloorMs) }
}

/// All Doppler/tuning options, ported from CardSat settings.h.
struct CATTuning: Codable, Sendable, Equatable {
    var trackDoppler = true          // run the Doppler tuning loop
    var updateMs = 500               // CAT/Doppler update period
    var commandDelayMs = 70          // pause after each CAT frame
    var mainIsUplink = true          // VFO_MAIN_UP_SUB_DOWN default
    var satMode = false              // command the rig's own satellite mode
    var assignBands = false          // legacy, unused: the IC-9100/9700 MAIN/SUB exchange is automatic; kept so saved configs decode
    var fmDeadbandHz = 300           // FM write deadband
    var linearDeadbandHz = 20        // SSB/CW write deadband (tight for FT4/CW tracking)
    var narrowFM = true              // command narrow FM (FM-N) on FM satellites (they're narrow-band)
    var linearCW = false             // operate linear transponders in CW (both legs) instead of SSB
    /// CW on the uplink only: a linear transponder's uplink leg goes to CW while the
    /// downlink stays in its sideband (USB/LSB), for sending CW and hearing it in SSB.
    /// Off restores the uplink's sideband. Ignored while `linearCW` (both legs CW) is on.
    var cwUplink = false
    /// The CW pitch (Hz) the operator hears on an SSB downlink with `cwUplink`: the CW
    /// carrier is offset this far through the transponder so the returned signal sits at
    /// this tone instead of zero beat.
    var cwPitchHz = 600
    var leadMs = 100                 // predictive-lead atop the auto interval-centering
    var calDownlinkHz = 0            // extra global downlink oscillator trim
    var calUplinkHz = 0              // extra global uplink oscillator trim
    var xvtrDownlinkHz: Int64 = 0    // downlink transverter LO (real - this = rig IF)
    var xvtrUplinkHz: Int64 = 0      // uplink transverter LO
    var uplinkToneHz = 0.0           // CTCSS (PL) on the FM uplink; 0 = off
    var passbandOffsetHz = 0.0       // linear-transponder passband offset
    // "One True Rule" read-back: follow the operator's dial on one leg and keep
    // the other leg mapped through the transponder. Downlink is the usual master.
    /// On by default (1.2): with it off, every Doppler write overwrote a turned dial.
    var followRadio = true
    var followLeg: RigRole = .downlink
    // After the operator moves the dial, pause CAT Doppler on the followed leg briefly so
    // reads settle before we resume tracking (a short window — much tighter than the
    // ~800/2500 ms desktop trackers use — since a phone loop is faster and operators expect
    // snappy resume). Uplink gets a little longer so a quick dial nudge isn't fought mid-QSO.
    var followSettleMs = 250
    var followUplinkResumeMs = 700
    // rigctld: for a full-duplex single radio (role .both), track uplink on the
    // split/TX VFO (rigctl `S 1 VFOB` + `I`/`X`). Turn off for backends without a
    // usable split.
    var rigctldUseSplit = true
    /// Split VFO on radios that must swap VFOs to reach VFO B (older Icoms, the
    /// FT-817 family, FT-100): each uplink write briefly moves the receiver, so the
    /// uplink only retunes once it has drifted this far (at least the normal deadband).
    var splitUplinkDeadbandHz = 500
    /// Per-satellite uplink CTCSS override, keyed by NORAD ID (as a string). 0 = Off;
    /// no entry = the built-in table, then `uplinkToneHz`. See `SatelliteTones`.
    var satelliteToneHz: [String: Double] = [:]
    /// Live tune mode (Home rig card). Migrated from follow-uplink for older configs.
    var tuneMode: CATTuneMode = .full
    /// Retune CAT straight away when the selected satellite changes during an engaged
    /// pass. Off = keep tuning the engaged satellite and ask on the rig card first.
    /// Automatic switching always moves CAT.
    var followSelection = false
    /// rigctld full duplex in VFO mode (`V VFOA`/`V VFOB` + `F`/`M`, like CardSat and
    /// gpredict). Off = the older split method (`S 1 VFOB` + `I`/`X`). On for new configs;
    /// a saved config without the key decodes to off (see `init(from:)`).
    var rigctldVFOMode = true
    /// Offer the RX isofrequency tune mode (`CATTuneMode.isoRX`). Off by default. Turning it
    /// off doesn't clear a saved ISO choice: it runs as "Uplink only" until this is back on.
    var isoDoppler = false
    /// Moon (EME) radio target: the band frequency the operator works (Hz, real RF).
    var emeFrequencyHz: Int64 = 144_120_000
    /// Moon (EME) radio target: which leg stays on the entered frequency.
    var emeDoppler: EMEDopplerMode = .ownEcho
    /// Moon (EME) radio target: the mode on both legs (CW or USB).
    var emeMode: RigMode = .cw

    /// The tune mode the loop runs: a saved ISO choice runs as "Uplink only" (fixed
    /// downlink) while the RX isofrequency option is off. `tuneMode` itself is untouched,
    /// so the choice comes back when the option is turned on again.
    var effectiveTuneMode: CATTuneMode {
        tuneMode == .isoRX && !isoDoppler ? .uplinkOnly : tuneMode
    }

    /// The uplink leg's mode is CW on a linear transponder (both legs with `linearCW`, or
    /// just the uplink with `cwUplink`). `digital` = a digital client holds the DATA
    /// sub-mode on this transponder (FT4 keeps SSB).
    func cwOnUplink(linear: Bool, digital: Bool) -> Bool {
        linear && !digital && (linearCW || cwUplink)
    }

    /// The uplink offset (Hz, before Doppler) that puts a CW carrier sent with `cwUplink`
    /// at `cwPitchHz` in the SSB downlink receiver: a USB receiver hears a carrier above
    /// its dial, LSB below; an inverting transponder flips the uplink direction. 0 when
    /// both legs are CW (the CW receiver supplies the pitch) or the downlink isn't SSB.
    func cwUplinkOffsetHz(downlink: RigMode, invert: Bool) -> Int64 {
        guard cwUplink, !linearCW, downlink == .usb || downlink == .lsb else { return 0 }
        let pitch = Int64(max(0, min(2000, cwPitchHz)))
        let towardTone: Int64 = downlink == .usb ? pitch : -pitch
        return invert ? -towardTone : towardTone
    }

    /// Whether the One True Rule read-back runs in the current tune mode.
    var followActive: Bool {
        switch tuneMode {
        case .full: return followRadio
        case .fullUplink: return true
        default: return false
        }
    }
    /// The leg the One True Rule follows in the current tune mode.
    var effectiveFollowLeg: RigRole { tuneMode == .fullUplink ? .uplink : .downlink }
}

// MARK: - Per-satellite uplink tone

/// Uplink CTCSS for FM satellites. Resolution: the operator's per-satellite override →
/// the built-in table → the global `CATTuning.uplinkToneHz`, so a station that relied on
/// the global setting keeps it for every bird not listed here.
enum SatelliteTones {
    struct Entry {
        let norad: UInt
        let toneHz: Double
        /// Only apply to a transponder whose uplink is within 10 kHz of this (Hz), for
        /// birds with several FM uplinks (the ISS voice repeater needs 67 Hz, APRS
        /// doesn't). nil = every uplink of the satellite.
        var uplinkHz: Int64? = nil
    }
    /// Only tones that are well established for active FM repeaters.
    static let builtIn: [Entry] = [
        Entry(norad: 27607, toneHz: 67.0),                            // SO-50 (SaudiSat-1C)
        Entry(norad: 43017, toneHz: 67.0),                            // AO-91 (Fox-1B)
        Entry(norad: 43678, toneHz: 141.3),                           // PO-101 (Diwata-2)
        Entry(norad: 25544, toneHz: 67.0, uplinkHz: 145_990_000),     // ISS cross-band repeater
    ]

    enum Source: String { case override = "your setting", builtIn = "built-in", global = "global setting" }

    static func builtInTone(norad: UInt, uplinkHz: Int64) -> Double? {
        builtIn.first { e in
            guard e.norad == norad else { return false }
            guard let want = e.uplinkHz else { return true }
            return uplinkHz > 0 && abs(uplinkHz - want) <= 10_000
        }?.toneHz
    }

    /// The tone (0 = off) for a satellite/transponder uplink, and where it came from.
    static func resolve(norad: UInt, uplinkHz: Int64, tuning: CATTuning) -> (hz: Double, source: Source) {
        if let o = tuning.satelliteToneHz[String(norad)] { return (max(0, o), .override) }
        if let b = builtInTone(norad: norad, uplinkHz: uplinkHz) { return (b, .builtIn) }
        return (tuning.uplinkToneHz, .global)
    }
}

// MARK: - CTCSS

// MARK: - Tolerant Codable
//
// Decode each field with a default fallback so ADDING fields in a later release
// never fails to decode a saved config (Swift's synthesized Codable throws on a
// missing key). This keeps a user's rig setup across upgrades.

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ type: T.Type, _ key: Key, _ def: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? def
    }
}

extension RigSlot {
    enum CK: String, CodingKey {
        case enabled, radioID, role, transport, bleIdentifier, bleName, host, port, username, civAddrOverride, baudOverride
        case splitVFO
        case flexRxSlice, flexTxSlice, flexRxAntenna, flexTxAntenna, flexStation
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CK.self)
        var s = RigSlot()
        s.enabled = c.value(Bool.self, .enabled, s.enabled)
        s.radioID = c.value(String.self, .radioID, s.radioID)
        s.role = c.value(RigRole.self, .role, s.role)
        s.transport = c.value(CATTransportKind.self, .transport, s.transport)
        s.bleIdentifier = c.value(String.self, .bleIdentifier, s.bleIdentifier)
        s.bleName = c.value(String.self, .bleName, s.bleName)
        s.host = c.value(String.self, .host, s.host)
        s.port = c.value(Int.self, .port, s.port)
        s.username = c.value(String.self, .username, s.username)
        s.civAddrOverride = c.value(Int.self, .civAddrOverride, s.civAddrOverride)
        s.baudOverride = c.value(Int.self, .baudOverride, s.baudOverride)
        s.splitVFO = c.value(Bool.self, .splitVFO, s.splitVFO)
        s.flexRxSlice = c.value(Int.self, .flexRxSlice, s.flexRxSlice)
        s.flexTxSlice = c.value(Int.self, .flexTxSlice, s.flexTxSlice)
        s.flexRxAntenna = c.value(String.self, .flexRxAntenna, s.flexRxAntenna)
        s.flexTxAntenna = c.value(String.self, .flexTxAntenna, s.flexTxAntenna)
        s.flexStation = c.value(String.self, .flexStation, s.flexStation)
        self = s
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CK.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(radioID, forKey: .radioID)
        try c.encode(role, forKey: .role)
        try c.encode(transport, forKey: .transport)
        try c.encode(bleIdentifier, forKey: .bleIdentifier)
        try c.encode(bleName, forKey: .bleName)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(username, forKey: .username)
        try c.encode(civAddrOverride, forKey: .civAddrOverride)
        try c.encode(baudOverride, forKey: .baudOverride)
        try c.encode(splitVFO, forKey: .splitVFO)
        try c.encode(flexRxSlice, forKey: .flexRxSlice)
        try c.encode(flexTxSlice, forKey: .flexTxSlice)
        try c.encode(flexRxAntenna, forKey: .flexRxAntenna)
        try c.encode(flexTxAntenna, forKey: .flexTxAntenna)
        try c.encode(flexStation, forKey: .flexStation)
    }
}

extension CATTuning {
    enum CK: String, CodingKey {
        case trackDoppler, updateMs, commandDelayMs, mainIsUplink, satMode, assignBands
        case fmDeadbandHz, linearDeadbandHz, narrowFM, leadMs, calDownlinkHz, calUplinkHz
        case xvtrDownlinkHz, xvtrUplinkHz, uplinkToneHz, passbandOffsetHz, followRadio, followLeg
        case followSettleMs, followUplinkResumeMs, rigctldUseSplit, splitUplinkDeadbandHz
        case satelliteToneHz, linearCW, tuneMode, followSelection, rigctldVFOMode
        case cwUplink, cwPitchHz
        case isoDoppler, emeFrequencyHz, emeDoppler, emeMode
        case followDefaultOn
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CK.self)
        var t = CATTuning()
        t.trackDoppler = c.value(Bool.self, .trackDoppler, t.trackDoppler)
        t.updateMs = c.value(Int.self, .updateMs, t.updateMs)
        t.commandDelayMs = c.value(Int.self, .commandDelayMs, t.commandDelayMs)
        t.mainIsUplink = c.value(Bool.self, .mainIsUplink, t.mainIsUplink)
        t.satMode = c.value(Bool.self, .satMode, t.satMode)
        t.assignBands = c.value(Bool.self, .assignBands, t.assignBands)
        t.fmDeadbandHz = c.value(Int.self, .fmDeadbandHz, t.fmDeadbandHz)
        t.linearDeadbandHz = c.value(Int.self, .linearDeadbandHz, t.linearDeadbandHz)
        t.narrowFM = c.value(Bool.self, .narrowFM, t.narrowFM)
        t.leadMs = c.value(Int.self, .leadMs, t.leadMs)
        t.calDownlinkHz = c.value(Int.self, .calDownlinkHz, t.calDownlinkHz)
        t.calUplinkHz = c.value(Int.self, .calUplinkHz, t.calUplinkHz)
        t.xvtrDownlinkHz = c.value(Int64.self, .xvtrDownlinkHz, t.xvtrDownlinkHz)
        t.xvtrUplinkHz = c.value(Int64.self, .xvtrUplinkHz, t.xvtrUplinkHz)
        t.uplinkToneHz = c.value(Double.self, .uplinkToneHz, t.uplinkToneHz)
        t.passbandOffsetHz = c.value(Double.self, .passbandOffsetHz, t.passbandOffsetHz)
        t.followRadio = c.value(Bool.self, .followRadio, t.followRadio)
        // 1.2 turned dial following on by default. A config saved before that carries the
        // old default (off), so it's switched on once; a later explicit "off" is kept.
        if !c.value(Bool.self, .followDefaultOn, false) { t.followRadio = true }
        t.followLeg = c.value(RigRole.self, .followLeg, t.followLeg)
        t.followSettleMs = c.value(Int.self, .followSettleMs, t.followSettleMs)
        t.followUplinkResumeMs = c.value(Int.self, .followUplinkResumeMs, t.followUplinkResumeMs)
        t.rigctldUseSplit = c.value(Bool.self, .rigctldUseSplit, t.rigctldUseSplit)
        t.splitUplinkDeadbandHz = c.value(Int.self, .splitUplinkDeadbandHz, t.splitUplinkDeadbandHz)
        t.satelliteToneHz = c.value([String: Double].self, .satelliteToneHz, t.satelliteToneHz)
        t.linearCW = c.value(Bool.self, .linearCW, t.linearCW)
        t.cwUplink = c.value(Bool.self, .cwUplink, t.cwUplink)
        t.cwPitchHz = c.value(Int.self, .cwPitchHz, t.cwPitchHz)
        t.isoDoppler = c.value(Bool.self, .isoDoppler, t.isoDoppler)
        t.emeFrequencyHz = c.value(Int64.self, .emeFrequencyHz, t.emeFrequencyHz)
        t.emeDoppler = c.value(EMEDopplerMode.self, .emeDoppler, t.emeDoppler)
        t.emeMode = c.value(RigMode.self, .emeMode, t.emeMode)
        // A config saved before the tune mode existed keeps its follow-uplink choice.
        let legacyMode: CATTuneMode = (t.followRadio && t.followLeg == .uplink) ? .fullUplink : .full
        t.tuneMode = c.value(CATTuneMode.self, .tuneMode, legacyMode)
        t.followSelection = c.value(Bool.self, .followSelection, t.followSelection)
        // A config saved before VFO mode existed ran the split method: keep it (missing →
        // false). Only a brand-new config (no saved CAT config) starts in VFO mode.
        t.rigctldVFOMode = c.value(Bool.self, .rigctldVFOMode, false)
        self = t
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CK.self)
        try c.encode(trackDoppler, forKey: .trackDoppler)
        try c.encode(updateMs, forKey: .updateMs)
        try c.encode(commandDelayMs, forKey: .commandDelayMs)
        try c.encode(mainIsUplink, forKey: .mainIsUplink)
        try c.encode(satMode, forKey: .satMode)
        try c.encode(assignBands, forKey: .assignBands)
        try c.encode(fmDeadbandHz, forKey: .fmDeadbandHz)
        try c.encode(linearDeadbandHz, forKey: .linearDeadbandHz)
        try c.encode(narrowFM, forKey: .narrowFM)
        try c.encode(leadMs, forKey: .leadMs)
        try c.encode(calDownlinkHz, forKey: .calDownlinkHz)
        try c.encode(calUplinkHz, forKey: .calUplinkHz)
        try c.encode(xvtrDownlinkHz, forKey: .xvtrDownlinkHz)
        try c.encode(xvtrUplinkHz, forKey: .xvtrUplinkHz)
        try c.encode(uplinkToneHz, forKey: .uplinkToneHz)
        try c.encode(passbandOffsetHz, forKey: .passbandOffsetHz)
        try c.encode(followRadio, forKey: .followRadio)
        try c.encode(true, forKey: .followDefaultOn)
        try c.encode(followLeg, forKey: .followLeg)
        try c.encode(followSettleMs, forKey: .followSettleMs)
        try c.encode(followUplinkResumeMs, forKey: .followUplinkResumeMs)
        try c.encode(rigctldUseSplit, forKey: .rigctldUseSplit)
        try c.encode(splitUplinkDeadbandHz, forKey: .splitUplinkDeadbandHz)
        try c.encode(satelliteToneHz, forKey: .satelliteToneHz)
        try c.encode(linearCW, forKey: .linearCW)
        try c.encode(cwUplink, forKey: .cwUplink)
        try c.encode(cwPitchHz, forKey: .cwPitchHz)
        try c.encode(isoDoppler, forKey: .isoDoppler)
        try c.encode(emeFrequencyHz, forKey: .emeFrequencyHz)
        try c.encode(emeDoppler, forKey: .emeDoppler)
        try c.encode(emeMode, forKey: .emeMode)
        try c.encode(tuneMode, forKey: .tuneMode)
        try c.encode(followSelection, forKey: .followSelection)
        try c.encode(rigctldVFOMode, forKey: .rigctldVFOMode)
    }
}

extension CATConfig {
    enum CK: String, CodingKey { case enabled, twoRadios, slots, tuning }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CK.self)
        var cfg = CATConfig()
        cfg.enabled = c.value(Bool.self, .enabled, cfg.enabled)
        cfg.twoRadios = c.value(Bool.self, .twoRadios, cfg.twoRadios)
        cfg.slots = c.value([RigSlot].self, .slots, cfg.slots)
        if cfg.slots.count < 2 { cfg.slots += Array(repeating: RigSlot(), count: 2 - cfg.slots.count) }
        cfg.tuning = c.value(CATTuning.self, .tuning, cfg.tuning)
        // A saved config without tuning predates rigctld VFO mode too (legacy split).
        if !c.contains(.tuning) { cfg.tuning.rigctldVFOMode = false }
        self = cfg
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CK.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(twoRadios, forKey: .twoRadios)
        try c.encode(slots, forKey: .slots)
        try c.encode(tuning, forKey: .tuning)
    }
}

enum CTCSS {
    /// The 39-tone list (standard 38 EIA tones plus 69.3 Hz), in tenths of Hz, ascending —
    /// the order the Yaesu FT-847 code table (`ft847CTCSS`) is aligned to. The Kenwood tone
    /// number uses `kenwoodTenths` (38 tones, no 69.3 Hz) instead — see below.
    static let tenths: [Int] = [
        670, 693, 719, 744, 770, 797, 825, 854, 885, 915,
        948, 974, 1000, 1035, 1072, 1109, 1148, 1188, 1230, 1273,
        1318, 1365, 1413, 1462, 1514, 1567, 1622, 1679, 1738, 1799,
        1862, 1928, 2035, 2107, 2181, 2257, 2336, 2418, 2503
    ]

    /// Nearest standard tone index for a frequency, or nil if none within ~1 Hz.
    static func index(hz: Double) -> Int? {
        guard hz > 0 else { return nil }
        let target = Int((hz * 10).rounded())
        var best = -1, bestErr = 9999
        for (i, t) in tenths.enumerated() {
            let e = abs(t - target)
            if e < bestErr { bestErr = e; best = i }
        }
        return bestErr <= 10 ? best : nil
    }

    static let availableHz: [Double] = tenths.map { Double($0) / 10.0 }

    /// The Kenwood TS-2000/790 `TN`/`CN` tone list — the standard 38 EIA tones, which do
    /// NOT include 69.3 Hz. The shared 39-tone list above carries 69.3 Hz (index 1) for the
    /// Yaesu code table; using that list's index for the Kenwood tone *number* shifted every
    /// tone at/above 71.9 Hz by one (e.g. 141.3 Hz was commanded as the next tone up), so the
    /// wrong sub-audible tone went out on FM uplinks. Matches Hamlib's ts2000_ctcss_list.
    static let kenwoodTenths: [Int] = tenths.filter { $0 != 693 }

    /// 1-based Kenwood `TN`/`CN` tone number for a frequency (nearest within ~1 Hz), or nil.
    static func kenwoodIndex(hz: Double) -> Int? {
        guard hz > 0 else { return nil }
        let target = Int((hz * 10).rounded())
        var best = -1, bestErr = 9999
        for (i, t) in kenwoodTenths.enumerated() {
            let e = abs(t - target)
            if e < bestErr { bestErr = e; best = i }
        }
        return bestErr <= 10 ? best + 1 : nil
    }

    /// The TS-590S/SG `TN` list: 00 = 67.0 Hz, the 38 EIA tones plus 69.3, 206.5, 229.1
    /// and 254.1 Hz (the radio's last entry, 1750 Hz, isn't CTCSS and is left out).
    static let kenwood42Tenths: [Int] = [
        670, 693, 719, 744, 770, 797, 825, 854, 885, 915,
        948, 974, 1000, 1035, 1072, 1109, 1148, 1188, 1230, 1273,
        1318, 1365, 1413, 1462, 1514, 1567, 1622, 1679, 1738, 1799,
        1862, 1928, 2035, 2065, 2107, 2181, 2257, 2291, 2336, 2418,
        2503, 2541
    ]

    /// 0-based TS-590 `TN` tone number for a frequency (nearest within ~1 Hz), or nil.
    static func kenwood42Index(hz: Double) -> Int? {
        guard hz > 0 else { return nil }
        let target = Int((hz * 10).rounded())
        var best = -1, bestErr = 9999
        for (i, t) in kenwood42Tenths.enumerated() {
            let e = abs(t - target)
            if e < bestErr { bestErr = e; best = i }
        }
        return bestErr <= 10 ? best : nil
    }
}

// MARK: - PTT authority

/// Who has the transmitter keyed (or is keying it). One owner holds the lease at a time.
enum PTTOwner: String, CaseIterable, Sendable {
    case ft4, tune, packet, voice, network
    /// The radio's own CW keyer sending text over CAT (`CWKeyer`). It never sends a PTT
    /// frame: the keyer keys the radio itself (break-in), so the lease is a claim only
    /// (`PTTAuthority.claim`) that keeps FT4, packet and voice off the transmitter.
    case cw

    var label: String {
        switch self {
        case .ft4: "FT4"
        case .tune: String(localized: "FT4 Tune")
        case .packet: String(localized: "packet")
        case .voice: String(localized: "remote voice")
        case .network: String(localized: "a network (rigctld) client")
        case .cw: String(localized: "the CW keyer")
        }
    }

    /// Longest this owner may keep the transmitter keyed before the authority unkeys it.
    /// A backstop above the owner's own limit: an FT4 burst ≈ 5 s, Tune 10 s, the packet
    /// watchdog ≤ 60 s, remote voice and a rigctld client 3 min.
    var maxKeySeconds: TimeInterval {
        switch self {
        case .ft4: 30
        case .tune: 20
        case .packet: 65
        case .voice, .network: 190
        // A long macro at slow speed or a live-keyboard session (the lease is renewed
        // between messages, so this caps one continuous run of sending).
        case .cw: 180
        }
    }

    /// Whether a key survives the app going to the background. FT4 and packet are
    /// operator-started sessions built to keep running — and transmitting (the FT4
    /// sequence, packet beacons and acks) — with the screen locked. Nobody can hold the
    /// talk button, tap Tune or watch a network client's key from the background.
    var continuesInBackground: Bool { self == .ft4 || self == .packet }
}

/// One grant of the transmitter. `generation` is unique per grant, so a stale lease (one
/// released, timed out or replaced since) can never key or unkey someone else's transmission.
struct PTTLease: Equatable, Sendable {
    let owner: PTTOwner
    let generation: Int
}

/// The single authority over the uplink radio's CAT PTT. Every key and unkey goes through
/// it, in request order, one at a time (FIFO), so an unkey is never overtaken by a key
/// requested before it. Releasing a lease cancels its key if that hasn't gone out yet (or
/// stops it mid-way, between the split/FT-847 pre-key steps and the key frame); if the key
/// frame already went out, the release's unkey follows it. A keyed lease is unkeyed by the
/// authority itself after its owner's maximum key time (never more than
/// `globalMaxKeySeconds`). The radio I/O, the sleep and the timer are injected (`Port`),
/// so the ordering is testable without a radio.
@MainActor
final class PTTAuthority {
    enum KeyOutcome: Sendable {
        /// The key frame went out.
        case keyed
        /// Nothing was keyed (no link, refused, or released before the key frame).
        case notSent
        /// The key frame was attempted but the send failed: the radio may have keyed.
        case failed
    }

    struct Port {
        /// Key the radio. `stillWanted` turns false once the grant is released; check it
        /// before the key frame (and inside any pre-key wait) and return `.notSent` then.
        var key: @MainActor (_ stillWanted: @escaping @MainActor () -> Bool) async -> KeyOutcome
        /// Unkey the radio. True when the unkey frame was sent.
        var unkey: @MainActor () async -> Bool
        var sleep: @MainActor (_ ms: Int) async -> Void
        /// Run `action` on the main actor after `seconds` (the max-key-time timer).
        var schedule: @MainActor (_ seconds: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) -> Void
        var log: @MainActor (String) -> Void = { _ in }
    }

    /// No owner keeps the transmitter keyed longer than this.
    static let globalMaxKeySeconds: TimeInterval = 240

    private struct Grant {
        let lease: PTTLease
        var keyed: Bool
        let maxKey: TimeInterval
        /// False for a claim (`claim`): no PTT frame was sent, so its own release sends none.
        var keysRadio = true
    }
    private enum Op {
        case key(generation: Int, CheckedContinuation<PTTLease?, Never>)
        case unkey
    }

    private let port: Port
    private var grant: Grant?
    private var generation = 0
    private var queue: [(id: Int, op: Op)] = []
    private var draining = false
    private var lastOpID = 0
    private var completedOpID = 0
    private var unkeyResults: [Int: Bool] = [:]
    /// A key frame went out (or may have) and no unkey has been sent since.
    private(set) var keyFrameOut = false
    /// Sticky: an unkey on a disconnect or link drop couldn't be confirmed while the radio
    /// may have been keyed (or a key frame was still unanswered at teardown). Cleared only
    /// by a confirmed unkey (`confirmUnkeyAfterReconnect`).
    private(set) var unkeyUnconfirmed = false
    /// While `keyFrameOut` outlives its grant (an unkey that failed), the max-key timer
    /// retries the unkey every this many seconds, up to `unkeyRetryLimit` times.
    static let unkeyRetrySeconds: TimeInterval = 5
    static let unkeyRetryLimit = 60

    /// Called when the authority takes a lease away from its owner (`releaseAll`: max key
    /// time, disconnect, link drop, background, Stop all), so the owner can stop its audio
    /// and clear its UI. Not called for an owner's own release.
    var onForcedRelease: ((PTTLease, String) -> Void)?

    init(port: Port) { self.port = port }

    /// The owner holding (or keying) the transmitter, if any.
    var holder: PTTOwner? { grant?.lease.owner }
    /// True while a granted key is on the air.
    var isKeyed: Bool { grant?.keyed ?? false }
    /// True when the radio may be transmitting because of us: a grant is held or pending,
    /// or a key frame went out without a successful unkey since.
    var mayBeKeyed: Bool { grant != nil || keyFrameOut }
    /// Whether `lease` is the current grant (pending or keyed).
    func holds(_ lease: PTTLease?) -> Bool { lease != nil && grant?.lease == lease }

    /// Ask for the transmitter and key it. Returns the lease once the key frame is out, or
    /// nil when it's held by another grant, the radio refused or couldn't be keyed, or the
    /// grant was released before the key went out.
    func acquire(_ owner: PTTOwner, maxKeySeconds: TimeInterval? = nil) async -> PTTLease? {
        if let held = grant {
            port.log("PTT: \(owner.label) refused — the transmitter is in use by \(held.lease.owner.label)")
            return nil
        }
        generation += 1
        let lease = PTTLease(owner: owner, generation: generation)
        grant = Grant(lease: lease, keyed: false,
                      maxKey: min(maxKeySeconds ?? owner.maxKeySeconds, Self.globalMaxKeySeconds))
        let granted = await withCheckedContinuation { c in
            _ = enqueue(.key(generation: lease.generation, c))
        }
        // The key landed, but the grant may have been taken away (`releaseAll`) between the
        // key finishing and this task resuming. The owner never stored it, so its
        // forced-release handler had nothing to stop: report a refusal instead.
        return confirmed(granted)
    }

    /// Take the transmitter without keying it: for an owner whose radio keys itself (the
    /// CW keyer over CAT, with break-in). Granted at once when nobody holds it (nil
    /// otherwise). It counts as keyed (other owners are refused, the max-key timer runs, a
    /// forced release tells the owner), but releasing it sends no unkey frame of its own
    /// unless an earlier key frame is still unanswered.
    func claim(_ owner: PTTOwner, maxKeySeconds: TimeInterval? = nil) -> PTTLease? {
        if let held = grant {
            port.log("PTT: \(owner.label) refused — the transmitter is in use by \(held.lease.owner.label)")
            return nil
        }
        generation += 1
        let lease = PTTLease(owner: owner, generation: generation)
        let g = Grant(lease: lease, keyed: true,
                      maxKey: min(maxKeySeconds ?? owner.maxKeySeconds, Self.globalMaxKeySeconds), keysRadio: false)
        grant = g
        armMaxKeyTimer(g)
        port.log("PTT: \(owner.label) claimed the transmitter (no PTT frame)")
        return lease
    }

    /// `lease` if it's still the current grant, else nil. Owners pass every lease they get
    /// through this (after any await) before storing it or starting audio.
    func confirmed(_ lease: PTTLease?) -> PTTLease? { holds(lease) ? lease : nil }

    /// Give a lease back: unkey (after its key, if that's still in flight) or cancel a key
    /// that hasn't gone out. A stale lease is ignored, so a late release can never drop
    /// someone else's key. Returns the unkey's operation id (see `waitFor`).
    @discardableResult
    func release(_ lease: PTTLease?) -> Int? {
        guard let lease, let held = grant, held.lease == lease else { return nil }
        grant = nil
        port.log("PTT: \(lease.owner.label) released")
        // A claim keyed nothing: only chase an earlier key frame that's still unanswered.
        if !held.keysRadio, !keyFrameOut { return nil }
        return enqueue(.unkey)
    }

    /// Release whatever any of `owners` holds, a key still in flight included (for a stop
    /// that doesn't know whether its key landed). Another owner's grant is left alone. With
    /// `unkeyIfIdle`, an unkey is also sent when nobody holds the transmitter.
    @discardableResult
    func release(owners: Set<PTTOwner>, unkeyIfIdle: Bool = false) -> Int? {
        if let held = grant {
            guard owners.contains(held.lease.owner) else { return nil }
            return release(held.lease)
        }
        return unkeyIfIdle ? enqueue(.unkey) : nil
    }

    /// Take the transmitter away from whoever holds it (telling the owner through
    /// `onForcedRelease`) and unkey. With `forceUnkey` the unkey is sent even when nothing
    /// is held. Returns the unkey's operation id, if one was queued.
    @discardableResult
    func releaseAll(reason: String, forceUnkey: Bool = false) -> Int? {
        let held = grant
        grant = nil
        guard held != nil || forceUnkey || keyFrameOut else { return nil }
        let id = enqueue(.unkey)
        if let held {
            port.log("PTT: \(held.lease.owner.label) unkeyed — \(reason)")
            onForcedRelease?(held.lease, reason)
        }
        return id
    }

    /// The app went to the background: release a grant whose owner can't continue there
    /// (see `PTTOwner.continuesInBackground`).
    @discardableResult
    func releaseForBackground() -> Int? {
        guard let held = grant, !held.lease.owner.continuesInBackground else { return nil }
        return releaseAll(reason: String(localized: "OrbitDeck went to the background"))
    }

    // MARK: Disconnect / reconnect

    /// Disconnect or link drop: take every grant away (a key in flight too) and queue an
    /// unconditional unkey. Pass the result to `finishShutdownUnkey` once the links are
    /// still open but before they close.
    func beginShutdownUnkey(reason: String) -> (op: Int?, mayBeKeyed: Bool) {
        let mayBeKeyed = self.mayBeKeyed
        return (releaseAll(reason: reason, forceUnkey: true), mayBeKeyed)
    }

    /// Wait (bounded) for the shutdown unkey. Returns false when it couldn't be confirmed
    /// while the radio may have been keyed; that sets `unkeyUnconfirmed`, so the next
    /// connection sends a PTT-off before anything else.
    func finishShutdownUnkey(_ started: (op: Int?, mayBeKeyed: Bool), timeoutMs: Int) async -> Bool {
        let sent = await waitFor(started.op, timeoutMs: timeoutMs)
        if (!sent && started.mayBeKeyed) || keyFrameOut { unkeyUnconfirmed = true }
        return sent || !started.mayBeKeyed
    }

    /// The links are being torn down: a key frame still unanswered by an unkey means the
    /// radio may be latched in transmit, so the next connection must unkey it.
    func noteTeardown() {
        if keyFrameOut { unkeyUnconfirmed = true }
    }

    /// After a (re)connect, before the Doppler loop starts: if an unkey was never confirmed,
    /// send a PTT-off now. True when there was nothing to do or the unkey went out (the
    /// flag is cleared only then).
    func confirmUnkeyAfterReconnect(timeoutMs: Int) async -> Bool {
        guard unkeyUnconfirmed else { return true }
        port.log("PTT: sending the unconfirmed unkey on the new connection")
        let op = releaseAll(reason: String(localized: "reconnected after an unconfirmed unkey"), forceUnkey: true)
        guard await waitFor(op, timeoutMs: timeoutMs) else { return false }
        unkeyUnconfirmed = false
        return true
    }

    /// Wait up to `timeoutMs` for operation `id` (from a release) to finish. True when it
    /// finished and, for an unkey, the frame was sent; true for nil (nothing was queued).
    func waitFor(_ id: Int?, timeoutMs: Int) async -> Bool {
        guard let id else { return true }
        var waited = 0
        while completedOpID < id, waited < timeoutMs { await port.sleep(20); waited += 20 }
        guard completedOpID >= id else { return false }
        return unkeyResults[id] ?? true
    }

    // MARK: Serial execution

    private func enqueue(_ op: Op) -> Int {
        lastOpID += 1
        queue.append((lastOpID, op))
        if !draining {
            draining = true
            Task { await self.drain() }
        }
        return lastOpID
    }

    private func drain() async {
        while !queue.isEmpty {
            let (id, op) = queue.removeFirst()
            switch op {
            case .key(let gen, let c):
                c.resume(returning: await runKey(gen))
            case .unkey:
                let sent = await port.unkey()
                if sent { keyFrameOut = false } else { port.log("PTT: unkey could not be sent") }
                unkeyResults[id] = sent
                unkeyResults = unkeyResults.filter { $0.key > id - 32 }
            }
            completedOpID = id
        }
        draining = false
    }

    private func runKey(_ gen: Int) async -> PTTLease? {
        // Released (or replaced) before its turn: the key never goes out.
        guard grant?.lease.generation == gen else { return nil }
        let outcome = await port.key { [weak self] in self?.grant?.lease.generation == gen }
        if outcome != .notSent { keyFrameOut = true }
        let current = grant?.lease.generation == gen
        if outcome == .keyed, current, var g = grant {
            g.keyed = true
            grant = g
            armMaxKeyTimer(g)
            return g.lease
        }
        // Not keyed — or released while keying, in which case that release's unkey is
        // already queued behind this key.
        if current {
            grant = nil
            if outcome == .failed { _ = enqueue(.unkey) }   // the key frame may have gone out
        }
        return nil
    }

    private func armMaxKeyTimer(_ g: Grant) {
        let lease = g.lease
        let limit = g.maxKey
        port.schedule(limit) { [weak self] in
            guard let self else { return }
            if self.grant?.lease == lease, self.grant?.keyed == true {
                let s = Int(limit)
                let text = s < 60 ? String(localized: "\(s) s") : (s % 60 == 0 ? String(localized: "\(s / 60) min") : String(localized: "\(s / 60) min \(s % 60) s"))
                self.releaseAll(reason: String(localized: "keyed for \(text) (maximum key time)"))
            } else if self.grant == nil, self.keyFrameOut {
                // Released, but its unkey never went out (e.g. the link was down): the
                // backstop keeps trying rather than trusting the grant alone.
                self.retryUnkey(attempt: 1)
            }
        }
    }

    /// Send another unkey while a key frame is unanswered and nobody holds the transmitter
    /// (a new grant brings its own timer), then check again a little later.
    private func retryUnkey(attempt: Int) {
        guard grant == nil, keyFrameOut, attempt <= Self.unkeyRetryLimit else { return }
        port.log("PTT: unkey unconfirmed — retrying (\(attempt))")
        _ = enqueue(.unkey)
        port.schedule(Self.unkeyRetrySeconds) { [weak self] in self?.retryUnkey(attempt: attempt + 1) }
    }
}

// MARK: - RX isofrequency Doppler

/// RX isofrequency (`CATTuneMode.isoRX`): the downlink dial stays parked — no Doppler on
/// receive, exactly like "Uplink only" — and the uplink is placed so your own signal
/// returns on that parked dial all pass. The parked dial implies a satellite-frame
/// downlink (the dial corrected by the range rate); that maps through the transponder
/// (same direction, or opposite on an inverting one) to the satellite-frame uplink, which
/// is then pre-corrected for the uplink Doppler.
///
/// Both halves of the uplink computation use the TX range rate — the rate at the instant
/// the TX write takes effect, CAT lead included — so the prediction is self-consistent.
/// The RX rate (now) answers only "what satellite frequency am I hearing" (the passband
/// indicator).
enum IsoDoppler {
    /// Mode words that mark a data or machine mode (or a one-way transmitter): never
    /// isofrequency, even when the database lists a sideband for the row (an FT4/FT8
    /// segment is "USB" in SatNOGS).
    private static let dataTokens = ["FT4", "FT8", "WSJT", "JT65", "Q65", "PSK", "MFSK", "FSK", "MSK", "RTTY",
                                     "DATA", "DIGI", "LORA", "OFDM", "SSTV", "SSDV", "APRS", "AFSK", "PACKET",
                                     "AX.25", "AX25", "G3RUH", "DUV", "BEACON", "TELEMETRY", "TLM"]

    /// Whether a transponder can run isofrequency: a linear transponder with an uplink,
    /// both legs USB/LSB/CW, no data mode (and no digital client holding the DATA sub-mode),
    /// and separate uplink and downlink passbands (never a same-frequency digipeater).
    /// Anything else runs as "Uplink only".
    static func eligible(_ tp: TransponderRecord, downlink: RigMode, uplink: RigMode, digital: Bool) -> Bool {
        guard !digital, tp.isLinear, tp.downlinkCenter > 0, tp.uplinkCenter > 0 else { return false }
        let voice: Set<RigMode> = [.usb, .lsb, .cw]
        guard voice.contains(downlink), voice.contains(uplink) else { return false }
        // Same frequency or overlapping passbands (a digipeater, a same-band repeater).
        let dlLo = tp.downlinkLow, dlHi = max(tp.downlinkLow, tp.downlinkHigh)
        let ulLo = tp.uplinkLow, ulHi = max(tp.uplinkLow, tp.uplinkHigh)
        guard tp.uplinkCenter != tp.downlinkCenter, ulHi < dlLo || ulLo > dlHi else { return false }
        let text = "\(tp.mode) \(tp.uplinkMode ?? "") \(tp.description) \(tp.type)".uppercased()
        return !dataTokens.contains { text.contains($0) }
    }

    private static func beta(_ rangeRateKmS: Double) -> Double {
        rangeRateKmS * 1000 / OrbitPredictor.speedOfLightMS
    }

    /// The satellite-frame downlink heard on a (real, calibrated) receive dial at a range
    /// rate: inverts `OrbitPredictor.dopplerFrequencies`' rx = f·(1 − β) + cal.
    static func heardDownlinkHz(dialHz: Double, rangeRateKmS: Double, downlinkCalibrationHz: Double = 0) -> Double {
        (dialHz - downlinkCalibrationHz) / (1 - beta(rangeRateKmS))
    }

    /// The satellite-frame uplink that comes out at a satellite-frame downlink.
    static func satelliteUplinkHz(forDownlinkHz dl: Double, _ tp: TransponderRecord) -> Double {
        let d = dl - Double(tp.downlinkCenter)
        return Double(tp.uplinkCenter) + (tp.invert ? -d : d)
    }

    /// The uplink dial (real RF) that returns your signal on `parkedRxHz`. `uplinkExtraHz`
    /// is added in the satellite frame (the CW uplink pitch offset), so a CW carrier comes
    /// back that far from the parked SSB dial — the tone you hear.
    static func uplinkDialHz(parkedRxHz: Int64, _ tp: TransponderRecord, txRangeRateKmS: Double,
                             downlinkCalibrationHz: Double = 0, uplinkCalibrationHz: Double = 0,
                             uplinkExtraHz: Int64 = 0) -> Int64 {
        let dlSat = heardDownlinkHz(dialHz: Double(parkedRxHz), rangeRateKmS: txRangeRateKmS,
                                    downlinkCalibrationHz: downlinkCalibrationHz)
        let ulSat = satelliteUplinkHz(forDownlinkHz: dlSat, tp) + Double(uplinkExtraHz)
        return Int64((ulSat / (1 - beta(txRangeRateKmS)) + uplinkCalibrationHz).rounded())
    }
}

/// One tick's Doppler targets (real RF, before any transverter LO).
struct DopplerTargets: Equatable, Sendable {
    var rx: Int64
    var tx: Int64
    /// The tune mode the loop runs this tick (ISO falls back to "Uplink only").
    var mode: CATTuneMode
    /// True when RX isofrequency is in effect (the uplink follows the parked RX).
    var iso: Bool
    /// ISO only: where the parked RX sits in the passband (heard satellite downlink −
    /// downlink center, at the RX range rate) — the passband indicator.
    var heardOffsetHz: Double? = nil
}

/// Protections for tuning the passband on the radio's own dial (One True Rule), kept
/// apart from the radio I/O so they can be tested. Each Doppler tick reads the followed
/// leg's dial and compares it with what OrbitDeck last wrote there.
enum DialFollowGuard {
    /// A read within this long of our own write may still show the frequency the radio
    /// had before it (slow CAT, BLE buffering): don't read anything into it.
    static let postWriteSettle: TimeInterval = 0.35
    /// For this long after a write, a read that matches the frequency *before* the write
    /// is a late echo of it, not the operator turning the dial back.
    static let lateEchoWindow: TimeInterval = 1.0
    /// Missed or implausible reads in a row during which the followed leg is held rather
    /// than written (a failed poll mustn't overwrite a dial the operator just turned).
    static let maxHeldMisses = 3

    /// The smallest dial move treated as the operator tuning: just above the radios'
    /// read-back rounding (10 Hz on Yaesu/Kenwood CAT; 5 kHz FM channel steps on the
    /// Kenwood TH-D7x handhelds), far below any real knob turn. Any smaller difference
    /// is rounding, and Doppler keeps writing.
    static func toleranceHz(fm: Bool, handheld: Bool) -> Int64 {
        if handheld { return fm ? 2_600 : 30 }
        return fm ? 250 : 15
    }

    enum Verdict: Equatable {
        /// The dial is where we left it: keep tracking.
        case still
        /// The operator moved the dial by this many Hz: fold it into the passband
        /// offset and leave the dial alone this tick.
        case moved(Int64)
        /// Can't tell (too soon after our write, or a late echo): hold this leg this tick.
        case ignore
    }

    static func classify(observed: Int64, lastSent: Int64, previousSent: Int64, sinceWrite: TimeInterval,
                         tolerance: Int64) -> Verdict {
        guard lastSent != 0 else { return .ignore }
        if sinceWrite < postWriteSettle { return .ignore }
        let delta = observed - lastSent
        if abs(delta) < tolerance { return .still }
        if previousSent != 0, sinceWrite < lateEchoWindow, abs(observed - previousSent) < tolerance { return .ignore }
        return .moved(delta)
    }
}

/// Doppler write thresholds per tick, kept apart from the radio I/O so they can be tested.
enum DopplerWriteGate {
    /// When one leg is written, the other goes out too once it has drifted this far, so
    /// both legs sit on the same point of the Doppler curve (matches OscarWatch-Tracker's
    /// companion-leg rule) instead of each waiting for its own, coarser deadband.
    static let companionHz: Int64 = 10

    /// The slew (Hz/s) the adaptive deadband reacts to: the faster of the legs this tick
    /// actually drives. On a U/v bird the 435 MHz uplink slews ~3× faster than the
    /// 145 MHz downlink, so watching the downlink alone left the uplink on the coarse
    /// deadband near TCA.
    static func slew(rxHzPerSec: Double, txHzPerSec: Double, mode: CATTuneMode, hasUplink: Bool) -> Double {
        max(mode.drivesDownlink ? rxHzPerSec : 0, mode.drivesUplink && hasUplink ? txHzPerSec : 0)
    }

    /// The adaptive deadband: the base value at slew ≤ 15 Hz/s, ramping down to
    /// max(25 Hz, base/2) — never above the base — at slew ≥ 35 Hz/s.
    static func adaptiveDeadband(base: Int64, slewHzPerSec: Double) -> Int64 {
        let baseDb = Double(base)
        let floorDb = min(baseDb, max(25.0, baseDb / 2.0))
        let ramp = min(1.0, max(0.0, (slewHzPerSec - 15.0) / 20.0))
        return Int64(baseDb - (baseDb - floorDb) * ramp)
    }

    /// Per-leg thresholds for this tick: each leg uses the deadband, dropping to
    /// `companionHz` when the other leg is due (or a deferred uplink write is pending).
    /// `uplinkDeadband` is what actually triggers an uplink write (wider on split rigs
    /// that swap VFOs); pass `drivesUplink: false` when the uplink is only written around
    /// transmissions (FT-847 hold), so a never-written uplink can't keep the downlink busy.
    static func thresholds(deadband: Int64, uplinkDeadband: Int64? = nil, rxDeltaHz: Int64, txDeltaHz: Int64,
                           drivesDownlink: Bool, drivesUplink: Bool, uplinkDeferred: Bool) -> (rx: Int64, tx: Int64) {
        let rxDue = drivesDownlink && abs(rxDeltaHz) >= deadband
        let txDue = drivesUplink && abs(txDeltaHz) >= max(deadband, uplinkDeadband ?? deadband)
        let companion = min(deadband, companionHz)
        return (rx: txDue ? companion : deadband,
                tx: rxDue || uplinkDeferred ? companion : deadband)
    }
}

/// The Doppler loop's target computation, kept apart from the radio I/O so the
/// strategies can be checked without a radio.
enum DopplerPlanner {
    /// - Parameters:
    ///   - uplinkExtraHz: the CW uplink pitch offset (satellite frame).
    ///   - txRangeRateKmS: range rate at the (lead-corrected) write instant; the normal
    ///     strategies use it for both legs.
    ///   - rxRangeRateKmS: range rate now — ISO's heard-frequency indicator only.
    ///   - parkedRxHz: ISO only, the receive dial (real RF) as read back from the radio
    ///     (or last known). nil = unknown: the normal downlink target stands in for it.
    static func targets(tuning: CATTuning, tp: TransponderRecord, downlinkMode: RigMode, uplinkMode: RigMode,
                        digital: Bool, uplinkExtraHz: Int64 = 0, txRangeRateKmS: Double, rxRangeRateKmS: Double,
                        parkedRxHz: Int64?, downlinkCalibrationHz: Double, uplinkCalibrationHz: Double) -> DopplerTargets {
        let offset = tp.isLinear ? Int64(tuning.passbandOffsetHz.rounded()) : 0
        let downlink = tp.downlinkCenter + offset
        let uplink: Int64 = {
            let u = tp.uplinkCenter
            guard tp.isLinear, u > 0 else { return u }
            return (tp.invert ? u - offset : u + offset) + uplinkExtraHz
        }()
        let corrected = OrbitPredictor.dopplerFrequencies(downlinkHz: downlink, uplinkHz: uplink,
                                                          rangeRateKmS: txRangeRateKmS,
                                                          downlinkCalibrationHz: downlinkCalibrationHz,
                                                          uplinkCalibrationHz: uplinkCalibrationHz)
        let mode = tuning.effectiveTuneMode
        guard mode == .isoRX else { return DopplerTargets(rx: corrected.rx, tx: corrected.tx, mode: mode, iso: false) }
        guard IsoDoppler.eligible(tp, downlink: downlinkMode, uplink: uplinkMode, digital: digital) else {
            return DopplerTargets(rx: corrected.rx, tx: corrected.tx, mode: .uplinkOnly, iso: false)
        }
        let parked = parkedRxHz ?? corrected.rx
        let tx = IsoDoppler.uplinkDialHz(parkedRxHz: parked, tp, txRangeRateKmS: txRangeRateKmS,
                                         downlinkCalibrationHz: downlinkCalibrationHz,
                                         uplinkCalibrationHz: uplinkCalibrationHz, uplinkExtraHz: uplinkExtraHz)
        let heard = IsoDoppler.heardDownlinkHz(dialHz: Double(parked), rangeRateKmS: rxRangeRateKmS,
                                               downlinkCalibrationHz: downlinkCalibrationHz)
        return DopplerTargets(rx: parked, tx: tx, mode: .isoRX, iso: true,
                              heardOffsetHz: heard - Double(tp.downlinkCenter))
    }
}

// MARK: - Moon (EME) radio target

/// Which leg stays on the entered frequency when the radio tracks the Moon.
enum EMEDopplerMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// TX on the entered frequency; RX follows your own echo (two-way Doppler).
    case ownEcho
    /// RX on the entered frequency; TX pre-corrected so your echo lands on it.
    case fixedRX
    var id: String { rawValue }
    var label: String {
        switch self {
        case .ownEcho: String(localized: "Own echo")
        case .fixedRX: String(localized: "Fixed RX")
        }
    }
}

/// EME (Moon bounce) Doppler for own echoes. The echo comes back at
/// f_rx = f_tx · (1 − 2ṙ/c), with ṙ the topocentric Moon range rate (+ = receding), so a
/// rising Moon (approaching) shifts the echo up and a setting Moon shifts it down.
enum MoonEME {
    /// Topocentric Moon range rate (km/s, + = receding): a central difference of the
    /// topocentric range (with parallax) over `span` seconds.
    static func rangeRateKmS(site: ObserverSite, at date: Date, span: TimeInterval = 1) -> Double {
        let h = max(0.1, span) / 2
        let r0 = FeatureEngine.moonTopocentricRangeKm(site: site, at: date.addingTimeInterval(-h))
        let r1 = FeatureEngine.moonTopocentricRangeKm(site: site, at: date.addingTimeInterval(h))
        return (r1 - r0) / (2 * h)
    }

    private static func factor(_ rangeRateKmS: Double) -> Double {
        1 - 2 * rangeRateKmS * 1000 / OrbitPredictor.speedOfLightMS
    }

    /// The echo frequency of a signal sent at `txHz`.
    static func echoHz(txHz: Double, rangeRateKmS: Double) -> Double {
        txHz * factor(rangeRateKmS)
    }

    /// The two-way echo shift (Hz) at `frequencyHz`: echo − sent.
    static func echoDopplerHz(frequencyHz: Double, rangeRateKmS: Double) -> Double {
        echoHz(txHz: frequencyHz, rangeRateKmS: rangeRateKmS) - frequencyHz
    }

    /// RX and TX dials (real RF) for the band frequency entered by the operator.
    static func dials(frequencyHz: Int64, rangeRateKmS: Double, mode: EMEDopplerMode) -> (rx: Int64, tx: Int64) {
        let f = Double(frequencyHz)
        switch mode {
        case .ownEcho:
            return (Int64(echoHz(txHz: f, rangeRateKmS: rangeRateKmS).rounded()), frequencyHz)
        case .fixedRX:
            return (frequencyHz, Int64((f / factor(rangeRateKmS)).rounded()))
        }
    }

    /// A stand-in transponder for the radio layout: TX and RX on one frequency, so a
    /// single radio runs split VFO (or the FT-847 transmit hold), as for a same-band bird.
    static func transponder(frequencyHz: Int64, mode: RigMode) -> TransponderRecord {
        TransponderRecord(id: "moon-eme", description: "Moon (EME)", downlinkLow: frequencyHz, downlinkHigh: frequencyHz,
                          uplinkLow: frequencyHz, uplinkHigh: frequencyHz, mode: mode.label, invert: false,
                          type: "EME", baud: 0, service: "Amateur")
    }

    /// Common EME working frequencies (Hz) for the band presets.
    static let bandPresets: [(label: String, hz: Int64)] = [
        ("144.120", 144_120_000), ("432.050", 432_050_000), ("1296.050", 1_296_050_000)
    ]
}

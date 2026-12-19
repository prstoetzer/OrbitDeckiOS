import Foundation

// ===========================================================================
//  ADIF.swift — ADIF 3.1.7 import/export for the QSO log
//
//  Field mapping ported from CardSat (exportAdif in app.cpp): satellite QSOs use
//  PROP_MODE=SAT, uplink → FREQ/BAND, downlink → FREQ_RX/BAND_RX, and multiple
//  worked grids → VUCC_GRIDS. General export uses the compact ADIF date/time
//  (YYYYMMDD / HHMMSS); the LoTW .tq8 builds its own text-date records separately.
// ===========================================================================

enum ADIF {

    /// ADIF/LoTW band label for a frequency in MHz (uppercase, per LoTW examples).
    static func band(mhz: Double) -> String {
        switch mhz {
        case 28...29.7:     return "10M"
        case 50...54:       return "6M"
        case 144...148:     return "2M"
        case 222...225:     return "1.25M"
        case 420...450:     return "70CM"
        case 902...928:     return "33CM"
        case 1240...1300:   return "23CM"
        case 2300...2450:   return "13CM"
        case 3300...3500:   return "9CM"
        case 5650...5925:   return "6CM"
        case 10000...10500: return "3CM"
        default:            return ""
        }
    }

    /// The satellite-mode letter for a frequency in MHz (the AMSAT/ADIF convention):
    /// H 15 m, A 10 m, V 2 m, U 70 cm, L 23 cm, S 13 cm, C 6 cm, X 3 cm, K 1.2 cm.
    static func satBandLetter(mhz: Double) -> String? {
        switch mhz {
        case 21...21.45:    return "H"
        case 28...29.7:     return "A"
        case 144...148:     return "V"
        case 420...450:     return "U"
        case 1240...1300:   return "L"
        case 2300...2450:   return "S"
        case 5650...5925:   return "C"
        case 10000...10500: return "X"
        case 24000...24250: return "K"
        default:            return nil
        }
    }

    /// ADIF SAT_MODE derived from the uplink and downlink frequencies, written as
    /// uplink/downlink letters ("V/U" = 2 m up, 70 cm down; "U/V"; "L/S"; QO-100 "S/X"),
    /// or "" when either frequency is missing or outside the satellite bands.
    static func satMode(ulHz: Int64, dlHz: Int64) -> String {
        guard ulHz > 0, dlHz > 0,
              let up = satBandLetter(mhz: Double(ulHz) / 1e6),
              let down = satBandLetter(mhz: Double(dlHz) / 1e6) else { return "" }
        return "\(up)/\(down)"
    }

    // MARK: Export

    static func export(_ records: [QSORecord]) -> String {
        var out = "OrbitDeck ADIF export\n"
        out += field("ADIF_VER", "3.1.7")
        out += field("PROGRAMID", "OrbitDeck")
        out += "<EOH>\n"
        for q in records { out += record(q) }
        return out
    }

    private static func record(_ q: QSORecord) -> String {
        let (date, time) = compactDateTime(q.utc)
        let dlM = Double(q.dlHz) / 1e6, ulM = Double(q.ulHz) / 1e6
        var r = ""
        r += field("CALL", q.call)
        r += field("QSO_DATE", date)
        r += field("TIME_ON", time)
        // FT4/JS8 are SUBMODEs of MFSK in ADIF (FT8 is its own MODE). Emitting a bare
        // MODE=FT4 is invalid ADIF and mis-imports into Cloudlog/Wavelog.
        let (adifMode, adifSub) = Self.adifMode(q.mode)
        r += field("MODE", adifMode)
        if let adifSub { r += field("SUBMODE", adifSub) }
        if !q.sat.isEmpty { r += field("SAT_NAME", LoTWSatName.resolve(q.sat)) }
        r += field("PROP_MODE", "SAT")
        r += field("SAT_MODE", q.effectiveSatMode)
        if ulM > 0 { r += field("FREQ", String(format: "%.4f", ulM)); r += field("BAND", band(mhz: ulM)) }
        if dlM > 0 { r += field("FREQ_RX", String(format: "%.4f", dlM)); r += field("BAND_RX", band(mhz: dlM)) }
        if !q.rstSent.isEmpty { r += field("RST_SENT", q.rstSent) }
        if !q.rstRcvd.isEmpty { r += field("RST_RCVD", q.rstRcvd) }
        let grids = q.gridList
        if let first = grids.first { r += field("GRIDSQUARE", first) }
        if grids.count > 1 { r += field("VUCC_GRIDS", grids.joined(separator: ",")) }
        if !q.myGrid.isEmpty { r += field("MY_GRIDSQUARE", q.myGrid) }
        if !q.myCall.isEmpty { r += field("STATION_CALLSIGN", q.myCall) }
        if !q.name.isEmpty { r += field("NAME", q.name) }
        if let dxcc = q.dxcc { r += field("DXCC", String(dxcc)) }
        if !q.country.isEmpty { r += field("COUNTRY", q.country) }
        if !q.state.isEmpty { r += field("STATE", q.state) }
        if q.lotwConfirmed { r += field("LOTW_QSL_RCVD", "Y") }
        // Award references (ADIF 3.1.4+ POTA, SOTA and WWFF fields).
        r += field("MY_POTA_REF", q.myPotaRef)
        r += field("MY_SOTA_REF", q.mySotaRef)
        r += field("MY_WWFF_REF", q.myWwffRef)
        r += field("POTA_REF", q.potaRef)
        r += field("SOTA_REF", q.sotaRef)
        r += field("WWFF_REF", q.wwffRef)
        // ADIF has no per-leg mode fields, so cross-mode legs go in app-defined
        // fields (MODE above stays the primary). Only explicitly set legs are written.
        if let up = q.uplinkMode, !up.isEmpty { r += field(Self.appUplinkMode, up) }
        if let down = q.downlinkMode, !down.isEmpty { r += field(Self.appDownlinkMode, down) }
        if !q.notes.isEmpty { r += field("COMMENT", q.notes) }
        r += "<EOR>\n"
        return r
    }

    /// App-defined ADIF fields (APP_{PROGRAMID}_{FIELD}) for the per-leg modes.
    static let appUplinkMode = "APP_ORBITDECK_UPLINK_MODE"
    static let appDownlinkMode = "APP_ORBITDECK_DOWNLINK_MODE"

    /// Canonical ADIF (MODE, SUBMODE?) for a stored mode string. FT4 and JS8 are
    /// SUBMODEs of MFSK; FT8 is a top-level MODE; everything else passes through.
    static func adifMode(_ mode: String) -> (String, String?) {
        switch mode.uppercased() {
        case "FT4": return ("MFSK", "FT4")
        case "JS8": return ("MFSK", "JS8")
        default:    return (mode, nil)
        }
    }

    /// `<NAME:len>value` — the ADIF field primitive (length is byte count).
    static func field(_ name: String, _ value: String) -> String {
        guard !value.isEmpty else { return "" }
        return "<\(name):\(value.utf8.count)>\(value) "
    }

    private static func compactDateTime(_ date: Date) -> (String, String) {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let d = String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        let t = String(format: "%02d%02d%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        return (d, t)
    }

    // MARK: Import

    /// Parse an ADIF document into QSO records (best-effort; unknown fields ignored).
    /// Works on UTF-8 bytes: an ADIF length is a byte count (as `field` writes it), so a
    /// non-ASCII value (a name, a comment) must be sliced by bytes, not characters.
    static func parse(_ text: String) -> [QSORecord] {
        let bytes = Array(text.utf8)
        let n = bytes.count
        let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">")

        func tagText(_ a: Int, _ b: Int) -> String {
            String(decoding: bytes[a..<b], as: UTF8.self).lowercased()
        }
        // Skip the header (everything up to and including <EOH>).
        var i = 0
        if let eoh = firstTag("eoh", in: bytes) { i = eoh }

        var records: [QSORecord] = []
        var fields: [String: String] = [:]
        func flush() {
            guard !fields.isEmpty else { return }
            records.append(recordFrom(fields))
            fields.removeAll()
        }

        while i < n {
            guard bytes[i] == lt else { i += 1; continue }
            guard let close = bytes[(i + 1)...].firstIndex(of: gt) else { break }
            let tag = tagText(i + 1, close)
            if tag == "eor" { flush(); i = close + 1; continue }
            if tag == "eoh" { i = close + 1; continue }
            let parts = tag.split(separator: ":")
            guard parts.count >= 2, let len = Int(parts[1]), len >= 0 else { i = close + 1; continue }
            let valStart = close + 1
            // Overflow-safe: compare against the bytes left instead of adding (a hostile
            // `<CALL:9223372036854775807>` would overflow `valStart + len`). A length past
            // the end is clamped to the rest of the file rather than skipping the field, so
            // a file truncated mid-value still keeps what it has (and parsing ends there).
            let valEnd = len > n - valStart ? n : valStart + len
            fields[String(parts[0])] = String(decoding: bytes[valStart..<valEnd], as: UTF8.self)
            i = valEnd
        }
        flush()
        return records
    }

    /// Byte offset just past the first `<name>` tag (case-insensitive), or nil.
    private static func firstTag(_ name: String, in bytes: [UInt8]) -> Int? {
        let pattern = Array("<\(name)>".utf8)
        guard bytes.count >= pattern.count else { return nil }
        func lower(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? b + 32 : b }
        for start in 0...(bytes.count - pattern.count) {
            var ok = true
            for k in 0..<pattern.count where lower(bytes[start + k]) != pattern[k] { ok = false; break }
            if ok { return start + pattern.count }
        }
        return nil
    }

    private static func recordFrom(_ f: [String: String]) -> QSORecord {
        var q = QSORecord(utc: parseDateTime(date: f["qso_date"], time: f["time_on"]))
        // Calls are stored uppercase (as the editor saves them), so opening and saving an
        // imported QSO unchanged doesn't look like a call edit and clear its upload flags.
        q.call = (f["call"] ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        // Collapse MFSK + SUBMODE (FT4/JS8) back to the stored standalone mode.
        let m = (f["mode"] ?? "SSB").uppercased()
        let sub = (f["submode"] ?? "").uppercased()
        q.mode = (m == "MFSK" && !sub.isEmpty) ? sub : m
        q.sat = f["sat_name"] ?? ""
        if let hz = f["freq"].flatMap(hertz) { q.ulHz = hz }
        if let hz = f["freq_rx"].flatMap(hertz) { q.dlHz = hz }
        q.rstSent = f["rst_sent"] ?? ""
        q.rstRcvd = f["rst_rcvd"] ?? ""
        q.grid = f["vucc_grids"] ?? f["gridsquare"] ?? ""
        q.myGrid = f["my_gridsquare"] ?? ""
        q.myCall = (f["station_callsign"] ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        q.notes = f["comment"] ?? ""
        q.name = f["name"] ?? ""
        q.dxcc = f["dxcc"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        q.country = f["country"] ?? ""
        q.state = (f["state"] ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        // Y = confirmed, V = verified (used for an award) — both count as confirmed.
        q.lotwConfirmed = ["Y", "V"].contains((f["lotw_qsl_rcvd"] ?? "").trimmingCharacters(in: .whitespaces).uppercased())
        q.uplinkMode = f[appUplinkMode.lowercased()].flatMap { $0.isEmpty ? nil : $0.uppercased() }
        q.downlinkMode = f[appDownlinkMode.lowercased()].flatMap { $0.isEmpty ? nil : $0.uppercased() }
        // Kept only when it differs from what the frequencies give, so re-exporting a
        // file this app wrote doesn't freeze a derived mode the operator can't see.
        let satMode = (f["sat_mode"] ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        q.satMode = satMode == ADIF.satMode(ulHz: q.ulHz, dlHz: q.dlHz) ? "" : satMode
        q.myPotaRef = AwardRef.normalized(f["my_pota_ref"] ?? "")
        q.mySotaRef = AwardRef.normalized(f["my_sota_ref"] ?? "")
        q.myWwffRef = AwardRef.normalized(f["my_wwff_ref"] ?? "")
        q.potaRef = AwardRef.normalized(f["pota_ref"] ?? "")
        q.sotaRef = AwardRef.normalized(f["sota_ref"] ?? "")
        q.wwffRef = AwardRef.normalized(f["wwff_ref"] ?? "")
        return q
    }

    /// An ADIF FREQ (MHz) in Hz, or nil when it isn't a usable frequency. `Double`
    /// accepts "inf", "nan" and huge exponents, and converting those to Int64 traps, so
    /// only finite, non-negative values up to 1 THz (far above any amateur band) pass.
    static func hertz(_ text: String) -> Int64? {
        guard let mhz = Double(text.trimmingCharacters(in: .whitespaces)), mhz.isFinite,
              mhz >= 0, mhz <= 1_000_000 else { return nil }
        return Int64((mhz * 1e6).rounded())
    }

    private static func parseDateTime(date: String?, time: String?) -> Date {
        guard let d = date, d.count >= 8 else { return Date() }
        let t = (time ?? "000000").padding(toLength: 6, withPad: "0", startingAt: 0)
        var c = DateComponents()
        c.year = Int(d.prefix(4)); c.month = Int(d.dropFirst(4).prefix(2)); c.day = Int(d.dropFirst(6).prefix(2))
        c.hour = Int(t.prefix(2)); c.minute = Int(t.dropFirst(2).prefix(2)); c.second = Int(t.dropFirst(4).prefix(2))
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: c) ?? Date()
    }
}

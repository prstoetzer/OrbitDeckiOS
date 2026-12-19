import Foundation

// ===========================================================================
//  RotatorCodec.swift — byte-exact rotator command builders + position parsers
//
//  Pure, stateless. Ported from CardSat's rotator.cpp. Azimuth/elevation come in
//  already offset/flipped/normalized by the controller; each protocol applies its
//  own final clamp exactly as CardSat does.
// ===========================================================================

enum RotatorCodec {

    /// Build the "point to az/el" command for a protocol. `azimuthOnly` (GS-232 only)
    /// sends the azimuth-only `Maaa` command for controllers without an elevation axis.
    /// `negativeEl` (SPID only) lets elevation go below the horizon, down to
    /// `RotatorConfig.spidMinElevation`; `feed` is the GRBL feed rate (AntRunner).
    static func point(_ proto: RotatorProtocolKind, az: Double, el: Double, azimuthOnly: Bool = false,
                      negativeEl: Bool = false, feed: Int = 2000) -> [UInt8] {
        switch proto {
        case .gs232:
            var a = az; if a < 0 { a += 360 }; if a > 450 { a = 450 }
            if azimuthOnly { return ascii(String(format: "M%03d\r", Int(a.rounded()))) }
            var e = el; if e < 0 { e = 0 }; if e > 180 { e = 180 }
            return ascii(String(format: "W%03d %03d\r", Int(a.rounded()), Int(e.rounded())))
        case .easycomm1:
            let (a, e) = ecClamp(az, el)
            return ascii(String(format: "AZ%d EL%d\r", Int(a.rounded()), Int(e.rounded())))
        case .easycomm2, .easycomm3:
            let (a, e) = ecClamp(az, el)
            return ascii(String(format: "AZ%.1f EL%.1f\r", a, e))
        case .spid, .spidNet:
            var a = az; if a < 0 { a += 360 }; if a > 360 { a -= 360 }
            let floor = negativeEl ? Double(RotatorConfig.spidMinElevation) : 0
            var e = el; if e < floor { e = floor }; if e > 180 { e = 180 }
            return spidFrame(cmd: 0x2F, az: a, el: e)
        case .dcu1:
            // DCU-1: set the heading, then execute it ("AP1xxx;AM1;"). Whole degrees.
            return ascii(String(format: "AP1%03d;AM1;", heading(az, tenths: false)))
        case .rt21:
            // RT-21 "go immediately" form with tenths: "AP1xxx.y<CR>;" (no AM1; needed).
            return ascii("AP1" + headingText(az) + "\r;")
        case .antRunner:
            // GRBL absolute move. Azimuth passes through unwrapped so the ±180° and
            // 0–450° range settings reach the firmware as configured.
            var e = el; if e < 0 { e = 0 }; if e > 180 { e = 180 }
            return ascii(String(format: "G90 G1 X%.1f Y%.1f F%d\n", az, e, max(1, feed)))
        case .saebrtrack:
            // Compact whole-degree "AZnnnELnnn", LF-terminated (Arduino/SatPC32 style).
            var a = az; if a < 0 { a += 360 }; if a > 360 { a -= 360 }
            var e = el; if e < 0 { e = 0 }; if e > 180 { e = 180 }
            return ascii(String(format: "AZ%03dEL%03d\n", Int(a.rounded()), Int(e.rounded())))
        case .urc:
            // OZ9AAR URC TCP/JSON GOTO (degrees, up to 1 dp).
            var a = az; if a < 0 { a += 360 }
            var e = el; if e < 0 { e = 0 }
            return ascii(String(format: "{\"GOTO\":[%.1f,%.1f]}", a, e))
        case .rotctld:
            var e = el; if e < 0 { e = 0 }
            return ascii(String(format: "P %.1f %.1f\n", az, e))
        case .pstRotator:
            var a = az; if a < 0 { a += 360 }
            var e = el; if e < 0 { e = 0 }
            // PstRotator's documented "send both az+el for tracking" UDP command
            // (Communication ▸ UDP Control Port). Az and el are space-separated
            // inside a single <TRACK> tag.
            return ascii(String(format: "<PST><TRACK>%.1f %.1f</TRACK></PST>", a, e))
        }
    }

    /// The frame(s) to command a position. One datagram/frame for every protocol,
    /// matching CardSat exactly (PstRotator uses the combined
    /// `<PST><AZIMUTH>…</AZIMUTH><ELEVATION>…</ELEVATION></PST>` datagram).
    static func pointDatagrams(_ proto: RotatorProtocolKind, az: Double, el: Double, azimuthOnly: Bool = false,
                               negativeEl: Bool = false, feed: Int = 2000) -> [[UInt8]] {
        [point(proto, az: az, el: el, azimuthOnly: azimuthOnly, negativeEl: negativeEl, feed: feed)]
    }

    /// DCU-1/RT-21 compass heading 0…359.9, in degrees or tenths (360 is sent as 0:
    /// the controller turns within its own end-stops, which it knows).
    private static func heading(_ az: Double, tenths: Bool) -> Int {
        var a = az.truncatingRemainder(dividingBy: 360); if a < 0 { a += 360 }
        let scale = tenths ? 10.0 : 1.0
        let v = Int((a * scale).rounded())
        return v >= Int(360 * scale) ? 0 : v
    }

    /// "xxx.y" with leading zeros (RT-21 tenths).
    private static func headingText(_ az: Double) -> String {
        let v = heading(az, tenths: true)
        return String(format: "%03d.%d", v / 10, v % 10)
    }

    /// SPID Rot2Prog STATUS frame (asks the controller for its position).
    static var spidStatus: [UInt8] { spidFrame(cmd: 0x1F, az: 0, el: 0) }

    /// Find and validate a 12-byte Rot2Prog reply anywhere in `bytes`:
    /// 0x57, az[4], PH, el[4], PV, 0x20 — digits 0…9, nonzero resolutions. Leading
    /// junk is skipped; a short or corrupt frame returns nil.
    static func spidReply(_ bytes: [UInt8]) -> (az: Double, el: Double)? {
        guard bytes.count >= 12 else { return nil }
        for i in 0...(bytes.count - 12) where bytes[i] == 0x57 && bytes[i + 11] == 0x20 {
            let azD = bytes[(i + 1)...(i + 4)], elD = bytes[(i + 6)...(i + 9)]
            guard azD.allSatisfy({ $0 <= 9 }), elD.allSatisfy({ $0 <= 9 }),
                  bytes[i + 5] > 0, bytes[i + 10] > 0 else { continue }
            func value(_ d: ArraySlice<UInt8>, _ res: UInt8) -> Double {
                Double(d.reduce(0) { $0 * 10 + Int($1) }) / Double(res) - 360
            }
            return (value(azD, bytes[i + 5]), value(elD, bytes[i + 10]))
        }
        return nil
    }

    /// Stop / all-stop command.
    static func stop(_ proto: RotatorProtocolKind) -> [UInt8] {
        switch proto {
        case .gs232: ascii("S\r")
        case .easycomm1, .easycomm2, .easycomm3: ascii("SA SE\r")
        case .spid, .spidNet: spidFrame(cmd: 0x0F, az: 0, el: 0)
        case .dcu1, .rt21: ascii(";")   // a bare semicolon stops rotation (short ramp-down)
        case .antRunner: ascii("!")     // GRBL feed hold (real-time; the controller resets before the next move)
        case .saebrtrack: []            // no stop command (fire-and-forget); AZ/EL would goto 0
        case .rotctld: ascii("S\n")
        case .pstRotator: ascii("<PST><STOP>1</STOP></PST>")
        case .urc: []                   // URC has no stop request (POLL/GOTO only)
        }
    }

    /// Position-query command, or nil if the protocol has none we use. An azimuth-only
    /// GS-232 controller is asked with `C` (azimuth only) rather than `C2`.
    static func positionQuery(_ proto: RotatorProtocolKind, azimuthOnly: Bool = false) -> [UInt8]? {
        switch proto {
        case .gs232: ascii(azimuthOnly ? "C\r" : "C2\r")
        case .easycomm1, .easycomm2, .easycomm3: ascii("AZ EL\r")
        case .spid, .spidNet: spidStatus
        case .dcu1: ascii("AI1;")        // reply "xxx;"
        case .rt21: ascii("BI1;")        // reply "xxx.y;" (with a leading SOH)
        case .antRunner: ascii("?")      // GRBL real-time status report "<Idle|MPos:…>"
        case .saebrtrack: nil            // fire-and-forget; a bare AZ/EL query is misread as goto-0
        case .rotctld: ascii("p\n")
        case .pstRotator: nil            // reply comes on port+1; not used by the loop
        case .urc: ascii("{\"POLL\"}")
        }
    }

    /// Parse a position reply into (azimuth, elevation) degrees, if present. With
    /// `azimuthOnly` (GS-232 `C` reply, "AZ=aaa" / "+0aaa") elevation reads as 0.
    static func parsePosition(_ proto: RotatorProtocolKind, _ bytes: [UInt8], azimuthOnly: Bool = false) -> (az: Double, el: Double)? {
        switch proto {
        case .spid, .spidNet:
            return spidReply(bytes)
        default:
            guard let s = String(bytes: bytes, encoding: .ascii) else { return nil }
            if proto == .gs232, azimuthOnly {
                if let r = s.range(of: "AZ="), let az = leadingNumber(after: r.upperBound, in: s) { return (az, 0) }
                if let r = s.firstIndex(of: "+"), let az = Double(s[s.index(after: r)...].prefix(while: { $0.isNumber })) { return (az, 0) }
                return nil
            }
            return parseText(proto, s)
        }
    }

    /// A position reply that has fully arrived: text replies must end in their
    /// terminator (CR/LF, or `}` for URC JSON) so a frame split across BLE
    /// notifications isn't parsed half-read (e.g. "EL4" of "EL45.6").
    static func completePosition(_ proto: RotatorProtocolKind, _ bytes: [UInt8], azimuthOnly: Bool = false) -> (az: Double, el: Double)? {
        if proto.isSPID { return spidReply(bytes) }
        guard let last = bytes.last else { return nil }
        let terminated: Bool
        switch proto {
        case .urc: terminated = bytes.contains(UInt8(ascii: "}"))
        case .dcu1, .rt21: terminated = last == UInt8(ascii: ";")
        case .antRunner:
            // A whole "<…>" status report.
            if let open = bytes.lastIndex(of: UInt8(ascii: "<")) {
                terminated = bytes[open...].contains(UInt8(ascii: ">"))
            } else { terminated = false }
        default: terminated = last == 0x0D || last == 0x0A
        }
        return terminated ? parsePosition(proto, bytes, azimuthOnly: azimuthOnly) : nil
    }

    // MARK: text parsing

    private static func parseText(_ proto: RotatorProtocolKind, _ s: String) -> (az: Double, el: Double)? {
        switch proto {
        case .gs232:
            if let r = s.range(of: "AZ=") {           // GS-232B: "AZ=aaaEL=eee"
                let az = leadingNumber(after: r.upperBound, in: s)
                if let er = s.range(of: "EL=") {
                    let el = leadingNumber(after: er.upperBound, in: s)
                    if let az, let el { return (az, el) }
                }
            }
            if let r = s.firstIndex(of: "+") {         // GS-232A: "+0aaa+0eee"
                let rest = s[r...]
                let nums = rest.split(whereSeparator: { $0 == "+" }).compactMap { Double($0.filter { $0.isNumber }) }
                if nums.count >= 2 { return (nums[0], nums[1]) }
            }
            return nil
        case .easycomm1, .easycomm2, .easycomm3:
            guard let ar = s.range(of: "AZ"), let er = s.range(of: "EL") else { return nil }
            let az = leadingNumber(after: ar.upperBound, in: s)
            let el = leadingNumber(after: er.upperBound, in: s)
            if let az, let el { return (az, el) }
            return nil
        case .rotctld:
            // "<az>\n<el>\n"; error is "RPRT -n".
            if s.contains("RPRT") && !s.hasPrefix("RPRT 0") { return nil }
            let lines = s.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if lines.count >= 2 { return (lines[0], lines[1]) }
            return nil
        case .pstRotator:
            guard let ar = s.range(of: "AZ:"), let er = s.range(of: "EL:") else { return nil }
            let az = leadingNumber(after: ar.upperBound, in: s)
            let el = leadingNumber(after: er.upperBound, in: s)
            if let az, let el { return (az, el) }
            return nil
        case .saebrtrack:
            // "AZnnnELnnn" (or spaced). Split on EL; read the leading number of each part.
            guard let ar = s.range(of: "AZ"), let er = s.range(of: "EL") else { return nil }
            let az = Double(s[ar.upperBound..<er.lowerBound].filter { $0.isNumber || $0 == "." || $0 == "-" })
            let el = leadingNumber(after: er.upperBound, in: s)
            if let az, let el { return (az, el) }
            return nil
        case .urc:
            // JSON status {"AZ":123.4,"EL":45.6}: find each key, read the number after its colon.
            func jsonNum(_ key: String) -> Double? {
                guard let kr = s.range(of: key) else { return nil }
                guard let colon = s[kr.upperBound...].firstIndex(of: ":") else { return nil }
                return leadingNumber(after: s.index(after: colon), in: s)
            }
            if let az = jsonNum("\"AZ\"") ?? jsonNum("\"az\""),
               let el = jsonNum("\"EL\"") ?? jsonNum("\"el\"") { return (az, el) }
            return nil
        case .dcu1, .rt21:
            // "xxx;" (DCU-1 AI1;) or "<SOH>xxx.y;" (RT-21 BI1;): the last number that a
            // semicolon terminates. Elevation is 0 (azimuth-only controllers).
            let fields = s.split(separator: ";", omittingEmptySubsequences: true)
            let closed = s.hasSuffix(";") ? fields[...] : fields.dropLast()
            for f in closed.reversed() {
                let num = f.filter { $0.isNumber || $0 == "." }
                if !num.isEmpty, let az = Double(num) { return (az, 0) }
            }
            return nil
        case .antRunner:
            return grblPosition(s)
        case .spid, .spidNet: return nil
        }
    }

    /// GRBL status report -> (X, Y) = (az, el): "<Idle|MPos:123.000,45.000,0.000|FS:0,0>"
    /// (GRBL 1.1) or "<Idle,MPos:123.000,45.000,0.000,WPos:…>" (0.9). Machine position
    /// is used; WPos only when the controller reports nothing else ($10 setting).
    static func grblPosition(_ s: String) -> (az: Double, el: Double)? {
        guard let open = s.range(of: "<", options: .backwards),
              let close = s[open.upperBound...].firstIndex(of: ">") else { return nil }
        let report = s[open.upperBound..<close]
        for key in ["MPos:", "WPos:"] {
            guard let k = report.range(of: key) else { continue }
            let nums = report[k.upperBound...]
                .prefix(while: { $0.isNumber || $0 == "." || $0 == "-" || $0 == "," })
                .split(separator: ",").compactMap { Double($0) }
            if nums.count >= 2 { return (nums[0], nums[1]) }
        }
        return nil
    }

    /// A GRBL line reply: `ok`, or a rejection (`error:n`, `ALARM:n`).
    enum GrblReply: Equatable {
        case ok
        case rejected(String)
    }

    /// The first complete GRBL reply line in `bytes` (status reports, the startup
    /// banner and `[MSG:…]` lines are skipped), nil if none has arrived yet.
    static func grblReply(_ bytes: [UInt8]) -> GrblReply? {
        let s = String(decoding: bytes, as: UTF8.self)
        // Only lines that have their terminator: a split "err" + "or:9" isn't read early.
        var lines = s.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
        if !(s.hasSuffix("\n") || s.hasSuffix("\r")) { lines.removeLast() }
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "ok" { return .ok }
            if line.lowercased().hasPrefix("error:") || line.hasPrefix("ALARM:") { return .rejected(line) }
        }
        return nil
    }

    /// Parse a signed decimal number at the start of the substring following `idx`.
    private static func leadingNumber(after idx: String.Index, in s: String) -> Double? {
        var out = ""
        for c in s[idx...] {
            if c.isNumber || c == "." || c == "-" || c == "+" { out.append(c) }
            else if !out.isEmpty { break }
            else if c == " " { continue }
            else { break }
        }
        return Double(out)
    }

    // MARK: helpers

    private static func ecClamp(_ az: Double, _ el: Double) -> (Double, Double) {
        var a = az; if a < 0 { a += 360 }; if a > 360 { a -= 360 }
        var e = el; if e < 0 { e = 0 }; if e > 180 { e = 180 }
        return (a, e)
    }

    /// SPID Rot2Prog 13-byte frame. RES = 1 (whole-degree). cmd: 0x2F set,
    /// 0x1F status, 0x0F stop.
    private static func spidFrame(cmd: UInt8, az: Double, el: Double) -> [UInt8] {
        let res = 1
        func digits(_ deg: Double) -> [UInt8] {
            let v = Int(((deg + 360) * Double(res)).rounded())
            return [UInt8((v / 1000) % 10), UInt8((v / 100) % 10), UInt8((v / 10) % 10), UInt8(v % 10)]
        }
        let a = (cmd == 0x2F) ? digits(az) : [0, 0, 0, 0]
        let e = (cmd == 0x2F) ? digits(el) : [0, 0, 0, 0]
        return [0x57] + a + [UInt8(res)] + e + [UInt8(res), cmd, 0x20]
    }

    private static func ascii(_ s: String) -> [UInt8] { Array(s.utf8) }
}

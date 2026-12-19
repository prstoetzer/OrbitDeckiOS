import Foundation

// ===========================================================================
//  CATCodec.swift — byte-level CAT frame encoders/decoders
//
//  Pure, stateless builders ported from CardSat (civ.cpp, yaesu.cpp,
//  kenwood.cpp, rig.cpp leg builders). Every function returns the exact bytes
//  a radio expects, so they can be unit-tested without hardware.
//
//  Frequencies are Hz. CI-V frames are "FE FE <to> <from> … FD" with the host
//  address 0xE0; the same frames go over a BLE UART adapter or wrapped in an
//  RS-BA1 serial packet — only the transport differs.
// ===========================================================================

/// Which VFO a Yaesu FT-847 frame targets. Mono radios use `.plain`.
enum YaesuVFO { case plain, satRX, satTX }

enum CATCodec {
    static let host: UInt8 = 0xE0

    // MARK: CI-V (Icom)

    /// Little-endian BCD, two digits per byte.
    static func civBCD(_ hz: UInt64, bytes: Int) -> [UInt8] {
        var v = hz
        var out = [UInt8](repeating: 0, count: bytes)
        for i in 0..<bytes {
            let lo = UInt8(v % 10); v /= 10
            let hi = UInt8(v % 10); v /= 10
            out[i] = (hi << 4) | lo
        }
        return out
    }

    static func civFrame(addr: UInt8, payload: [UInt8]) -> [UInt8] {
        [0xFE, 0xFE, addr, host] + payload + [0xFD]
    }
    
    static func civBLEConfigFrame(cfgCommand: UInt8, payload: [UInt8]) -> [UInt8] {
        [0xFE, 0xF1, 0x00, cfgCommand] + payload + [0xFD]
    }

    static func civSetFreq(_ spec: RadioSpec, addr: UInt8, hz: UInt64) -> [UInt8] {
        let n = (spec.wideFreq && hz > 5_850_000_000) ? 6 : 5
        return civFrame(addr: addr, payload: [0x05] + civBCD(hz, bytes: n))
    }

    static func civModeByte(_ m: RigMode) -> UInt8 {
        switch m { case .lsb: 0x00; case .usb: 0x01; case .am: 0x02; case .cw: 0x03; case .fm, .fmn: 0x05; case .data: 0x01 }
    }

    static func civSetMode(_ spec: RadioSpec, addr: UInt8, mode: RigMode) -> [UInt8] {
        // Narrow FM (FM-N): FM mode byte with the rig's narrow-FM filter byte
        // (`06 05 <fmNarrowFilter>`), even on rigs that don't normally send a filter byte
        // (e.g. IC-910 → `06 05 02`, matching OscarWatch). Falls back to plain FM if unknown.
        if mode == .fmn, spec.fmNarrowFilter != 0 {
            return civFrame(addr: addr, payload: [0x06, 0x05, spec.fmNarrowFilter])
        }
        // Wide FM on a rig with a narrow-FM filter: say FIL1 explicitly (`06 05 01`), or a
        // previously selected narrow filter stays in place — fatal for 9600-baud data
        // (OscarWatch audit; matters on the IC-910, which otherwise sends no filter byte).
        if mode == .fm, spec.fmNarrowFilter != 0 {
            return civFrame(addr: addr, payload: [0x06, 0x05, 0x01])
        }
        if spec.modeFilter || (mode == .cw && spec.cwNeedsFilter) {
            return civFrame(addr: addr, payload: [0x06, civModeByte(mode), 0x01])
        }
        return civFrame(addr: addr, payload: [0x06, civModeByte(mode)])
    }

    /// Set operating mode WITHOUT the filter byte (`06 <mode>`). Used for the IC-9700
    /// satellite-mode data sequence, where the filter is carried by the following 1A 06
    /// (matches OscarWatch's tested `Encode9700SetModeCommands`; command 0x26 is rejected
    /// with "FA" in satellite mode, per the IC-9700 CI-V reference p.24).
    static func civSetModeBase(addr: UInt8, mode: RigMode) -> [UInt8] {
        civFrame(addr: addr, payload: [0x06, civModeByte(mode)])
    }

    /// Icom DATA sub-mode + filter (CI-V 1A 06): `1A 06 <data> <filter>` — data 0x01 = ON /
    /// 0x00 = OFF; filter 0x01 = FIL1 (must be 0x00 when data is OFF), per the IC-9700 CI-V
    /// reference p.18. With an SSB base mode this gives USB-D / LSB-D; with FM, FM-D (for
    /// FM-N data, pass the rig's narrow filter number as `filter`).
    static func civDataMode(_ spec: RadioSpec, addr: UInt8, on: Bool, filter: UInt8 = 0x01) -> [UInt8] {
        civFrame(addr: addr, payload: [0x1A, 0x06, on ? 0x01 : 0x00, on ? filter : 0x00])
    }

    /// MAIN/SUB band-access select (full-duplex Icom only); nil if not applicable.
    static func civSelect(_ spec: RadioSpec, addr: UInt8, sub: Bool) -> [UInt8]? {
        let sel = sub ? spec.selSub : spec.selMain
        guard !sel.isEmpty else { return nil }
        return civFrame(addr: addr, payload: sel)
    }

    static func civSatMode(_ spec: RadioSpec, addr: UInt8, on: Bool) -> [UInt8]? {
        guard spec.hasSatMode, spec.satModeCmd != 0 else { return nil }
        return civFrame(addr: addr, payload: [spec.satModeCmd, spec.satModeSub, on ? 0x01 : 0x00])
    }

    /// CTCSS frames for the uplink: [tone-frequency set, encoder on] or [encoder off].
    static func civTone(_ spec: RadioSpec, addr: UInt8, on: Bool, toneHz: Double) -> [[UInt8]] {
        guard spec.hasTone else { return [] }
        if on, toneHz > 0 {
            let t = Int((toneHz * 10).rounded())            // tenths of Hz
            let b1 = UInt8((((t / 1000) % 10) << 4) | ((t / 100) % 10))
            let b2 = UInt8((((t / 10) % 10) << 4) | (t % 10))
            return [civFrame(addr: addr, payload: [0x1B, 0x00, b1, b2]),
                    civFrame(addr: addr, payload: [0x16, spec.toneEncSub, 0x01])]
        }
        return [civFrame(addr: addr, payload: [0x16, spec.toneEncSub, 0x00])]
    }

    /// CI-V band code for the "07 D2" assignment (2 m / 70 cm / 23 cm), or 0.
    static func civBandCode(_ hz: UInt64) -> UInt8 {
        if (144_000_000...148_000_000).contains(hz) { return 0x01 }
        if (430_000_000...450_000_000).contains(hz) { return 0x02 }
        if (1_240_000_000...1_300_000_000).contains(hz) { return 0x03 }
        return 0x00
    }

    /// Exchange the MAIN and SUB bands (IC-9100/9700, CI-V `07 B0`). This is the ONLY way to
    /// move a band onto MAIN in satellite mode — there is no "assign band X to MAIN" command
    /// (the previously-used `07 D2` is not a real CI-V command; the radio silently ignored it,
    /// so a cross-band swap like AO-7 Mode B — 2 m downlink — never took and the downlink
    /// stayed on the wrong VFO). Matches OscarWatch's IcomCivDriverBase.ExchangeVfos. The
    /// exchange is a toggle, so it must be sent exactly once when a swap is needed.
    static func civExchangeMainSub(addr: UInt8) -> [UInt8] { civFrame(addr: addr, payload: [0x07, 0xB0]) }

    // MARK: CI-V split VFO (single radio: VFO A = receive, VFO B = transmit)

    /// Select VFO A (`07 00`) or VFO B (`07 01`).
    static func civSelectVFO(addr: UInt8, b: Bool) -> [UInt8] { civFrame(addr: addr, payload: [0x07, b ? 0x01 : 0x00]) }
    /// SPLIT on (`0F 01`) / off (`0F 00`).
    static func civSplit(addr: UInt8, on: Bool) -> [UInt8] { civFrame(addr: addr, payload: [0x0F, on ? 0x01 : 0x00]) }
    /// Set the unselected VFO's frequency (`25 01 <BCD>`) — IC-705/905/9700 class.
    static func civSetUnselectedFreq(_ spec: RadioSpec, addr: UInt8, hz: UInt64) -> [UInt8] {
        let n = (spec.wideFreq && hz > 5_850_000_000) ? 6 : 5
        return civFrame(addr: addr, payload: [0x25, 0x01] + civBCD(hz, bytes: n))
    }
    /// Set the unselected VFO's mode (`26 01 <mode> <data> <filter>`), data off unless
    /// `data` (USB-D/LSB-D/FM-D). FM-N uses the rig's narrow-FM filter number; else FIL1.
    static func civSetUnselectedMode(_ spec: RadioSpec, addr: UInt8, mode: RigMode, data: Bool = false) -> [UInt8] {
        let filter: UInt8 = (mode == .fmn && spec.fmNarrowFilter != 0) ? spec.fmNarrowFilter : 0x01
        return civFrame(addr: addr, payload: [0x26, 0x01, civModeByte(mode), data ? 0x01 : 0x00, filter])
    }

    /// Read the selected VFO's frequency via 0x25 (`25 00`) — used only as a probe:
    /// a `25` reply means the rig supports 0x25/0x26; `FA` (NG) or silence means not.
    static func civProbeUnselectedVFO(addr: UInt8) -> [UInt8] { civFrame(addr: addr, payload: [0x25, 0x00]) }
    /// Read the transmit state (`1C 00`): reply `1C 00 01` = transmitting.
    static func civReadTX(addr: UInt8) -> [UInt8] { civFrame(addr: addr, payload: [0x1C, 0x00]) }

    /// Find the rig's reply `FE FE E0 <addr> <cmd> …` (skipping our own CI-V bus
    /// echo, which is addressed the other way) and return the bytes after `cmd`.
    /// Returns nil for no reply or an NG (`FA`).
    static func civReply(_ buf: [UInt8], addr: UInt8, cmd: UInt8) -> [UInt8]? {
        var i = 0
        while i + 5 < buf.count {
            if buf[i] == 0xFE, buf[i+1] == 0xFE, buf[i+2] == host, buf[i+3] == addr {
                if buf[i+4] == 0xFA { return nil }
                if buf[i+4] == cmd, let end = buf[(i+5)...].firstIndex(of: 0xFD) {
                    return Array(buf[(i+5)..<end])
                }
            }
            i += 1
        }
        return nil
    }

    static func civReadFreq(addr: UInt8) -> [UInt8] { civFrame(addr: addr, payload: [0x03]) }
    /// Read the operating mode (`04`): reply `04 <mode> [<filter>]`.
    static func civReadMode(addr: UInt8) -> [UInt8] { civFrame(addr: addr, payload: [0x04]) }
    static func civModeFromByte(_ b: UInt8) -> RigMode? {
        switch b { case 0x00: .lsb; case 0x01: .usb; case 0x02: .am; case 0x03: .cw; case 0x05: .fm; default: nil }
    }

    /// The rig's acknowledgment of a set command: true = OK (`FB`), false = NG (`FA`),
    /// nil = no reply addressed to us (our own bus echo is skipped).
    static func civAck(_ buf: [UInt8], addr: UInt8) -> Bool? {
        var i = 0
        while i + 5 < buf.count {
            if buf[i] == 0xFE, buf[i+1] == 0xFE, buf[i+2] == host, buf[i+3] == addr, buf[i+5] == 0xFD {
                if buf[i+4] == 0xFB { return true }
                if buf[i+4] == 0xFA { return false }
            }
            i += 1
        }
        return nil
    }

    /// Parse a CI-V read-frequency reply (FE FE E0 <addr> 03 <5/6 BCD> FD).
    static func civParseFreq(_ buf: [UInt8], addr: UInt8) -> UInt64? {
        var i = 0
        while i + 11 <= buf.count {
            if buf[i] == 0xFE, buf[i+1] == 0xFE, buf[i+2] == host, buf[i+3] == addr, buf[i+4] == 0x03 {
                if buf[i+10] == 0xFD { return unpackBCD(Array(buf[(i+5)...(i+9)])) }
                if i + 12 <= buf.count, buf[i+11] == 0xFD { return unpackBCD(Array(buf[(i+5)...(i+10)])) }
            }
            i += 1
        }
        return nil
    }

    private static func unpackBCD(_ b: [UInt8]) -> UInt64 {
        var v: UInt64 = 0
        for byte in b.reversed() { v = v * 100 + UInt64(byte >> 4) * 10 + UInt64(byte & 0x0F) }
        return v
    }

    // MARK: Yaesu 5-byte binary (FT-817 family, FT-847, FT-100, VR-5000, FT-736R)

    /// Big-endian BCD, 10 Hz units, 4 bytes (FT-817/847/857/897/736/VR-5000).
    static func yaesuBCDBigEndian(_ hz: UInt64) -> [UInt8] {
        let f = (hz + 5) / 10
        func d(_ a: UInt64) -> UInt64 { a % 10 }
        return [
            UInt8((d(f/10_000_000) << 4) | d(f/1_000_000)),
            UInt8((d(f/100_000) << 4) | d(f/10_000)),
            UInt8((d(f/1_000) << 4) | d(f/100)),
            UInt8((d(f/10) << 4) | d(f)),
        ]
    }
    /// Little-endian BCD, 10 Hz units, 4 bytes (FT-100 only).
    static func yaesuBCDLittleEndian(_ hz: UInt64) -> [UInt8] {
        var f = (hz + 5) / 10
        var out = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 { out[i] = UInt8((((f/10)%10) << 4) | (f%10)); f /= 100 }
        return out
    }

    static func yaesuBinModeByte(_ m: RigMode) -> UInt8 {
        // FT-817/847/857/897: FM = 0x08, narrow FM = 0x88 (Hamlib ft847.c/ft857.c, matches
        // OscarWatch). FM-N previously mapped to 0x08, so the narrowFM setting silently sent
        // wide FM on Yaesu (it correctly narrows on Icom via the 06 05 filter byte).
        switch m { case .lsb: 0x00; case .usb: 0x01; case .cw: 0x02; case .am: 0x04; case .fm: 0x08; case .fmn: 0x88; case .data: 0x0A }
    }
    static func yaesuVR5000ModeByte(_ m: RigMode) -> UInt8 {
        switch m { case .lsb: 0x00; case .usb: 0x01; case .cw: 0x02; case .am: 0x04; case .fm, .fmn: 0x88; case .data: 0x01 }
    }
    static func yaesuFT100ModeByte(_ m: RigMode) -> UInt8 {
        switch m { case .lsb: 0x00; case .usb: 0x01; case .cw: 0x02; case .am: 0x04; case .data: 0x05; case .fm, .fmn: 0x06 }
    }

    /// Frequency frame. `vfo` selects the SAT VFO. FT-847 uses 0x11/0x21; the FT-736R
    /// uses main 0x01 (RX) / split 0x2E (TX) — see `ft736FullDuplexOn`. Mono rigs pass `.plain`.
    static func yaesuSetFreq(_ spec: RadioSpec, hz: UInt64, vfo: YaesuVFO) -> [UInt8] {
        if spec.family == .yaesuFT100 {
            return yaesuBCDLittleEndian(hz) + [0x0A]
        }
        if spec.family == .yaesuFT736 {
            // FT-736R (Hamlib ft736.c): in full duplex the receive frequency is 0x1E and
            // the transmit (uplink) frequency 0x2E; plain 0x01 only outside full duplex.
            let op: UInt8 = vfo == .satTX ? 0x2E : vfo == .satRX ? 0x1E : 0x01
            return yaesuBCDBigEndian(hz) + [op]
        }
        let op: UInt8 = vfo == .satRX ? 0x11 : vfo == .satTX ? 0x21 : 0x01
        return yaesuBCDBigEndian(hz) + [op]
    }

    static func yaesuSetMode(_ spec: RadioSpec, mode: RigMode, vfo: YaesuVFO, data: Bool = false) -> [UInt8] {
        switch spec.family {
        case .yaesuFT100:
            return [0, 0, 0, yaesuFT100ModeByte(mode), 0x0C]         // mode in data[3]
        case .yaesuVR5000:
            return [yaesuVR5000ModeByte(mode), 0, 0, 0, 0x07]
        case .yaesuFT736:
            // FT-736R (Hamlib ft736.c): full-duplex RX mode 0x17, uplink (TX) mode 0x27;
            // plain 0x07 outside full duplex.
            let op: UInt8 = vfo == .satTX ? 0x27 : vfo == .satRX ? 0x17 : 0x07
            return [yaesuBinModeByte(mode), 0, 0, 0, op]
        default:
            let op: UInt8 = vfo == .satRX ? 0x17 : vfo == .satTX ? 0x27 : 0x07
            // FT-817/818/857/897 DIG (0x0A) for the SSB data path — its sideband (USER-U/L)
            // is a radio menu setting, so DIG stands in for USB-D/LSB-D — and PKT (0x0C,
            // Hamlib ft817.c/ft857.c) for FM data (packet/SSTV via the data jack). Only used
            // when the caller has confirmed the model supports it.
            let modeByte: UInt8 = data ? (mode.isFM ? 0x0C : 0x0A) : yaesuBinModeByte(mode)
            return [modeByte, 0, 0, 0, op]
        }
    }

    static func yaesuReadFreq(_ spec: RadioSpec, vfo: YaesuVFO) -> [UInt8] {
        switch spec.family {
        case .yaesuFT100: return [0, 0, 0, 0, 0x10]
        default:
            // FT-847 SAT VFOs: RX read = 0x13, TX read = 0x23 (Hamlib ft847.c). The SAT-TX
            // case previously fell through to 0x03 (main/RX read), so a follow-uplink read
            // polled the downlink VFO and folded the wrong delta into the uplink offset.
            let op: UInt8
            switch vfo { case .satRX: op = 0x13; case .satTX: op = 0x23; case .plain: op = 0x03 }
            return [0, 0, 0, 0, op]
        }
    }

    static let yaesuCATOn: [UInt8] = [0, 0, 0, 0, 0x00]
    /// FT-817/818/857/897 SPLIT on (0x02) / off (0x82), and VFO A/B toggle (0x81).
    /// There is no absolute VFO select, so split Doppler toggles to B, writes, and
    /// toggles back — which assumes the radio was left on VFO A.
    static let yaesuSplitOn: [UInt8] = [0, 0, 0, 0, 0x02]
    static let yaesuSplitOff: [UInt8] = [0, 0, 0, 0, 0x82]
    static let yaesuToggleVFO: [UInt8] = [0, 0, 0, 0, 0x81]

    /// FT-817 family EEPROM read (`<addrHi> <addrLo> 00 00 BB`, two data bytes back).
    /// The active VFO is bit 0 of 0x0055 on the FT-817/818 and 0x0068 on the
    /// FT-857/897 (0 = A, 1 = B — Hamlib ft817.c/ft857.c, KA7OEI). Some FT-857/897
    /// units fail this read, so callers must treat no reply as "unknown".
    static func yaesuVFOStatusAddress(_ spec: RadioSpec) -> UInt16 {
        (spec.id == "FT-817" || spec.id == "FT-818") ? 0x0055 : 0x0068
    }
    static func yaesuReadEEPROM(_ address: UInt16) -> [UInt8] {
        [UInt8(address >> 8), UInt8(address & 0xFF), 0, 0, 0xBB]
    }

    /// FT-100 split (`00 00 00 <01|00> 01`) and absolute VFO select
    /// (`00 00 00 <00 A|01 B> 05`) — Hamlib ft100.c. Parameter in the 4th byte.
    static func ft100Split(on: Bool) -> [UInt8] { [0, 0, 0, on ? 0x01 : 0x00, 0x01] }
    static func ft100SelectVFO(b: Bool) -> [UInt8] { [0, 0, 0, b ? 0x01 : 0x00, 0x05] }
    /// FT-847 satellite mode ON (0x4E) / OFF (0x8E) — Hamlib ft847.c. The sat RX/TX VFO
    /// freq/mode commands (0x11/0x21, 0x17/0x27) can be set regardless of mode, but the
    /// radio must be in SAT for that tracking to drive actual receive/transmit. Harmless
    /// if the operator already pressed SAT.
    static let ft847SatModeOn: [UInt8] = [0, 0, 0, 0, 0x4E]
    static let ft847SatModeOff: [UInt8] = [0, 0, 0, 0, 0x8E]
    /// FT-736R full-duplex (split) ON (0x0E) / OFF (0x8E) — Hamlib ft736.c. Enabling it
    /// lets the RX (main) and uplink (split TX) VFOs be tuned independently for Doppler.
    static let ft736FullDuplexOn: [UInt8] = [0, 0, 0, 0, 0x0E]
    static let ft736FullDuplexOff: [UInt8] = [0, 0, 0, 0, 0x8E]

    /// FT-847 CTCSS CAT codes, in the shared 39-tone order.
    static let ft847CTCSS: [UInt8] = [
        0x3F,0x39,0x1F,0x3E,0x0F,0x3D,0x1E,0x3C,0x0E,0x3B,
        0x1D,0x3A,0x0D,0x1C,0x0C,0x1B,0x0B,0x1A,0x0A,0x19,
        0x09,0x18,0x08,0x17,0x07,0x16,0x06,0x15,0x05,0x14,
        0x04,0x13,0x03,0x12,0x02,0x11,0x01,0x10,0x00,
    ]

    /// FT-847 CTCSS frames for the SAT-TX (uplink) VFO: [tone, encoder-on] or [off].
    /// `main` targets the main VFO (0x0A/0x0B) instead of SAT TX (0x2A/0x2B) — used by
    /// the same-band transmit hold, where the FT-847 runs out of satellite mode.
    static func ft847Tone(on: Bool, toneHz: Double, main: Bool = false) -> [[UInt8]] {
        let modeOp: UInt8 = main ? 0x0A : 0x2A, toneOp: UInt8 = main ? 0x0B : 0x2B
        if !on || toneHz <= 0 { return [[0x8A, 0, 0, 0, modeOp]] }
        guard let i = CTCSS.index(hz: toneHz) else { return [] }
        return [[ft847CTCSS[i], 0, 0, 0, toneOp], [0x4A, 0, 0, 0, modeOp]]
    }
    /// FT-847 repeater shift → simplex (`89 00 00 00 09`), so the main VFO transmits on
    /// the frequency it's tuned to during the same-band hold.
    static let ft847Simplex: [UInt8] = [0x89, 0, 0, 0, 0x09]

    /// FT-817/818/857/897 CTCSS for the uplink: tone frequency as BCD tenths of Hz for
    /// TX and RX (`hi lo hi lo 0B`), then encoder on (`4A … 0A`); off = `8A … 0A`.
    static func yaesuTone(on: Bool, toneHz: Double) -> [[UInt8]] {
        if !on || toneHz <= 0 { return [[0x8A, 0, 0, 0, 0x0A]] }
        let t = Int((toneHz * 10).rounded())
        let hi = UInt8(((t / 1000) % 10) << 4 | ((t / 100) % 10))
        let lo = UInt8(((t / 10) % 10) << 4 | (t % 10))
        return [[hi, lo, hi, lo, 0x0B], [0x4A, 0, 0, 0, 0x0A]]
    }

    /// Parse a Yaesu 4-byte-BCD-+-mode read reply → Hz.
    static func yaesuParseFreq(_ spec: RadioSpec, _ buf: [UInt8]) -> UInt64? {
        if spec.family == .yaesuFT100 {
            guard buf.count >= 6 else { return nil }        // band_no, freq[4] (LE), mode
            var f: UInt64 = 0, mul: UInt64 = 1
            for i in 1...4 { f += (UInt64(buf[i] & 0x0F) + UInt64(buf[i] >> 4) * 10) * mul; mul *= 100 }
            let hz = f * 10; return hz > 0 ? hz : nil
        }
        guard buf.count >= 5 else { return nil }
        // The reply is the last 5 bytes received: any earlier bytes are stale replies
        // to set commands (split on/off, CAT ON) still in the buffer.
        let reply = Array(buf.suffix(5))
        var f: UInt64 = 0
        for i in 0..<4 { f = f * 100 + UInt64(reply[i] >> 4) * 10 + UInt64(reply[i] & 0x0F) }
        let hz = f * 10; return hz > 0 ? hz : nil
    }

    // MARK: Kenwood base (TS-711/811/790/2000) — ASCII

    static func kwModeDigit(_ m: RigMode) -> Character {
        // TS-2000/790 FM = '4'; narrow FM is a filter/menu setting, so FM-N maps to FM.
        // Data = USB ('2'): MD6 is FSK on the TS-2000, not an audio data mode.
        switch m { case .lsb: "1"; case .usb: "2"; case .cw: "3"; case .fm, .fmn: "4"; case .am: "5"; case .data: "2" }
    }
    /// vfo = "FA" (VFO A / downlink) or "FB" (VFO B / uplink). 11 digits.
    static func kwSetFreq(vfo: String, hz: UInt64) -> [UInt8] {
        Array(String(format: "%@%011llu;", vfo, hz).utf8)
    }
    static func kwSetMode(_ m: RigMode) -> [UInt8] { Array("MD\(kwModeDigit(m));".utf8) }
    /// Mode frames for a specific Kenwood: `MD<m>;`, and/or `OM0<m>;` (main band) on the
    /// TS-890S/990S — see `RadioSpec.kenwoodModeOM`.
    static func kwSetMode(_ spec: RadioSpec, _ m: RigMode) -> [[UInt8]] {
        var out: [[UInt8]] = []
        if spec.kenwoodModeOM { out.append(Array("OM0\(kwModeDigit(m));".utf8)) }
        if spec.kenwoodModeMD { out.append(kwSetMode(m)) }
        return out
    }
    /// Kenwood split. TS-2000: receive on VFO A (`FR0`), transmit on VFO B (`FT1`);
    /// off = `FR0;FT0;` (manual PC command table). TS-790/711/811 (IF-10C/IF-10A):
    /// select VFO A (`FN0`) then `SP1`; off = `SP0` — they have no FR/FT.
    static func kwSplit(on: Bool, frft: Bool) -> [[UInt8]] {
        if frft {
            return on ? [Array("FR0;".utf8), Array("FT1;".utf8)] : [Array("FR0;".utf8), Array("FT0;".utf8)]
        }
        return on ? [Array("FN0;".utf8), Array("SP1;".utf8)] : [Array("SP0;".utf8)]
    }
    /// Make VFO B (or A) the active VFO so `MD` lands on it — `MD` has no VFO field.
    /// TS-2000 uses the receive-VFO select `FR`; the older rigs use `FN`.
    static func kwActiveVFO(b: Bool, frft: Bool) -> [UInt8] {
        Array((frft ? (b ? "FR1;" : "FR0;") : (b ? "FN1;" : "FN0;")).utf8)
    }
    /// Read VFO A (downlink) or VFO B (uplink) on a full-duplex Kenwood.
    static func kwReadFreq(vfoB: Bool = false) -> [UInt8] { Array((vfoB ? "FB;" : "FA;").utf8) }
    /// TS-2000 TX CTCSS: TNnn + TO1/TO0. Uses the Kenwood 38-tone list (no 69.3 Hz) so the
    /// tone number matches the radio's `TN` table — the shared 39-tone index was off by one
    /// at and above 71.9 Hz.
    /// `zeroBased`: the TS-590S/SG number their 42-tone list from 00 (= 67.0 Hz).
    static func kwTone(on: Bool, toneHz: Double, zeroBased: Bool = false) -> [[UInt8]] {
        if !on || toneHz <= 0 { return [Array("TO0;".utf8)] }
        guard let n = zeroBased ? CTCSS.kenwood42Index(hz: toneHz) : CTCSS.kenwoodIndex(hz: toneHz) else { return [] }
        return [Array(String(format: "TN%02d;", n).utf8), Array("TO1;".utf8)]
    }
    // MARK: Kenwood satellite (TS-2000 / TS-790) — SATL entry/exit
    //
    // Ported from OscarWatch's KenwoodCatCodec. `SA P1..P7`: P1 on, P2 mem(0), P3 layout
    // (Main=downlink/Sub=uplink), P4 CTRL band, P5/P6 TRACE/TRACE-REV. TRACE is left OFF
    // (`SA1010000`) because OrbitDeck drives Doppler over CAT — the radio must not also
    // apply its own tracking. `DC P1 P2` is dual-control: P1 = TX band, P2 = CTRL band
    // (0 = main, 1 = sub). Autoinfo is turned off so follow-mode reads aren't polluted by
    // unsolicited status.

    /// SATL entry handshake: CTRL main, satellite on (trace off), encode off, sat entry, AI off.
    static func kwSatEntry() -> [[UInt8]] {
        [Array("DC00;".utf8), Array("SA1010000;".utf8), Array("TO0;".utf8),
         Array("TS1;".utf8), Array("AI0;".utf8)]
    }
    /// SATL exit: stop TX, clear encode tone, satellite off, AI off.
    static func kwSatExit() -> [[UInt8]] {
        [Array("RX;".utf8), Array("TO0;".utf8), Array("SA0010000;".utf8), Array("AI0;".utf8)]
    }
    /// Select the CTRL band before an `MD`/tone in SATL. On the TS-2000 `MD` (and the tone
    /// commands) apply to the band chosen by `SA` P4 — NOT by `DC` — so the previous
    /// `DC10/DC11` never moved where `MD` landed and the uplink mode/tone were set on the
    /// downlink band. Use the `SA` control-band form (trace off, matching OscarWatch's
    /// BuildSetSatelliteModeOnSubControlCommand): CTRL sub `SA1011000;` for the uplink,
    /// CTRL main `SA1010000;` for the downlink. TX stays on the uplink (SUB) via the SATL
    /// layout regardless. `SA` needs a settle delay before the following `MD` (see caller).
    static func kwSatControl(uplink: Bool) -> [UInt8] { Array((uplink ? "SA1011000;" : "SA1010000;").utf8) }

    /// Kenwood mode read (`MD;` → `MD<m>;`).
    static let kwReadMode: [UInt8] = Array("MD;".utf8)
    static func kwParseMode(_ buf: [UInt8]) -> RigMode? {
        guard let s = String(bytes: buf, encoding: .ascii), let r = s.range(of: "MD"),
              let d = s[r.upperBound...].first else { return nil }
        switch d { case "1": return .lsb; case "2": return .usb; case "3": return .cw; case "4": return .fm; case "5": return .am; default: return nil }
    }

    /// Parse "FA<digits>;" (or "FB…" for VFO B) → Hz. Base stations answer 11 digits.
    static func kwParseFreq(_ buf: [UInt8], digits: Int = 11, vfoB: Bool = false) -> UInt64? {
        guard let s = String(bytes: buf, encoding: .ascii), let r = s.range(of: vfoB ? "FB" : "FA") else { return nil }
        let start = s.index(r.upperBound, offsetBy: 0)
        let tail = s[start...].prefix(digits)
        guard tail.count == digits, tail.allSatisfy(\.isNumber) else { return nil }
        return UInt64(tail)
    }

    // MARK: Kenwood handheld (TH-D74/D75) — band B, ASCII, CR-terminated

    static let kwHandheldBand: Character = "1"   // band B

    static func khtModeDigit(_ m: RigMode) -> Character {
        switch m {
        case .fm, .fmn, .data: "6"   // NFM (band B refuses plain FM/DV)
        case .am: "2"; case .lsb: "3"; case .usb: "4"; case .cw: "5"
        }
    }
    /// Single-frame set: "FQ b,<10 digits>\r" (must be on the radio's step grid).
    static func khtSetFreq(hz: UInt64) -> [UInt8] {
        Array(String(format: "FQ \(kwHandheldBand),%010llu\r", hz).utf8)
    }
    static func khtSetMode(_ m: RigMode) -> [UInt8] {
        Array("MD \(kwHandheldBand),\(khtModeDigit(m))\r".utf8)
    }
    static func khtReadFreq() -> [UInt8] { Array("FO \(kwHandheldBand)\r".utf8) }
    /// Session preconditions: VFO (not memory), then control band. Sent once.
    static func khtSession() -> [[UInt8]] {
        [Array("VM \(kwHandheldBand),0\r".utf8), Array("BC \(kwHandheldBand)\r".utf8)]
    }
    /// Fine-step frames for a mode: FT 1 + FS 0 (20 Hz) in SSB/CW/AM, else FT 0 (5 kHz).
    static func khtStep(for m: RigMode) -> [[UInt8]] {
        let fine = (m == .usb || m == .lsb || m == .cw || m == .am)
        var out: [[UInt8]] = [Array("FT \(fine ? "1" : "0")\r".utf8)]
        if fine { out.append(Array("FS 0\r".utf8)) }
        return out
    }
    /// Parse "FO b,<10-digit Hz>,…" → Hz (frequency at offset 5).
    static func khtParseFreq(_ buf: [UInt8]) -> UInt64? {
        guard let s = String(bytes: buf, encoding: .ascii), let r = s.range(of: "FO ") else { return nil }
        let after = s[r.upperBound...]                          // "b,<10 digits>,…"
        let parts = after.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        let digits = parts[1].prefix(10)
        guard digits.count == 10, digits.allSatisfy(\.isNumber) else { return nil }
        return UInt64(digits)
    }

    // MARK: PTT (transmit keying) — used by full-duplex FT4

    /// CI-V PTT: 1C 00, 01 = TX, 00 = RX.
    static func civPTT(addr: UInt8, on: Bool) -> [UInt8] { [0xFE, 0xFE, addr, host, 0x1C, 0x00, on ? 0x01 : 0x00, 0xFD] }
    /// Yaesu 5-byte PTT (FT-817/847/857/897 family): 08 = ON, 88 = OFF.
    static func yaesuPTT(on: Bool) -> [UInt8] { [0, 0, 0, 0, on ? 0x08 : 0x88] }
    /// Kenwood ASCII PTT.
    static func kwPTT(on: Bool) -> [UInt8] { Array((on ? "TX;" : "RX;").utf8) }
    /// rigctld PTT (Hamlib NET): T 1 / T 0.
    static func rigctldSetPTT(on: Bool) -> [UInt8] { Array("T \(on ? 1 : 0)\n".utf8) }

    // MARK: CW keyer (text sent by the radio's own keyer)
    //
    // Icom CI-V 17 "send CW message" (CI-V reference guides): up to 30 characters per
    // frame, `17 FF` stops the message being sent. Keyer speed is 14 0C with a 0000–0255
    // level for 6–48 WPM. Kenwood KY (TS-2000/590/890/990 PC command references): `KY`, a
    // space, then exactly 24 characters (space padded) and `;`. `KY;` answers `KY0;` while
    // the radio's buffer has room and `KY1;` when it's full. Speed is `KS` with three WPM digits.

    /// Characters Icom's CI-V 17 accepts (lowercase is folded to uppercase first). `^`
    /// (run two letters together) is left out: macros spell prosigns with `+`, `=`, `(`.
    static let civCWCharacters: Set<Character> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 /?.-,:'()=+\"@")
    /// Characters the Kenwood keyer takes in KY (the common subset).
    static let kwCWCharacters: Set<Character> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 /?.-,=+")
    /// Characters SmartSDR's CWX keyer takes in `cwx send` (letters, digits, common punctuation).
    static let flexCWCharacters: Set<Character> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 /?.-,:'()=+@")
    static let civCWChunk = 30
    static let kwCWChunk = 24

    /// `text` folded to what `dialect`'s keyer can send: uppercased, line breaks and tabs
    /// as spaces, anything else outside its character set dropped.
    static func cwSendable(_ text: String, dialect: CWKeyerDialect) -> String {
        let allowed: Set<Character>
        switch dialect {
        case .civ: allowed = civCWCharacters
        case .kenwood: allowed = kwCWCharacters
        case .flex: allowed = flexCWCharacters
        }
        var out = ""
        for ch in text.uppercased() {
            let c: Character = (ch.isNewline || ch == "\t") ? " " : ch
            if allowed.contains(c) { out.append(c) }
        }
        return out
    }

    /// `text` split into pieces of at most `size` characters.
    static func cwChunks(_ text: String, size: Int) -> [String] {
        guard size > 0 else { return [] }
        var chunks: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            chunks.append(String(rest.prefix(size)))
            rest = rest.dropFirst(size)
        }
        return chunks
    }

    /// CI-V 17 frames sending `text` (filtered, 30 characters per frame).
    static func civSendCW(addr: UInt8, text: String) -> [[UInt8]] {
        cwChunks(cwSendable(text, dialect: .civ), size: civCWChunk).map { civFrame(addr: addr, payload: [0x17] + Array($0.utf8)) }
    }
    /// CI-V 17 FF: stop the CW message being sent.
    static func civStopCW(addr: UInt8) -> [UInt8] { civFrame(addr: addr, payload: [0x17, 0xFF]) }

    /// Icom keyer level (0–255) for a speed, linear over 6–48 WPM (clamped).
    static func civKeyerLevel(wpm: Int) -> Int {
        let w = min(48, max(6, wpm))
        return Int((Double(w - 6) * 255.0 / 42.0).rounded())
    }
    /// CI-V 14 0C: keyer speed, the level as two BCD bytes (0000–0255).
    static func civSetKeyerSpeed(addr: UInt8, wpm: Int) -> [UInt8] {
        let level = civKeyerLevel(wpm: wpm)
        let hi = UInt8(level / 100), lo = UInt8(((level / 10) % 10) << 4 | (level % 10))
        return civFrame(addr: addr, payload: [0x14, 0x0C, hi, lo])
    }

    /// Kenwood KY commands sending `text` (filtered, 24 characters each, space padded).
    static func kwSendCW(text: String) -> [[UInt8]] {
        cwChunks(cwSendable(text, dialect: .kenwood), size: kwCWChunk).map { chunk in
            Array(("KY " + chunk.padding(toLength: kwCWChunk, withPad: " ", startingAt: 0) + ";").utf8)
        }
    }
    /// Kenwood: stop sending (`KY0;`, as Hamlib's stop_morse; the abort path follows it with `RX;`).
    static let kwStopCW: [UInt8] = Array("KY0;".utf8)
    /// Kenwood: read the keyer buffer state.
    static let kwReadCWBuffer: [UInt8] = Array("KY;".utf8)
    /// Parse a `KY;` answer: true = buffer full (`KY1;`), false = room (`KY0;`), nil = no answer.
    static func kwParseCWBufferFull(_ buf: [UInt8]) -> Bool? {
        let text = String(decoding: buf, as: UTF8.self)
        var search = text[...]
        while let r = search.range(of: "KY") {
            let after = search[r.upperBound...]
            if let d = after.first, d == "0" || d == "1", after.dropFirst().first == ";" { return d == "1" }
            search = after
        }
        return nil
    }
    /// Kenwood KS: keyer speed, three WPM digits, clamped to `range`.
    static func kwSetKeyerSpeed(wpm: Int, range: ClosedRange<Int> = 4...60) -> [UInt8] {
        let w = min(range.upperBound, max(range.lowerBound, wpm))
        return Array(String(format: "KS%03d;", w).utf8)
    }

    // MARK: rigctld (Hamlib NET rigctl)
    //
    // Long-form, newline-terminated ASCII commands to a `rigctld` server. Hamlib
    // owns the radio model, so these are model-agnostic. For a full-duplex single
    // radio we track downlink on the current VFO (`F`/`M`) and uplink on the split
    // VFO (`I`/`X`, with split enabled via `S 1 VFOB`). Replies to reads are the
    // value alone; errors are `RPRT <n>`.

    static func rigctldSetFreq(hz: UInt64) -> [UInt8] { Array("F \(hz)\n".utf8) }
    static func rigctldSetSplitFreq(hz: UInt64) -> [UInt8] { Array("I \(hz)\n".utf8) }
    static func rigctldSetMode(_ mode: RigMode, data: Bool = false) -> [UInt8] {
        Array("M \(data ? hamlibDataMode(mode) : hamlibMode(mode)) 0\n".utf8)
    }
    static func rigctldSetSplitMode(_ mode: RigMode, data: Bool = false) -> [UInt8] {
        Array("X \(data ? hamlibDataMode(mode) : hamlibMode(mode)) 0\n".utf8)
    }
    static func rigctldSetSplit(on: Bool) -> [UInt8] { Array("S \(on ? 1 : 0) VFOB\n".utf8) }
    static func rigctldReadFreq() -> [UInt8] { Array("f\n".utf8) }
    /// Read the split (TX) VFO frequency — for follow-uplink on a full-duplex split link.
    static func rigctldReadSplitFreq() -> [UInt8] { Array("i\n".utf8) }

    // VFO mode (CardSat rig.cpp, gpredict): steer the two legs by VFO — downlink = VFOA,
    // uplink = VFOB — with plain set_freq/set_mode, rather than set_split_freq (which makes
    // Hamlib retune the wrong VFO on Icom sat rigs). A server started with `--vfo` answers
    // `\chk_vfo` with 1 and then wants the VFO inline on every command; otherwise the VFO
    // is pre-selected with `V`.

    /// `\chk_vfo` probe; see `rigctldParseChkVFO`.
    static let rigctldChkVFO: [UInt8] = Array("\\chk_vfo\n".utf8)
    /// Whether a `\chk_vfo` reply says the server runs in `--vfo` mode ("CHKVFO 1" or "1").
    static func rigctldParseChkVFO(_ bytes: [UInt8]) -> Bool {
        guard let s = String(bytes: bytes, encoding: .ascii) else { return false }
        for line in s.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "CHKVFO 1" || t == "1" { return true }
        }
        return false
    }
    /// The VFO token for a leg in VFO mode.
    static func rigctldVFO(uplink: Bool) -> String { uplink ? "VFOB" : "VFOA" }
    /// `V VFOA` / `V VFOB` — select the VFO the following bare commands act on.
    static func rigctldSelectVFO(_ vfo: String) -> [UInt8] { Array("V \(vfo)\n".utf8) }
    /// One rigctld command line, with the VFO inline when the server is in `--vfo` mode.
    static func rigctldLine(_ cmd: String, vfo: String?, _ args: String = "") -> [UInt8] {
        var s = cmd
        if let vfo { s += " \(vfo)" }
        if !args.isEmpty { s += " \(args)" }
        return Array((s + "\n").utf8)
    }
    static func rigctldModeArgs(_ mode: RigMode, data: Bool = false) -> String {
        "\(data ? hamlibDataMode(mode) : hamlibMode(mode)) 0"
    }
    /// Parse a mode read (`m`): the reply is the mode token, then the passband.
    static func rigctldParseMode(_ bytes: [UInt8]) -> String? {
        guard let s = String(bytes: bytes, encoding: .ascii) else { return nil }
        for line in s.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("RPRT") || UInt64(t) != nil { continue }
            return t
        }
        return nil
    }
    /// The `RPRT <n>` status in a rigctld reply, if any (0 = OK, negative = Hamlib error).
    static func rigctldStatus(_ bytes: [UInt8]) -> Int? {
        guard let s = String(bytes: bytes, encoding: .ascii), let r = s.range(of: "RPRT ") else { return nil }
        return Int(s[r.upperBound...].prefix { $0 == "-" || $0.isNumber })
    }

    /// First numeric line of a rigctld reply (skips `RPRT` status lines).
    static func rigctldParseFreq(_ bytes: [UInt8]) -> UInt64? {
        guard let s = String(bytes: bytes, encoding: .ascii) else { return nil }
        for line in s.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("RPRT") { continue }
            if let v = UInt64(t) { return v }
        }
        return nil
    }

    /// Hamlib mode token for a `RigMode`.
    private static func hamlibMode(_ m: RigMode) -> String {
        switch m {
        case .lsb: "LSB"; case .usb: "USB"; case .cw: "CW"
        case .fm: "FM"; case .fmn: "FMN"; case .am: "AM"; case .data: "PKTUSB"
        }
    }

    // MARK: CAT monitor decode

    /// Hex dump of a frame ("FE FE A2 E0 05 …").
    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    /// A short human decode of one frame (or a reply burst) for the CAT monitor:
    /// CI-V command/sub-command, Yaesu opcode, or the ASCII text of Kenwood/rigctld lines.
    static func describe(_ bytes: [UInt8], family: RigFamily) -> String {
        switch family {
        case .civ:
            // A reply burst can hold several frames (bus echo + answer): describe each.
            var parts: [String] = []
            var i = 0
            while i + 4 < bytes.count {
                guard bytes[i] == 0xFE, bytes[i+1] == 0xFE else { i += 1; continue }
                guard let end = bytes[(i+2)...].firstIndex(of: 0xFD) else { break }
                let body = Array(bytes[(i+2)..<end])
                if body.count >= 3 { parts.append(civName(to: body[0], from: body[1], payload: Array(body[2...]))) }
                i = end + 1
            }
            return parts.joined(separator: " · ")
        case .yaesuBinary, .yaesuFT100, .yaesuVR5000, .yaesuFT736:
            guard bytes.count == 5 else { return bytes.count == 1 ? String(format: "status %02X", bytes[0]) : "reply" }
            let op = bytes[4]
            return String(format: "opcode %02X", op) + (yaesuOpName(op).map { " (\($0))" } ?? "")
        case .kenwoodBase, .kenwoodHandheld, .rigctld, .flex:
            return String(decoding: bytes, as: UTF8.self)
                .replacingOccurrences(of: "\r", with: "⏎").replacingOccurrences(of: "\n", with: "⏎")
        }
    }

    private static func civName(to: UInt8, from: UInt8, payload: [UInt8]) -> String {
        guard let cmd = payload.first else { return "" }
        let dir = String(format: "%02X→%02X", from, to)
        let sub = payload.count > 1 ? String(format: " %02X", payload[1]) : ""
        let name: String
        switch cmd {
        case 0x00, 0x05: name = "set freq"
        case 0x01, 0x06: name = "set mode"
        case 0x03: name = payload.count > 1 ? "freq" : "read freq"
        case 0x04: name = payload.count > 1 ? "mode" : "read mode"
        case 0x07: name = "VFO/band select"
        case 0x0F: name = "split"
        case 0x16: name = "function"
        case 0x1A: name = "extended"
        case 0x1B: name = "tone"
        case 0x1C: name = "PTT/TX"
        case 0x25: name = "unselected VFO freq"
        case 0x26: name = "unselected VFO mode"
        case 0xFB: return "\(dir) OK (FB)"
        case 0xFA: return "\(dir) NG (FA)"
        default: name = "cmd"
        }
        return "\(dir) \(String(format: "%02X", cmd))\(sub) \(name)"
    }

    private static func yaesuOpName(_ op: UInt8) -> String? {
        switch op {
        case 0x00: "CAT on"
        case 0x01, 0x11, 0x21, 0x1E, 0x2E: "set freq"
        case 0x07, 0x17, 0x27: "set mode"
        case 0x03, 0x13, 0x23: "read freq"
        case 0x08: "PTT on"
        case 0x88: "PTT off"
        case 0x02: "split on"
        case 0x82: "split off"
        case 0x81: "VFO A/B"
        case 0x4E: "SAT on"
        case 0x8E: "SAT / full duplex off"
        case 0x0E: "full duplex on"
        case 0x0B: "CTCSS tone"
        case 0x0A: "CTCSS mode / set freq (FT-100)"
        case 0xBB: "read EEPROM"
        default: nil
        }
    }

    /// Hamlib DATA (packet) variant — routes audio over the rig's data port on any
    /// Hamlib-supported radio that has one. USB→PKTUSB, LSB→PKTLSB, FM→PKTFM.
    private static func hamlibDataMode(_ m: RigMode) -> String {
        switch m {
        case .lsb: "PKTLSB"; case .fm, .fmn: "PKTFM"; default: "PKTUSB"
        }
    }
}

// MARK: - FlexRadio SmartSDR TCP/IP API
//
// FLEX-6000/8000 series and Aurora radios are driven over a plain-text TCP link on port
// 4992 (FlexRadio's public "SmartSDR TCP/IP API" documentation). The client sends
// `C<seq>|<command>\n`; the radio answers `R<seq>|<hex status>|<message>`, pushes state
// as `S<handle>|<object> key=value …` once subscribed (`sub slice all`), and greets a new
// connection with its API version (`V…`) and the client's handle (`H<hex>`). Frequencies
// are MHz with six decimals (1 Hz). A radio is found by its VITA-49 discovery broadcast
// on UDP 4992, whose payload is the same space-separated `key=value` list.
// Pure and stateless (apart from `FlexRadioState`, a value type), so it's unit-testable.

/// One line received from a SmartSDR radio.
enum FlexLine: Equatable, Sendable {
    /// `V<version>` — the radio's API protocol version, sent once on connect.
    case version(String)
    /// `H<hex>` — this client's handle, sent once on connect.
    case handle(UInt32)
    /// `R<seq>|<hex status>|<message>` — the answer to command `seq` (status 0 = OK).
    case reply(seq: Int, status: UInt32, message: String)
    /// `S<hex handle>|<object …>` — a status update (`handle` is the client that caused it).
    case status(handle: UInt32, body: String)
    /// `M<hex code>|<text>` — a radio message (warnings, errors).
    case message(code: UInt32, text: String)
    case unknown(String)
}

/// A parsed status body: the leading words (`slice 0`, `radio`, `client 0x… connected`)
/// and the `key=value` pairs that follow (quoted values keep their spaces).
struct FlexStatus: Equatable, Sendable {
    var words: [String]
    var values: [String: String]
    var object: String { words.first ?? "" }
}

/// What OrbitDeck tracks about one slice (receiver) from its status lines.
struct FlexSlice: Equatable, Sendable {
    let index: Int
    var inUse = true
    var frequencyHz: Int64 = 0
    var mode = ""
    var tx = false
    var active = false
    var rxAnt = ""
    var txAnt = ""
    var antList: [String] = []
    var txAntList: [String] = []
    /// The GUI client (handle) that owns the slice, when the radio says.
    var clientHandle: UInt32?

    /// Fold one status line's values into the slice.
    mutating func apply(_ kv: [String: String]) {
        if let v = kv["in_use"] { inUse = v == "1" }
        if let v = kv["RF_frequency"], let hz = FlexProtocol.hz(fromMHz: v) { frequencyHz = hz }
        if let v = kv["mode"] { mode = v.uppercased() }
        if let v = kv["tx"] { tx = v == "1" }
        if let v = kv["active"] { active = v == "1" }
        if let v = kv["rxant"] { rxAnt = v }
        if let v = kv["txant"] { txAnt = v }
        if let v = kv["ant_list"] { antList = FlexProtocol.list(v) }
        if let v = kv["tx_ant_list"] { txAntList = FlexProtocol.list(v) }
        if let v = kv["client_handle"] { clientHandle = FlexProtocol.hex(v) }
    }
}

/// A radio heard on the network (its VITA-49 discovery broadcast).
struct FlexDiscoveredRadio: Identifiable, Equatable, Sendable {
    var id: String { serial.isEmpty ? ip : serial }
    var ip: String
    var port: Int
    var model: String
    var serial: String
    var nickname: String
    var callsign: String
    var version: String
    var status: String
    /// Hosts/programs of the GUI clients (SmartSDR, Maestro) using it, if any.
    var guiClients: [String]
    /// "FLEX-6600 · K1ABC Station (192.168.1.20)".
    var title: String {
        var name = model.isEmpty ? "FlexRadio" : model
        let label = [callsign, nickname].filter { !$0.isEmpty }.joined(separator: " ")
        if !label.isEmpty { name += " · \(label)" }
        return "\(name) (\(ip))"
    }
}

/// A tune this client sent that the radio hasn't answered yet.
struct FlexPendingTune: Equatable, Sendable {
    let seq: Int
    let hz: Int64
}

/// What a SmartSDR radio has told this client so far. A value type the transport keeps
/// behind its lock; the controller reads snapshots, so dial reads cost no radio traffic.
struct FlexRadioState: Equatable, Sendable {
    var version = ""
    var handle: UInt32?
    var slices: [Int: FlexSlice] = [:]
    /// `radio …` status values (`full_duplex_enabled`, `slices`, `nickname`, …).
    var radio: [String: String] = [:]
    /// `transmit …` status values (`rfpower`, …).
    var transmit: [String: String] = [:]
    /// `interlock state=…` (READY, PTT_REQUESTED, TRANSMITTING, UNKEY_REQUESTED, …).
    var interlockState = ""
    /// Clients by handle (`client 0x… connected client_id=… program=… station=…`).
    var clients: [UInt32: [String: String]] = [:]
    /// Tunes this client sent whose reply hasn't arrived, by slice. Until the reply, a
    /// slice status reporting another frequency predates the tune and is ignored, so
    /// follow-the-dial never mistakes our own retune for an operator move.
    var pendingTunes: [Int: FlexPendingTune] = [:]

    /// Slices in use, by index.
    var activeSlices: [FlexSlice] { slices.values.filter(\.inUse).sorted { $0.index < $1.index } }
    /// The slice the radio transmits on, if any.
    var txSlice: FlexSlice? { activeSlices.first { $0.tx } }
    var transmitting: Bool { interlockState == "TRANSMITTING" }
    var fullDuplexEnabled: Bool? { radio["full_duplex_enabled"].map { $0 == "1" } }
    /// GUI clients (SmartSDR, Maestro, …): the ones that report a `client_id`.
    var guiClients: [(handle: UInt32, id: String, program: String, station: String)] {
        clients.compactMap { h, kv in
            guard let id = kv["client_id"], !id.isEmpty, kv["gui"] != "0" else { return nil }
            return (h, id, kv["program"] ?? "", kv["station"] ?? "")
        }.sorted { $0.handle < $1.handle }
    }
    /// Antennas the radio offers for receive / transmit (from any slice's lists).
    var rxAntennas: [String] { activeSlices.first { !$0.antList.isEmpty }?.antList ?? [] }
    var txAntennas: [String] { activeSlices.first { !$0.txAntList.isEmpty }?.txAntList ?? [] }

    /// Record a command this client is about to send (only tunes are tracked).
    mutating func noteSent(seq: Int, command: String) {
        guard let (slice, hz) = FlexProtocol.parseTune(command) else { return }
        pendingTunes[slice] = FlexPendingTune(seq: seq, hz: hz)
        if var s = slices[slice] { s.frequencyHz = hz; slices[slice] = s }
    }

    /// Fold one received line into the state.
    mutating func ingest(_ line: FlexLine) {
        switch line {
        case .version(let v): version = v
        case .handle(let h): handle = h
        case .reply(let seq, _, _):
            for (slice, p) in pendingTunes where p.seq == seq { pendingTunes[slice] = nil }
        case .status(_, let body):
            guard let st = FlexProtocol.parseStatus(body) else { return }
            apply(st)
        case .message, .unknown:
            break
        }
    }

    private mutating func apply(_ st: FlexStatus) {
        switch st.object {
        case "slice":
            guard st.words.count >= 2, let n = Int(st.words[1]) else { return }
            var kv = st.values
            if let p = pendingTunes[n], let v = kv["RF_frequency"], FlexProtocol.hz(fromMHz: v) != p.hz {
                kv["RF_frequency"] = nil      // predates our tune (see `pendingTunes`)
            }
            var s = slices[n] ?? FlexSlice(index: n)
            s.apply(kv)
            slices[n] = s
            if !s.inUse { pendingTunes[n] = nil }
        case "radio":
            radio.merge(st.values) { _, new in new }
        case "transmit":
            transmit.merge(st.values) { _, new in new }
        case "interlock":
            if let v = st.values["state"] { interlockState = v.uppercased() }
        case "client":
            guard st.words.count >= 2, let h = FlexProtocol.hex(st.words[1]) else { return }
            if st.words.contains("disconnected") { clients[h] = nil; return }
            clients[h, default: [:]].merge(st.values) { _, new in new }
        default:
            break
        }
    }
}

enum FlexProtocol {
    static let port: UInt16 = 4992
    /// FlexRadio's IEEE OUI in the VITA-49 class ID, and the discovery packet class code.
    static let oui: UInt32 = 0x001C2D
    static let discoveryClassCode: UInt16 = 0xFFFF

    // MARK: Lines

    /// The wire form of command `seq`.
    static func commandLine(seq: Int, _ command: String) -> String { "C\(seq)|\(command)\n" }

    static func parseLine(_ raw: String) -> FlexLine {
        let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n\0"))
        guard let first = line.first else { return .unknown(line) }
        let rest = String(line.dropFirst())
        switch first {
        case "V": return .version(rest)
        case "H": return hex(rest).map { .handle($0) } ?? .unknown(line)
        case "R":
            let parts = rest.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, let seq = Int(parts[0]), let status = hex(parts[1]) else { return .unknown(line) }
            var message = parts.count > 2 ? parts[2] : ""
            // A debug string may follow the message after another `|`.
            if let bar = message.firstIndex(of: "|") { message = String(message[..<bar]) }
            return .reply(seq: seq, status: status, message: message)
        case "S", "M":
            guard let bar = rest.firstIndex(of: "|"), let h = hex(String(rest[..<bar])) else { return .unknown(line) }
            let body = String(rest[rest.index(after: bar)...])
            return first == "S" ? .status(handle: h, body: body) : .message(code: h, text: body)
        default:
            return .unknown(line)
        }
    }

    /// Hex number with or without `0x` (handles, status codes).
    static func hex(_ s: String) -> UInt32? {
        let t = s.trimmingCharacters(in: .whitespaces)
        let digits = t.hasPrefix("0x") || t.hasPrefix("0X") ? String(t.dropFirst(2)) : t
        guard !digits.isEmpty else { return nil }
        return UInt32(digits, radix: 16)
    }

    /// Split a status body into words and `key=value` pairs. Values may be double-quoted
    /// to carry spaces; the quotes are removed.
    static func parseKeyValues(_ body: String) -> FlexStatus {
        var tokens: [String] = []
        var current = ""
        var quoted = false
        var started = false
        for ch in body {
            if ch == "\"" { quoted.toggle(); started = true; continue }
            if !quoted, ch == " " || ch == "\t" {
                if started { tokens.append(current); current = ""; started = false }
                continue
            }
            current.append(ch); started = true
        }
        if started { tokens.append(current) }
        var words: [String] = []
        var values: [String: String] = [:]
        for t in tokens {
            if let eq = t.firstIndex(of: "=") {
                values[String(t[..<eq])] = String(t[t.index(after: eq)...])
            } else {
                words.append(t)
            }
        }
        return FlexStatus(words: words, values: values)
    }

    static func parseStatus(_ body: String) -> FlexStatus? {
        let st = parseKeyValues(body)
        return st.words.isEmpty ? nil : st
    }

    /// Comma-separated list (`ant_list=ANT1,ANT2,RX_A`).
    static func list(_ s: String) -> [String] { s.split(separator: ",").map(String.init).filter { !$0.isEmpty } }

    /// Which slices a link uses: the downlink (`rx`) and uplink (`tx`) slice, nil where the
    /// leg isn't driven, and whether each still has to be opened (`slice create`).
    struct SlicePlan: Equatable, Sendable {
        var rx: Int?
        var tx: Int?
        var createRx = false
        var createTx = false
    }

    /// Choose the slices for `leg` from the open ones. A chosen slice (`wantRx`/`wantTx`
    /// ≥ 0) is used when it's open; otherwise automatic: the radio's transmit slice
    /// carries the uplink and the lowest other slice the downlink. Both legs always get
    /// two distinct slices; whatever is missing is created.
    static func planSlices(leg: RigRole, available: [Int], txSlice: Int?, wantRx: Int, wantTx: Int) -> SlicePlan {
        let open = Array(Set(available)).sorted()
        let needRx = leg != .uplink, needTx = leg != .downlink
        var rx: Int? = needRx && wantRx >= 0 && open.contains(wantRx) ? wantRx : nil
        var tx: Int? = needTx && wantTx >= 0 && open.contains(wantTx) ? wantTx : nil
        if leg == .both, let r = rx, tx == r { tx = nil }
        if needTx, tx == nil {
            if let t = txSlice, open.contains(t), t != rx {
                tx = t
            } else if leg == .uplink {
                tx = open.first
            } else if let r = rx {
                tx = open.first { $0 != r }
            } else if open.count >= 2 {
                tx = open.last          // the lowest stays the downlink
            }
        }
        if needRx, rx == nil {
            // Downlink only: rather not the transmit slice, but any slice will do.
            rx = open.first { $0 != tx && (leg != .downlink || $0 != txSlice) } ?? (leg == .downlink ? open.first : nil)
        }
        return SlicePlan(rx: needRx ? rx : nil, tx: needTx ? tx : nil,
                         createRx: needRx && rx == nil, createTx: needTx && tx == nil)
    }

    /// Slice indices from a `slice list` reply ("0 1 3").
    static func sliceIndices(_ message: String) -> [Int] {
        message.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Int($0) }
    }

    // MARK: Frequencies

    /// Hz as MHz with six decimals ("145.900000"), exact (no floating point).
    static func mhz(_ hz: Int64) -> String {
        let h = max(0, hz)
        let frac = String(h % 1_000_000)
        return "\(h / 1_000_000)." + String(repeating: "0", count: 6 - frac.count) + frac
    }

    /// A MHz string as Hz, rounded to 1 Hz ("145.9" → 145_900_000).
    static func hz(fromMHz s: String) -> Int64? {
        let t = s.trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = parts.first, !(whole.isEmpty && parts.count < 2),
              whole.allSatisfy({ $0.isASCII && $0.isNumber }), let w = Int64(whole.isEmpty ? "0" : String(whole)) else { return nil }
        var frac: Int64 = 0
        if parts.count == 2 {
            let digits = parts[1]
            guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            let padded = (String(digits) + "0000000").prefix(7)        // 6 digits + 1 to round
            guard let v = Int64(padded) else { return nil }
            frac = (v + 5) / 10
        }
        return w * 1_000_000 + frac
    }

    // MARK: Modes

    /// The SmartSDR mode for an OrbitDeck mode (`data` = the DIGU/DIGL/DFM data path).
    static func mode(_ m: RigMode, data: Bool = false) -> String {
        switch m {
        case .usb: data ? "DIGU" : "USB"
        case .lsb: data ? "DIGL" : "LSB"
        case .cw: "CW"
        case .fm: data ? "DFM" : "FM"
        case .fmn: data ? "DFM" : "NFM"
        case .am: "AM"
        case .data: "DIGU"
        }
    }

    /// OrbitDeck's mode for a SmartSDR mode name, or nil (RTTY, FDV, …).
    static func rigMode(_ token: String) -> RigMode? {
        switch token.uppercased() {
        case "USB": .usb
        case "LSB": .lsb
        case "CW": .cw
        case "FM": .fm
        case "NFM": .fmn
        case "AM", "SAM": .am
        case "DIGU", "DIGL", "DFM": .data
        default: nil
        }
    }

    /// Slice letter as SmartSDR shows it (0 = A).
    static func sliceLetter(_ index: Int) -> String {
        guard (0..<26).contains(index), let u = UnicodeScalar(65 + index) else { return "\(index)" }
        return String(Character(u))
    }

    // MARK: Commands

    static let subscriptions = ["sub radio all", "sub slice all", "sub tx all", "sub client all"]
    static let keepaliveEnable = "keepalive enable"
    static let ping = "ping"
    static let sliceList = "slice list"
    static func clientProgram(_ name: String) -> String { "client program \(name)" }
    static func clientBind(_ clientID: String) -> String { "client bind client_id=\(clientID)" }

    static func tune(slice: Int, hz: Int64) -> String { "slice tune \(slice) \(mhz(hz))" }
    static func setMode(slice: Int, _ m: RigMode, data: Bool = false) -> String { "slice set \(slice) mode=\(mode(m, data: data))" }
    static func setTX(slice: Int) -> String { "slice set \(slice) tx=1" }
    static func setRxAntenna(slice: Int, _ ant: String) -> String { "slice set \(slice) rxant=\(ant)" }
    static func setTxAntenna(slice: Int, _ ant: String) -> String { "slice set \(slice) txant=\(ant)" }
    static func createSlice(hz: Int64?, antenna: String?, mode m: RigMode?) -> String {
        var s = "slice create"
        if let hz, hz > 0 { s += " freq=\(mhz(hz))" }
        if let antenna, !antenna.isEmpty { s += " ant=\(antenna)" }
        if let m { s += " mode=\(mode(m))" }
        return s
    }
    static func removeSlice(_ slice: Int) -> String { "slice remove \(slice)" }
    static func fullDuplex(_ on: Bool) -> String { "radio set full_duplex_enabled=\(on ? 1 : 0)" }
    static func xmit(_ on: Bool) -> String { "xmit \(on ? 1 : 0)" }
    /// Uplink CTCSS on a slice: `fm_tone_mode=CTCSS_TX fm_tone_value=<Hz>` (or OFF).
    static func tone(slice: Int, on: Bool, hz: Double) -> String {
        on ? "slice set \(slice) fm_tone_mode=CTCSS_TX fm_tone_value=" + String(format: "%.1f", hz)
           : "slice set \(slice) fm_tone_mode=OFF"
    }

    /// The slice and Hz of a `slice tune <n> <MHz>` (or `slice t`) command we sent.
    static func parseTune(_ command: String) -> (slice: Int, hz: Int64)? {
        let w = command.split(separator: " ").map(String.init)
        guard w.count >= 4, w[0] == "slice", w[1] == "tune" || w[1] == "t",
              let n = Int(w[2]), let hz = hz(fromMHz: w[3]) else { return nil }
        return (n, hz)
    }

    // MARK: CWX (the radio's CW keyer)

    /// Characters per `cwx send` command.
    static let cwChunk = 30
    /// `cwx send "<text>"`: filtered text with each space sent as 0x7F, the API's word
    /// space inside the quoted string.
    static func cwxSend(_ text: String) -> [String] {
        CATCodec.cwChunks(CATCodec.cwSendable(text, dialect: .flex), size: cwChunk).map { chunk in
            "cwx send \"" + chunk.replacingOccurrences(of: " ", with: "\u{7F}") + "\""
        }
    }
    static let cwxClear = "cwx clear"
    /// `cwx wpm <n>`, clamped to 5–100 WPM.
    static func cwxSpeed(_ wpm: Int) -> String { "cwx wpm \(min(100, max(5, wpm)))" }

    // MARK: Discovery (VITA-49)

    /// The radio in a VITA-49 discovery datagram, or nil when it isn't one. Layout: a
    /// 32-bit header (packet type in the top nibble of byte 0, class-ID flag 0x08 and
    /// trailer flag 0x04; TSI and TSF in the top four bits of byte 1; the packet size in
    /// 32-bit words in bytes 2–3), a stream ID (packet types 1 and 3), the 64-bit class
    /// ID (OUI 0x001C2D in its low 24 bits, packet class code 0xFFFF in the last 16), the
    /// timestamps TSI/TSF call for (4 and 8 bytes), then the ASCII `key=value` payload.
    /// `sender` fills in the IP when the payload has none.
    static func parseDiscovery(_ bytes: [UInt8], from sender: String? = nil) -> FlexDiscoveredRadio? {
        guard bytes.count >= 16 else { return nil }
        let type = bytes[0] >> 4
        let hasClass = bytes[0] & 0x08 != 0
        let hasTrailer = bytes[0] & 0x04 != 0
        let tsi = (bytes[1] >> 6) & 0x03
        let tsf = (bytes[1] >> 4) & 0x03
        let words = Int(bytes[2]) << 8 | Int(bytes[3])
        guard hasClass, (1...5).contains(type) else { return nil }
        var offset = 4
        if type == 1 || type == 3 { offset += 4 }
        guard bytes.count >= offset + 8 else { return nil }
        let oui = UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
        let packetClass = UInt16(bytes[offset + 6]) << 8 | UInt16(bytes[offset + 7])
        guard oui == Self.oui, packetClass == discoveryClassCode else { return nil }
        offset += 8
        if tsi != 0 { offset += 4 }
        if tsf != 0 { offset += 8 }
        var end = words > 0 ? min(bytes.count, words * 4) : bytes.count
        if hasTrailer { end -= 4 }
        guard end > offset else { return nil }
        let text = String(decoding: bytes[offset..<end].filter { $0 != 0 }, as: UTF8.self)
        return discoveryRadio(payload: text, from: sender)
    }

    /// The radio described by a discovery payload (`model=FLEX-6600 serial=… ip=…`).
    /// Values carry a space as 0x7F (nicknames, station names).
    static func discoveryRadio(payload: String, from sender: String? = nil) -> FlexDiscoveredRadio? {
        let kv = parseKeyValues(payload).values.mapValues { $0.replacingOccurrences(of: "\u{7F}", with: " ") }
        let ip = kv["ip"].flatMap { $0.isEmpty ? nil : $0 } ?? sender ?? ""
        guard !ip.isEmpty, kv["model"] != nil || kv["serial"] != nil else { return nil }
        let hosts = list(kv["gui_client_hosts"] ?? "")
        let programs = list(kv["gui_client_programs"] ?? "")
        return FlexDiscoveredRadio(ip: ip, port: Int(kv["port"] ?? "") ?? Int(port), model: kv["model"] ?? "",
                                   serial: kv["serial"] ?? "", nickname: kv["nickname"] ?? "",
                                   callsign: kv["callsign"] ?? "", version: kv["version"] ?? "",
                                   status: kv["status"] ?? "", guiClients: hosts.isEmpty ? programs : hosts)
    }
}

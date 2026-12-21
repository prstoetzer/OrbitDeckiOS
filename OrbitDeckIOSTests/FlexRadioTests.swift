import Testing
import Foundation
import Network
@testable import OrbitDeck

// MARK: - FlexRadio SmartSDR: command formatting, line/status parsing, discovery

struct FlexProtocolTests {

    // MARK: Frequencies

    @Test func frequenciesAreMHzWithSixDecimals() {
        #expect(FlexProtocol.mhz(145_900_000) == "145.900000")
        #expect(FlexProtocol.mhz(14_074_001) == "14.074001")
        #expect(FlexProtocol.mhz(435_000_050) == "435.000050")
        #expect(FlexProtocol.mhz(1_268_123_456) == "1268.123456")
        #expect(FlexProtocol.mhz(999) == "0.000999")
        #expect(FlexProtocol.mhz(-5) == "0.000000")
    }

    @Test func mhzStringsParseToTheHertz() {
        #expect(FlexProtocol.hz(fromMHz: "145.900000") == 145_900_000)
        #expect(FlexProtocol.hz(fromMHz: "145.9") == 145_900_000)
        #expect(FlexProtocol.hz(fromMHz: "14.074001") == 14_074_001)
        #expect(FlexProtocol.hz(fromMHz: "10") == 10_000_000)
        #expect(FlexProtocol.hz(fromMHz: "435.0000005") == 435_000_001)     // rounds the 7th decimal
        #expect(FlexProtocol.hz(fromMHz: "435.0000004") == 435_000_000)
        #expect(FlexProtocol.hz(fromMHz: "") == nil)
        #expect(FlexProtocol.hz(fromMHz: "abc") == nil)
        #expect(FlexProtocol.hz(fromMHz: "14.07x") == nil)
        // Round trip at 1 Hz resolution.
        for hz: Int64 in [28_000_001, 145_825_000, 437_800_123, 2_400_100_999] {
            #expect(FlexProtocol.hz(fromMHz: FlexProtocol.mhz(hz)) == hz)
        }
    }

    // MARK: Commands

    @Test func tuneAndSliceCommands() {
        #expect(FlexProtocol.tune(slice: 0, hz: 145_912_345) == "slice tune 0 145.912345")
        #expect(FlexProtocol.tune(slice: 3, hz: 435_250_000) == "slice tune 3 435.250000")
        #expect(FlexProtocol.setTX(slice: 1) == "slice set 1 tx=1")
        #expect(FlexProtocol.setRxAntenna(slice: 0, "ANT1") == "slice set 0 rxant=ANT1")
        #expect(FlexProtocol.setTxAntenna(slice: 1, "XVTA") == "slice set 1 txant=XVTA")
        #expect(FlexProtocol.removeSlice(2) == "slice remove 2")
        #expect(FlexProtocol.createSlice(hz: 145_900_000, antenna: "ANT2", mode: .usb) == "slice create freq=145.900000 ant=ANT2 mode=USB")
        #expect(FlexProtocol.createSlice(hz: nil, antenna: nil, mode: nil) == "slice create")
        #expect(FlexProtocol.fullDuplex(true) == "radio set full_duplex_enabled=1")
        #expect(FlexProtocol.fullDuplex(false) == "radio set full_duplex_enabled=0")
        #expect(FlexProtocol.xmit(true) == "xmit 1")
        #expect(FlexProtocol.xmit(false) == "xmit 0")
        #expect(FlexProtocol.clientBind("ABCD-1234") == "client bind client_id=ABCD-1234")
        #expect(FlexProtocol.commandLine(seq: 42, "slice list") == "C42|slice list\n")
    }

    @Test func modesMapToSmartSDRNames() {
        let plain: [RigMode: String] = [.usb: "USB", .lsb: "LSB", .cw: "CW", .fm: "FM", .fmn: "NFM", .am: "AM", .data: "DIGU"]
        for (mode, token) in plain {
            #expect(FlexProtocol.mode(mode) == token)
            #expect(FlexProtocol.setMode(slice: 2, mode) == "slice set 2 mode=\(token)")
        }
        #expect(FlexProtocol.mode(.usb, data: true) == "DIGU")
        #expect(FlexProtocol.mode(.lsb, data: true) == "DIGL")
        #expect(FlexProtocol.mode(.fmn, data: true) == "DFM")
        #expect(FlexProtocol.rigMode("usb") == .usb)
        #expect(FlexProtocol.rigMode("NFM") == .fmn)
        #expect(FlexProtocol.rigMode("SAM") == .am)
        #expect(FlexProtocol.rigMode("DIGL") == .data)
        #expect(FlexProtocol.rigMode("RTTY") == nil)
    }

    @Test func toneCommands() {
        #expect(FlexProtocol.tone(slice: 1, on: true, hz: 67) == "slice set 1 fm_tone_mode=CTCSS_TX fm_tone_value=67.0")
        #expect(FlexProtocol.tone(slice: 1, on: true, hz: 88.5) == "slice set 1 fm_tone_mode=CTCSS_TX fm_tone_value=88.5")
        #expect(FlexProtocol.tone(slice: 1, on: false, hz: 0) == "slice set 1 fm_tone_mode=OFF")
    }

    @Test func parseTuneRecognizesOurOwnTunes() {
        let a = FlexProtocol.parseTune("slice tune 0 145.900000")
        #expect(a?.slice == 0 && a?.hz == 145_900_000)
        let b = FlexProtocol.parseTune("slice t 2 14.074")
        #expect(b?.slice == 2 && b?.hz == 14_074_000)
        #expect(FlexProtocol.parseTune("slice set 0 mode=USB") == nil)
        #expect(FlexProtocol.parseTune("xmit 1") == nil)
    }

    @Test func cwxSendUsesDelForSpacesAndChunks() {
        #expect(FlexProtocol.cwxSend("cq de w1aw") == ["cwx send \"CQ\u{7F}DE\u{7F}W1AW\""])
        #expect(FlexProtocol.cwxSend("tu✓ 73#") == ["cwx send \"TU\u{7F}73\""])
        #expect(FlexProtocol.cwxSend("###").isEmpty)
        let long = String(repeating: "ABCDEFGHIJ", count: 7)          // 70 characters
        let chunks = FlexProtocol.cwxSend(long)
        #expect(chunks.count == 3)
        #expect(chunks[2] == "cwx send \"ABCDEFGHIJ\"")
        #expect(FlexProtocol.cwxSpeed(22) == "cwx wpm 22")
        #expect(FlexProtocol.cwxSpeed(1) == "cwx wpm 5")
        #expect(FlexProtocol.cwxSpeed(500) == "cwx wpm 100")
        #expect(FlexProtocol.cwxClear == "cwx clear")
    }

    // MARK: Lines

    @Test func parsesVersionHandleReplyStatusAndMessage() {
        #expect(FlexProtocol.parseLine("V1.4.0.0\n") == .version("1.4.0.0"))
        #expect(FlexProtocol.parseLine("H5A3B7C10") == .handle(0x5A3B7C10))
        #expect(FlexProtocol.parseLine("R12|0|") == .reply(seq: 12, status: 0, message: ""))
        #expect(FlexProtocol.parseLine("R13|0|2") == .reply(seq: 13, status: 0, message: "2"))
        #expect(FlexProtocol.parseLine("R7|50000016|Invalid slice|debug info") == .reply(seq: 7, status: 0x5000_0016, message: "Invalid slice"))
        #expect(FlexProtocol.parseLine("S5A3B7C10|slice 0 RF_frequency=14.100000\r\n")
                == .status(handle: 0x5A3B7C10, body: "slice 0 RF_frequency=14.100000"))
        #expect(FlexProtocol.parseLine("M10000001|Client connected") == .message(code: 0x1000_0001, text: "Client connected"))
        #expect(FlexProtocol.parseLine("Rxx|0|") == .unknown("Rxx|0|"))
        #expect(FlexProtocol.parseLine("hello") == .unknown("hello"))
    }

    @Test func keyValuesKeepQuotedSpaces() {
        let st = FlexProtocol.parseKeyValues("client 0x1234ABCD connected client_id=AB-12 program=\"SmartSDR-Win\" station=\"Main Shack\" empty=")
        #expect(st.words == ["client", "0x1234ABCD", "connected"])
        #expect(st.values["client_id"] == "AB-12")
        #expect(st.values["program"] == "SmartSDR-Win")
        #expect(st.values["station"] == "Main Shack")
        #expect(st.values["empty"] == "")
        #expect(st.object == "client")
        #expect(FlexProtocol.parseStatus("") == nil)
        #expect(FlexProtocol.sliceIndices("0 1 3") == [0, 1, 3])
        #expect(FlexProtocol.sliceIndices("") == [])
        #expect(FlexProtocol.sliceLetter(0) == "A")
        #expect(FlexProtocol.sliceLetter(7) == "H")
    }

    // MARK: State: slice status → dial reads

    @Test func sliceStatusBecomesTheDialRead() {
        var state = FlexRadioState()
        state.ingest(.handle(0x10))
        state.ingest(FlexProtocol.parseLine("S10|slice 0 in_use=1 RF_frequency=145.900000 mode=USB tx=0 rxant=ANT1 txant=ANT1 ant_list=ANT1,ANT2,RX_A tx_ant_list=ANT1,ANT2"))
        state.ingest(FlexProtocol.parseLine("S10|slice 1 in_use=1 RF_frequency=435.250000 mode=LSB tx=1"))
        #expect(state.handle == 0x10)
        #expect(state.slices[0]?.frequencyHz == 145_900_000)
        #expect(state.slices[0]?.mode == "USB")
        #expect(state.slices[1]?.tx == true)
        #expect(state.txSlice?.index == 1)
        #expect(state.rxAntennas == ["ANT1", "ANT2", "RX_A"])
        #expect(state.txAntennas == ["ANT1", "ANT2"])
        // A later partial update moves only what it names (the operator turned the knob).
        state.ingest(FlexProtocol.parseLine("S10|slice 0 RF_frequency=145.901234"))
        #expect(state.slices[0]?.frequencyHz == 145_901_234)
        #expect(state.slices[0]?.mode == "USB")
        // A closed slice drops out of the active list.
        state.ingest(FlexProtocol.parseLine("S10|slice 1 in_use=0"))
        #expect(state.activeSlices.map(\.index) == [0])
        #expect(state.txSlice == nil)
    }

    @Test func ownTuneIsNotMistakenForADialMove() {
        var state = FlexRadioState()
        state.ingest(FlexProtocol.parseLine("S10|slice 0 in_use=1 RF_frequency=145.900000"))
        state.noteSent(seq: 5, command: "slice tune 0 145.910000")
        #expect(state.slices[0]?.frequencyHz == 145_910_000)              // optimistic
        // A status sent before the radio processed the tune is ignored...
        state.ingest(FlexProtocol.parseLine("S10|slice 0 RF_frequency=145.900000 mode=USB"))
        #expect(state.slices[0]?.frequencyHz == 145_910_000)
        #expect(state.slices[0]?.mode == "USB")                          // ...but its other values apply
        // ...the reply clears the pending tune, and later moves are honored.
        state.ingest(.reply(seq: 4, status: 0, message: ""))
        #expect(state.pendingTunes[0] != nil)
        state.ingest(.reply(seq: 5, status: 0, message: ""))
        #expect(state.pendingTunes[0] == nil)
        state.ingest(FlexProtocol.parseLine("S10|slice 0 RF_frequency=145.920000"))
        #expect(state.slices[0]?.frequencyHz == 145_920_000)
    }

    @Test func radioInterlockTransmitAndClients() {
        var state = FlexRadioState()
        state.ingest(FlexProtocol.parseLine("S0|radio slices=4 panadapters=4 full_duplex_enabled=0 nickname=\"Flex Shack\""))
        #expect(state.fullDuplexEnabled == false)
        #expect(state.radio["nickname"] == "Flex Shack")
        state.ingest(FlexProtocol.parseLine("S0|radio full_duplex_enabled=1"))
        #expect(state.fullDuplexEnabled == true)
        #expect(state.radio["slices"] == "4")
        state.ingest(FlexProtocol.parseLine("S0|interlock state=TRANSMITTING source=SW"))
        #expect(state.transmitting)
        state.ingest(FlexProtocol.parseLine("S0|interlock state=READY"))
        #expect(!state.transmitting)
        state.ingest(FlexProtocol.parseLine("S0|transmit rfpower=50 tunepower=10"))
        #expect(state.transmit["rfpower"] == "50")
        state.ingest(FlexProtocol.parseLine("S0|client 0x0000ABCD connected local_ptt=1 client_id=11-22 program=SmartSDR-Win station=Shack"))
        state.ingest(FlexProtocol.parseLine("S0|client 0x00000010 connected program=OrbitDeck"))
        #expect(state.guiClients.map(\.id) == ["11-22"])
        #expect(state.guiClients.first?.station == "Shack")
        state.ingest(FlexProtocol.parseLine("S0|client 0x0000ABCD disconnected forced=0"))
        #expect(state.guiClients.isEmpty)
    }

    // MARK: Slice planning

    @Test func planAdoptsTheTransmitSliceAndAnotherForTheDownlink() {
        let p = FlexProtocol.planSlices(leg: .both, available: [0, 1], txSlice: 1, wantRx: -1, wantTx: -1)
        #expect(p == FlexProtocol.SlicePlan(rx: 0, tx: 1))
        let q = FlexProtocol.planSlices(leg: .both, available: [0, 1], txSlice: 0, wantRx: -1, wantTx: -1)
        #expect(q == FlexProtocol.SlicePlan(rx: 1, tx: 0))
        // No transmit slice yet: the lowest receives, the highest transmits.
        let r = FlexProtocol.planSlices(leg: .both, available: [0, 2, 3], txSlice: nil, wantRx: -1, wantTx: -1)
        #expect(r == FlexProtocol.SlicePlan(rx: 0, tx: 3))
    }

    @Test func planCreatesWhatIsMissing() {
        #expect(FlexProtocol.planSlices(leg: .both, available: [], txSlice: nil, wantRx: -1, wantTx: -1)
                == FlexProtocol.SlicePlan(rx: nil, tx: nil, createRx: true, createTx: true))
        // One slice open (not transmitting): it stays the downlink; the uplink is created.
        #expect(FlexProtocol.planSlices(leg: .both, available: [0], txSlice: nil, wantRx: -1, wantTx: -1)
                == FlexProtocol.SlicePlan(rx: 0, tx: nil, createTx: true))
        // One slice open and it's the transmitter: it carries the uplink; the downlink is created.
        #expect(FlexProtocol.planSlices(leg: .both, available: [0], txSlice: 0, wantRx: -1, wantTx: -1)
                == FlexProtocol.SlicePlan(rx: nil, tx: 0, createRx: true))
    }

    @Test func planHonorsChosenSlicesAndSingleLegs() {
        #expect(FlexProtocol.planSlices(leg: .both, available: [0, 1, 2], txSlice: 1, wantRx: 2, wantTx: 0)
                == FlexProtocol.SlicePlan(rx: 2, tx: 0))
        // A chosen slice that isn't open falls back to automatic.
        #expect(FlexProtocol.planSlices(leg: .both, available: [0, 1], txSlice: 1, wantRx: 5, wantTx: -1)
                == FlexProtocol.SlicePlan(rx: 0, tx: 1))
        // The same slice for both legs isn't allowed.
        #expect(FlexProtocol.planSlices(leg: .both, available: [0, 1], txSlice: nil, wantRx: 1, wantTx: 1)
                == FlexProtocol.SlicePlan(rx: 1, tx: 0))
        #expect(FlexProtocol.planSlices(leg: .downlink, available: [0], txSlice: 0, wantRx: -1, wantTx: -1)
                == FlexProtocol.SlicePlan(rx: 0, tx: nil))
        #expect(FlexProtocol.planSlices(leg: .downlink, available: [0, 1], txSlice: 0, wantRx: -1, wantTx: -1)
                == FlexProtocol.SlicePlan(rx: 1, tx: nil))
        #expect(FlexProtocol.planSlices(leg: .uplink, available: [0, 1], txSlice: nil, wantRx: -1, wantTx: -1)
                == FlexProtocol.SlicePlan(rx: nil, tx: 0))
        #expect(FlexProtocol.planSlices(leg: .uplink, available: [], txSlice: nil, wantRx: -1, wantTx: -1)
                == FlexProtocol.SlicePlan(rx: nil, tx: nil, createTx: true))
    }

    // MARK: Discovery (VITA-49)

    /// A discovery datagram per the documented VITA-49 layout.
    static func discoveryPacket(_ payload: String, tsi: UInt8 = 3, tsf: UInt8 = 1, streamID: Bool = true,
                                oui: UInt32 = 0x001C2D, classCode: UInt16 = 0xFFFF, trailer: Bool = false) -> [UInt8] {
        var body = Array(payload.utf8)
        while body.count % 4 != 0 { body.append(0) }
        let type: UInt8 = streamID ? 3 : 4
        let words = 1 + (streamID ? 1 : 0) + 2 + (tsi != 0 ? 1 : 0) + (tsf != 0 ? 2 : 0) + body.count / 4 + (trailer ? 1 : 0)
        var p: [UInt8] = [type << 4 | 0x08 | (trailer ? 0x04 : 0), tsi << 6 | tsf << 4 | 0x05, UInt8(words >> 8), UInt8(words & 0xFF)]
        if streamID { p += [0x00, 0x00, 0x08, 0x00] }
        p += [0x00, UInt8((oui >> 16) & 0xFF), UInt8((oui >> 8) & 0xFF), UInt8(oui & 0xFF),
              0x53, 0x4C, UInt8(classCode >> 8), UInt8(classCode & 0xFF)]
        if tsi != 0 { p += [0x65, 0x8C, 0x1F, 0x00] }
        if tsf != 0 { p += [UInt8](repeating: 0, count: 8) }
        p += body
        if trailer { p += [0xFF, 0xFF, 0xFF, 0xFF] }
        return p
    }

    static let samplePayload = "discovery_protocol_version=3.0.0.2 model=FLEX-6600 serial=1234-5678-6600-0001 version=3.4.23.1234 nickname=Flex\u{7F}Shack callsign=K1ABC ip=192.168.1.20 port=4992 status=Available inuse_ip= inuse_host= max_slices=4 available_slices=2 gui_client_programs=SmartSDR-Win gui_client_stations=SHACK-PC gui_client_hosts=SHACK-PC"

    @Test func parsesADiscoveryPacket() throws {
        let radio = try #require(FlexProtocol.parseDiscovery(Self.discoveryPacket(Self.samplePayload)))
        #expect(radio.ip == "192.168.1.20")
        #expect(radio.port == 4992)
        #expect(radio.model == "FLEX-6600")
        #expect(radio.serial == "1234-5678-6600-0001")
        #expect(radio.nickname == "Flex Shack")              // 0x7F carries the space
        #expect(radio.callsign == "K1ABC")
        #expect(radio.version == "3.4.23.1234")
        #expect(radio.status == "Available")
        #expect(radio.guiClients == ["SHACK-PC"])
        #expect(radio.title == "FLEX-6600 · K1ABC Flex Shack (192.168.1.20)")
    }

    @Test func discoveryHeaderVariants() {
        let noTimestamps = Self.discoveryPacket(Self.samplePayload, tsi: 0, tsf: 0)
        #expect(FlexProtocol.parseDiscovery(noTimestamps)?.model == "FLEX-6600")
        let noStream = Self.discoveryPacket(Self.samplePayload, streamID: false)
        #expect(FlexProtocol.parseDiscovery(noStream)?.serial == "1234-5678-6600-0001")
        let withTrailer = Self.discoveryPacket(Self.samplePayload, trailer: true)
        #expect(FlexProtocol.parseDiscovery(withTrailer)?.callsign == "K1ABC")
        // The sender's address stands in when the payload has no IP.
        let noIP = Self.discoveryPacket("model=FLEX-8600 serial=99 port=4992")
        #expect(FlexProtocol.parseDiscovery(noIP, from: "10.0.0.7")?.ip == "10.0.0.7")
        #expect(FlexProtocol.parseDiscovery(noIP) == nil)
    }

    @Test func rejectsPacketsThatArentFlexDiscovery() {
        #expect(FlexProtocol.parseDiscovery(Self.discoveryPacket(Self.samplePayload, oui: 0x00_12_34)) == nil)
        #expect(FlexProtocol.parseDiscovery(Self.discoveryPacket(Self.samplePayload, classCode: 0x8005)) == nil)
        var noClass = Self.discoveryPacket(Self.samplePayload)
        noClass[0] &= ~0x08
        #expect(FlexProtocol.parseDiscovery(noClass) == nil)
        #expect(FlexProtocol.parseDiscovery([0x38, 0x50, 0x00]) == nil)
        #expect(FlexProtocol.parseDiscovery(Self.discoveryPacket("hello=world")) == nil)
    }

    // MARK: Catalog and config

    @Test func catalogListsTheFlexRadios() {
        let ids = ["FLEX-6400", "FLEX-6400M", "FLEX-6600", "FLEX-6600M", "FLEX-6700", "FLEX-8400", "FLEX-8400M",
                   "FLEX-8600", "FLEX-8600M", "AU-510", "AU-520"]
        for id in ids {
            let spec = RadioCatalog.spec(id: id)
            #expect(spec?.family == .flex, "\(id)")
            #expect(spec?.fullDuplex == true)
            #expect(spec?.canReadFreq == true)
            #expect(spec?.cwKeyer == .flex)
            #expect(spec?.supportsSplit == false)
            #expect(spec?.hasLan == false)          // not the Icom network transport
        }
        #expect(RadioCatalog.spec(id: "AU-520")?.name == "Aurora AU-520")
        #expect(CATTransportKind.flex.label == String(localized: "FlexRadio SmartSDR (LAN)"))
    }

    @Test func slotFlexSettingsRoundTripAndDefault() throws {
        var slot = RigSlot()
        slot.radioID = "FLEX-6600"; slot.transport = .flex; slot.host = "192.168.1.20"; slot.port = 4992
        slot.flexRxSlice = 0; slot.flexTxSlice = 1; slot.flexRxAntenna = "ANT1"; slot.flexTxAntenna = "XVTA"; slot.flexStation = "Shack"
        let back = try JSONDecoder().decode(RigSlot.self, from: JSONEncoder().encode(slot))
        #expect(back == slot)
        // A config saved before FlexRadio support decodes with automatic slices.
        let old = try JSONDecoder().decode(RigSlot.self, from: Data(#"{"enabled":true,"radioID":"IC-9700","transport":"network"}"#.utf8))
        #expect(old.flexRxSlice == -1 && old.flexTxSlice == -1 && old.flexRxAntenna.isEmpty && old.flexStation.isEmpty)
    }
}

// MARK: - A fake SmartSDR radio on localhost

/// Speaks enough of the SmartSDR TCP API to exercise the transport and the controller:
/// greets with V/H, answers every `C<seq>|…` with `R<seq>|0|…`, keeps a slice table and
/// pushes slice status for `sub slice all`, `slice create`, `slice tune` and `tx=1`.
final class FakeFlexRadio: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.fakeflex")
    private let lock = NSLock()
    private var log: [String] = []
    private var connections: [NWConnection] = []
    private var slices: [Int: String]
    private var guiClient: String?
    private var silentCommands: Set<String> = []
    /// Commands the fake won't answer (for timeout tests).
    var silent: Set<String> {
        get { lock.withLock { silentCommands } }
        set { lock.withLock { silentCommands = newValue } }
    }

    var commands: [String] { lock.withLock { log } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    private init(listener: NWListener, slices: [Int: String], guiClient: String?) {
        self.listener = listener; self.slices = slices; self.guiClient = guiClient
    }

    static func start(slices: [Int: String] = [:], guiClient: String? = nil) async throws -> FakeFlexRadio {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        let fake = FakeFlexRadio(listener: l, slices: slices, guiClient: guiClient)
        let once = Once()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            l.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.first() { cont.resume() }
                case .failed(let e): if once.first() { cont.resume(throwing: e) }
                default: break
                }
            }
            l.newConnectionHandler = { c in fake.accept(c) }
            l.start(queue: fake.queue)
        }
        return fake
    }

    func stop() {
        queue.sync {
            for c in connections { c.cancel() }
            connections.removeAll()
            listener.cancel()
        }
    }

    /// Drop every client connection (a radio power-cycle / Wi-Fi drop).
    func dropClients() {
        queue.sync { for c in connections { c.cancel() }; connections.removeAll() }
    }

    /// Push an unsolicited status line (e.g. the operator turning the knob).
    func push(_ body: String) {
        queue.async { self.broadcast("S0000ABCD|\(body)\n") }
    }

    private func broadcast(_ text: String) {
        for c in connections { c.send(content: Data(text.utf8), completion: .idempotent) }
    }

    private func accept(_ c: NWConnection) {
        connections.append(c)
        c.start(queue: queue)
        c.send(content: Data("V1.4.0.0\nH12345678\n".utf8), completion: .idempotent)
        receive(c, buffer: "")
    }

    private func receive(_ c: NWConnection, buffer: String) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer + String(decoding: data ?? Data(), as: UTF8.self)
            while let nl = buf.firstIndex(of: "\n") {
                let line = String(buf[..<nl]); buf = String(buf[buf.index(after: nl)...])
                self.handle(line, on: c)
            }
            if done || error != nil { return }
            self.receive(c, buffer: buf)
        }
    }

    private func handle(_ line: String, on c: NWConnection) {
        guard line.hasPrefix("C"), let bar = line.firstIndex(of: "|"),
              let seq = Int(line[line.index(after: line.startIndex)..<bar]) else { return }
        let cmd = String(line[line.index(after: bar)...])
        lock.withLock { log.append(cmd) }
        if silent.contains(cmd) { return }
        var out = ""
        var message = ""
        let w = cmd.split(separator: " ").map(String.init)
        switch true {
        case cmd == "sub slice all":
            for (n, body) in slices.sorted(by: { $0.key < $1.key }) { out += "S0000ABCD|slice \(n) \(body)\n" }
        case cmd == "sub client all":
            if let g = guiClient { out += "S0000ABCD|client 0x0000ABCD connected \(g)\n" }
        case cmd == "sub radio all":
            out += "S0000ABCD|radio slices=4 panadapters=4 full_duplex_enabled=0\n"
        case cmd == "slice list":
            message = slices.keys.sorted().map(String.init).joined(separator: " ")
        case cmd.hasPrefix("slice create"):
            let n = (0..<8).first { slices[$0] == nil } ?? 7
            slices[n] = "in_use=1 RF_frequency=0.000000 mode=USB tx=0 ant_list=ANT1,ANT2 tx_ant_list=ANT1,ANT2"
            message = "\(n)"
            out += "S0000ABCD|slice \(n) \(slices[n]!)\n"
        case cmd.hasPrefix("slice remove"), w.count == 3 && w[0] == "slice" && w[1] == "r":
            if let n = Int(w.last ?? "") { slices[n] = nil; out += "S0000ABCD|slice \(n) in_use=0\n" }
        case w.count >= 4 && w[0] == "slice" && w[1] == "tune":
            out += "S0000ABCD|slice \(w[2]) RF_frequency=\(w[3])\n"
        case w.count >= 4 && w[0] == "slice" && w[1] == "set" && w[3] == "tx=1":
            for n in slices.keys { out += "S0000ABCD|slice \(n) tx=\(String(n) == w[2] ? 1 : 0)\n" }
        default:
            break
        }
        c.send(content: Data("R\(seq)|0|\(message)\n\(out)".utf8), completion: .idempotent)
    }

    /// First-call latch for the listener's state handler.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func first() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }
}

/// Poll `condition` until it holds (or `timeout` passes).
@MainActor
func flexWait(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

/// Records whether the transport reported a drop.
final class DropFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var fired: Bool { lock.withLock { value } }
    func fire() { lock.withLock { value = true } }
}

// MARK: - Transport and controller against the fake radio

@MainActor
@Suite(.serialized)
struct FlexTransportTests {

    @Test func connectMatchesRepliesToSequenceNumbers() async throws {
        let radio = try await FakeFlexRadio.start(slices: [0: "in_use=1 RF_frequency=145.900000 mode=USB tx=1"])
        defer { radio.stop() }
        let t = FlexTransport(host: "127.0.0.1", port: radio.port)
        try await t.connect()
        defer { Task { await t.disconnect() } }
        #expect(t.isConnected)
        #expect(t.state.handle == 0x12345678)
        #expect(t.state.version == "1.4.0.0")
        // The transport registers itself and enables the keepalive on connect.
        #expect(await flexWait { radio.commands.contains("client program OrbitDeck") && radio.commands.contains("keepalive enable") })

        let sub = await t.command("sub slice all")
        #expect(sub?.ok == true)
        #expect(await flexWait { t.state.slices[0]?.frequencyHz == 145_900_000 })
        let created = await t.command("slice create")
        #expect(created == FlexTransport.Reply(status: 0, message: "1"))
        let list = await t.command("slice list")
        #expect(list.map { FlexProtocol.sliceIndices($0.message) } == [0, 1])

        // Fire-and-forget send, then the status echo updates the slice.
        try await t.send(Array("slice tune 1 435.250000".utf8))
        #expect(await flexWait { t.state.slices[1]?.frequencyHz == 435_250_000 && t.state.pendingTunes.isEmpty })

        // An unanswered command times out instead of hanging.
        radio.silent = ["slice set 0 mode=CW"]
        let start = Date()
        let none = await t.command("slice set 0 mode=CW", timeout: 0.3)
        #expect(none == nil)
        #expect(Date().timeIntervalSince(start) < 2)
        // The keepalive pings each second.
        #expect(await flexWait(3) { radio.commands.contains("ping") })
    }

    @Test func connectFailsWithoutARadio() async {
        let t = FlexTransport(host: "127.0.0.1", port: 1, connectTimeout: 3)
        await #expect(throws: (any Error).self) { try await t.connect() }
        #expect(!t.isConnected)
    }

    @Test func dropIsReported() async throws {
        let radio = try await FakeFlexRadio.start()
        defer { radio.stop() }
        let t = FlexTransport(host: "127.0.0.1", port: radio.port)
        let dropped = DropFlag()
        t.onDisconnect = { dropped.fire() }
        try await t.connect()
        radio.dropClients()
        #expect(await flexWait { dropped.fired })
        #expect(!t.isConnected)
    }

    /// The whole path: RigController connects, sets up slices, tunes both legs, follows a
    /// dial move from slice status, keys and unkeys, sends CW, and cleans up.
    @Test func rigControllerDrivesTheFakeRadio() async throws {
        let radio = try await FakeFlexRadio.start(
            slices: [0: "in_use=1 RF_frequency=145.900000 mode=USB tx=0 rxant=ANT1 ant_list=ANT1,ANT2,RX_A tx_ant_list=ANT1,ANT2"],
            guiClient: "local_ptt=1 client_id=11111111-2222 program=SmartSDR-Win station=Shack")
        defer { radio.stop() }
        let key = "orbitdeck.rigConfig"
        let saved = UserDefaults.standard.data(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }

        let rig = RigController()
        var cfg = CATConfig()
        cfg.enabled = true
        cfg.slots[0].enabled = true
        cfg.slots[0].radioID = "FLEX-6600"
        cfg.slots[0].transport = .flex
        cfg.slots[0].host = "127.0.0.1"
        cfg.slots[0].port = Int(radio.port)
        cfg.slots[0].role = .both
        cfg.slots[0].flexTxAntenna = "ANT2"
        cfg.tuning.commandDelayMs = 0
        rig.config = cfg
        rig.connect()
        #expect(await flexWait(10) { rig.connected })
        #expect(rig.errorText.isEmpty)

        let cmds = radio.commands
        #expect(cmds.contains("sub slice all"))
        #expect(cmds.contains("client bind client_id=11111111-2222"))
        // Slice 0 was open (receiving): it carries the downlink; the uplink slice is created.
        #expect(cmds.contains("slice create"))
        #expect(cmds.contains("slice set 1 txant=ANT2"))
        #expect(cmds.contains("slice set 1 tx=1"))
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        #expect(rig.flexInfo[0]?.summary.contains(chinese ? "下行通道 A" : "Downlink slice A") == true)
        #expect(rig.flexInfo[0]?.summary.contains(chinese ? "上行通道 B" : "uplink slice B") == true)
        #expect(rig.cwKeyerDialect == .flex)

        // Tune both legs (through the same sendFreq the Doppler loop uses).
        #expect(await rig.serverSetFrequency(leg: .downlink, hz: 145_912_345, mode: .usb))
        #expect(await rig.serverSetFrequency(leg: .uplink, hz: 435_250_000, mode: .lsb))
        #expect(await flexWait { radio.commands.contains("slice tune 0 145.912345") && radio.commands.contains("slice tune 1 435.250000") })
        #expect(await rig.serverSetMode(leg: .uplink, mode: .lsb))
        #expect(await flexWait { radio.commands.contains("slice set 1 mode=LSB") })

        // Read-back is the slice's status: the operator turns the downlink knob.
        radio.push("slice 0 RF_frequency=145.920000")
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(await rig.serverRigFrequency(leg: .downlink) == 145_920_000)

        // PTT through the transmitter lease.
        let lease = await rig.acquirePTT(.ft4)
        #expect(lease != nil)
        #expect(await flexWait { radio.commands.contains("xmit 1") })
        rig.releasePTT(lease)
        #expect(await flexWait { radio.commands.contains("xmit 0") })

        // CW text through CWX.
        #expect(await rig.cwSendText("cq de w1aw"))
        #expect(await rig.cwSetSpeed(25))
        #expect(await flexWait { radio.commands.contains("cwx send \"CQ\u{7F}DE\u{7F}W1AW\"") && radio.commands.contains("cwx wpm 25") })
        rig.cwStopNow()
        #expect(await flexWait { radio.commands.contains("cwx clear") })

        // Disconnect closes the slice OrbitDeck opened.
        rig.disconnect()
        #expect(await flexWait(5) { !rig.disconnecting && !rig.connected })
        #expect(radio.commands.contains("slice remove 1"))
        #expect(!radio.commands.contains("slice remove 0"))
    }
}

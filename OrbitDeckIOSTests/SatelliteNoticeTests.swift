import Testing
import Foundation
@testable import OrbitDeck

// MARK: - Satellite operating notices and per-satellite TX delay
//
// Covers deriving notices from SatNOGS fields (satellite status, transmitter
// alive/status), severity ordering and merging, the AMSAT "reported, not heard"
// heuristic, the operator's note and TX delay overrides surviving a preferences
// round trip, older preference blobs still decoding, and override-vs-global
// TX delay resolution.

struct SatelliteNoticeTests {

    // MARK: Helpers

    private func transmitter(_ id: String, alive: Bool? = true, status: String? = nil,
                             uplink: Int64 = 145_900_000, description: String = "FM") -> TransponderRecord {
        TransponderRecord(id: id, description: description, downlinkLow: 435_800_000, downlinkHigh: 0,
                          uplinkLow: uplink, uplinkHigh: 0, mode: "FM", invert: false, type: "Transceiver",
                          baud: 0, service: "Amateur", alive: alive, status: status)
    }

    private func notice(_ id: String, _ severity: SatelliteNoticeSeverity, _ source: SatelliteNoticeSource,
                        start: Date? = nil, end: Date? = nil) -> SatelliteNotice {
        SatelliteNotice(id: id, norad: 1, text: id, severity: severity, start: start, end: end, source: source)
    }

    // MARK: Decoding SatNOGS fields

    @Test func transmitterRowDecodesStatusAndAlive() throws {
        let row: [String: Any] = ["uuid": "abc", "description": "FM repeater", "downlink_low": 435_800_000,
                                  "uplink_low": 145_900_000, "mode": "FM", "status": "Invalid", "alive": false]
        let record = try #require(TransponderService.parseRow(row))
        #expect(record.status == "invalid")
        #expect(record.isFlaggedInvalid)
        #expect(!record.isActive)

        // No `alive`: falls back to status; no status at all stays nil (active).
        let fallback = try #require(TransponderService.parseRow(["downlink_low": 145_800_000, "status": "inactive"]))
        #expect(fallback.alive == false && fallback.status == "inactive")
        let bare = try #require(TransponderService.parseRow(["downlink_low": 145_800_000]))
        #expect(bare.status == nil && bare.isActive)
    }

    @Test func cachedTransmitterWithoutStatusStillDecodes() throws {
        let old = #"{"id":"x","description":"FM","downlinkLow":435800000,"downlinkHigh":0,"uplinkLow":0,"uplinkHigh":0,"mode":"FM","invert":false,"type":"","baud":0,"service":""}"#
        let record = try JSONDecoder().decode(TransponderRecord.self, from: Data(old.utf8))
        #expect(record.status == nil && record.alive == nil && record.isActive)
    }

    // MARK: Derivation

    @Test func deadOrReenteredSatelliteIsInactiveAndHidesTransmitterNotices() {
        let txs = [transmitter("a", alive: false, status: "inactive")]
        for status in ["dead", "re-entered", "Decayed"] {
            let notices = SatelliteNotices.derive(norad: 7, satelliteStatus: status, transponders: txs)
            #expect(notices.count == 1)
            #expect(notices.first?.severity == .inactive)
            #expect(notices.first?.source == .database)
        }
    }

    @Test func futureSatelliteIsInfo() {
        let notices = SatelliteNotices.derive(norad: 7, satelliteStatus: "future", transponders: [])
        #expect(notices.map(\.severity) == [.info])
    }

    @Test func aliveSatelliteWithActiveTransmittersHasNoNotices() {
        let notices = SatelliteNotices.derive(norad: 7, satelliteStatus: "alive",
                                              transponders: [transmitter("a"), transmitter("b", alive: nil)])
        #expect(notices.isEmpty)
        #expect(SatelliteNotices.derive(norad: 7, satelliteStatus: nil, transponders: []).isEmpty)
    }

    @Test func allTransmittersInactiveIsAWarning() {
        let notices = SatelliteNotices.derive(norad: 7, satelliteStatus: "alive", transponders: [
            transmitter("a", alive: false, status: "inactive"),
            transmitter("b", alive: false, status: "inactive", uplink: 0, description: "Beacon")
        ])
        #expect(notices.count == 1)
        #expect(notices.first?.severity == .warning)
        #expect(notices.first?.text == String(localized: "All \(2) transmitters are marked inactive in SatNOGS."))
    }

    @Test func manualTransmitterCountsAsActive() {
        // A manual entry (alive nil) keeps "no active transmitters" from firing.
        let notices = SatelliteNotices.derive(norad: 7, satelliteStatus: nil, transponders: [
            transmitter("a", alive: false, status: "inactive"), transmitter("manual", alive: nil)
        ])
        #expect(notices.map(\.severity) == [.info])   // the dead two-way one, as info
    }

    @Test func deadBeaconBesideALiveRepeaterIsNotNews() {
        let notices = SatelliteNotices.derive(norad: 7, satelliteStatus: nil, transponders: [
            transmitter("rpt"), transmitter("bcn", alive: false, status: "inactive", uplink: 0, description: "CW beacon")
        ])
        #expect(notices.isEmpty)
    }

    @Test func invalidTransmitterIsInfoAndNotCountedAsInactive() {
        let notices = SatelliteNotices.derive(norad: 7, satelliteStatus: nil, transponders: [
            transmitter("ok"), transmitter("bad", alive: false, status: "invalid", description: "Old uplink")
        ])
        #expect(notices.count == 1)
        #expect(notices.first?.severity == .info)
        #expect(notices.first?.text.contains("Old uplink") == true)
    }

    // MARK: AMSAT heuristic

    @Test func amsatNoticeOnlyWhenReportedButNotHeard() {
        #expect(SatelliteNotices.amsatNotice(norad: 7, reports: 3, heard: 0, windowHours: 24)?.severity == .info)
        #expect(SatelliteNotices.amsatNotice(norad: 7, reports: 3, heard: 1, windowHours: 24) == nil)
        #expect(SatelliteNotices.amsatNotice(norad: 7, reports: 0, heard: 0, windowHours: 24) == nil)
    }

    // MARK: Ordering and merging

    @Test func severityIsOrdered() {
        #expect(SatelliteNoticeSeverity.info < .warning)
        #expect(SatelliteNoticeSeverity.warning < .inactive)
        #expect(SatelliteNotices.topSeverity([]) == nil)
        #expect(SatelliteNotices.topSeverity([notice("a", .info, .user), notice("b", .warning, .database)]) == .warning)
    }

    @Test func mergeSortsBySeverityThenSourceAndDropsDuplicates() {
        let merged = SatelliteNotices.merge(
            [notice("amsat", .info, .amsatStatus), notice("db-info", .info, .database)],
            [notice("user", .info, .user), notice("db-warn", .warning, .database), notice("db-info", .inactive, .database)]
        )
        // "db-info" appears twice: the first copy (info) wins.
        #expect(merged.map(\.id) == ["db-warn", "user", "db-info", "amsat"])
    }

    @Test func mergeKeepsOnlyCurrentNotices() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let merged = SatelliteNotices.merge([
            notice("past", .warning, .user, end: now.addingTimeInterval(-60)),
            notice("future", .warning, .user, start: now.addingTimeInterval(60)),
            notice("window", .info, .user, start: now.addingTimeInterval(-60), end: now.addingTimeInterval(60)),
            notice("open", .info, .database)
        ], at: now)
        #expect(Set(merged.map(\.id)) == ["window", "open"])
    }

    @Test func emptyUserNoteIsNotShown() {
        let merged = SatelliteNotices.merge([SatelliteUserNote(text: "  ").notice(norad: 1)])
        #expect(merged.isEmpty)
        #expect(SatelliteUserNote(text: " \n").isEmpty)
    }

    // MARK: Persistence

    @Test func userNoteAndTxDelaysRoundTripThroughPreferences() throws {
        var prefs = StorePreferences()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        prefs.satelliteNotes = ["7530": SatelliteUserNote(text: "Mode B today", severity: .warning, start: start, end: nil)]
        prefs.satelliteTxDelays = ["25544": SatelliteTxDelayOverride(packetTxDelayMs: 450, ft4AudioDelayMs: nil)]
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(StorePreferences.self, from: data)
        #expect(decoded.satelliteNotes?["7530"] == SatelliteUserNote(text: "Mode B today", severity: .warning, start: start))
        #expect(decoded.satelliteTxDelays?["25544"]?.packetTxDelayMs == 450)
        #expect(decoded.satelliteTxDelays?["25544"]?.ft4AudioDelayMs == nil)
        #expect(decoded.satelliteNotes?["7530"]?.notice(norad: 7530).source == .user)
    }

    @Test func olderPreferencesWithoutNewKeysDecode() throws {
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(StorePreferences())) as? [String: Any])
        object["satelliteNotes"] = nil
        object["satelliteTxDelays"] = nil
        let decoded = try JSONDecoder().decode(StorePreferences.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.satelliteNotes == nil)
        #expect(decoded.satelliteTxDelays == nil)
    }

    @Test func malformedNoteAndOverrideFieldsDecodeTolerantly() throws {
        let note = try JSONDecoder().decode(SatelliteUserNote.self, from: Data(#"{"text":"Off","severity":9,"start":"soon"}"#.utf8))
        #expect(note.text == "Off" && note.severity == .info && note.start == nil)
        let override = try JSONDecoder().decode(SatelliteTxDelayOverride.self,
                                                from: Data(#"{"packetTxDelayMs":"fast","ft4AudioDelayMs":200}"#.utf8))
        #expect(override.packetTxDelayMs == nil && override.ft4AudioDelayMs == 200)
        let empty = try JSONDecoder().decode(SatelliteTxDelayOverride.self, from: Data("{}".utf8))
        #expect(empty.isEmpty)
    }

    // MARK: TX delay resolution

    @Test func txDelayOverrideWinsOverGlobalAndIsClamped() {
        let packet = SatelliteTxDelayOverride.packetRange
        #expect(SatelliteTxDelayOverride.resolve(override: nil, global: 300, range: packet) == 300)
        #expect(SatelliteTxDelayOverride.resolve(override: 500, global: 300, range: packet) == 500)
        #expect(SatelliteTxDelayOverride.resolve(override: 5, global: 300, range: packet) == 50)
        #expect(SatelliteTxDelayOverride.resolve(override: 5000, global: 300, range: packet) == 1000)
        let ft4 = SatelliteTxDelayOverride.ft4Range
        #expect(SatelliteTxDelayOverride.resolve(override: 0, global: 250, range: ft4) == 0)
        #expect(SatelliteTxDelayOverride.resolve(override: nil, global: 250, range: ft4) == 250)
    }
}

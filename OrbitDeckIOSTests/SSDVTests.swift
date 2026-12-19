import Testing
import Foundation
import UIKit
@testable import OrbitDeck

// SSDV picture receive: base-40 callsigns, CRC-32, Reed-Solomon RS(255,223),
// packet parsing, the JPEG rebuild end to end (with lost packets), and finding
// packets inside AX.25 frames.

/// A small deterministic random generator so failures reproduce.
private struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

/// A colorful test picture as a JPEG (UIKit's encoder: baseline, standard layout).
private func testJPEG(width: Int, height: Int) throws -> [UInt8] {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
        UIColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1).setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        UIColor.yellow.setFill()
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        UIColor.red.setFill()
        ctx.cgContext.fillEllipse(in: CGRect(x: 4, y: 4, width: width / 3, height: height / 3))
    }
    return Array(try #require(image.jpegData(compressionQuality: 0.9)))
}

/// Mean absolute RGB difference between two images of the same size (0…255).
private func meanDifference(_ a: UIImage, _ b: UIImage) throws -> Double {
    func pixels(_ img: UIImage) throws -> (data: [UInt8], w: Int, h: Int) {
        let cg = try #require(img.cgImage)
        let w = cg.width, h = cg.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = try #require(CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (data, w, h)
    }
    let pa = try pixels(a), pb = try pixels(b)
    #expect(pa.w == pb.w && pa.h == pb.h)
    var sum = 0.0, n = 0
    for i in stride(from: 0, to: min(pa.data.count, pb.data.count), by: 4) {
        for c in 0..<3 { sum += abs(Double(pa.data[i + c]) - Double(pb.data[i + c])); n += 1 }
    }
    return sum / Double(max(1, n))
}

/// Wrap bytes as the info field of an AX.25 UI frame (and back through the codec).
private func ax25(_ info: [UInt8]) throws -> AX25Frame {
    let frame = AX25Frame(destination: AX25Address(call: "SSDV"), source: AX25Address(call: "N8HM", ssid: 1), info: info)
    return try #require(AX25Frame.decode(frame.encoded()))
}

struct SSDVCodecTests {
    @Test func base40CallsignRoundTrip() {
        #expect(SSDV.encodeCallsign("AB") == 614)          // 'A' = 14 least significant, 'B' = 15
        #expect(SSDV.decodeCallsign(614) == "AB")
        for call in ["N8HM", "M0XYZ", "YB0X1", "LAPAN", "W1AW", "9V1ABC"] {
            #expect(SSDV.decodeCallsign(SSDV.encodeCallsign(call)) == call)
        }
        #expect(SSDV.encodeCallsign("n8hm") == SSDV.encodeCallsign("N8HM"))
        #expect(SSDV.decodeCallsign(SSDV.encodeCallsign("TOOLONGCALL")) == "TOOLON")
        #expect(SSDV.decodeCallsign(0xF424_0000) == nil)   // beyond 40^6
        #expect(SSDV.decodeCallsign(0xFFFF_FFFF) == nil)
    }

    @Test func crc32MatchesReferenceVector() {
        #expect(SSDV.crc32(Array("123456789".utf8)) == 0xCBF4_3926)
        #expect(SSDV.crc32([UInt8]()) == 0)
    }

    @Test func standardHuffmanTablesAreComplete() {
        for t in [SSDV.dcLuma, SSDV.dcChroma, SSDV.acLuma, SSDV.acChroma] {
            #expect(t.bits.reduce(0, +) == t.values.count)
            // Every symbol round-trips through its code.
            var w = SSDVBitWriter(stuffing: false)
            for v in t.values { t.encode(v, &w) }
            w.flush()
            var r = SSDVBitReader(w.bytes)
            for v in t.values { #expect((try? t.decode(&r)) == v) }
        }
        #expect(SSDV.acLuma.values.count == 162 && SSDV.acChroma.values.count == 162)
    }

    @Test func reedSolomonCorrectsUpTo16Errors() throws {
        var rng = SeededRNG(state: 0x55D5)
        for errors in [0, 1, 2, 8, 15, 16] {
            for _ in 0..<5 {
                let data = (0..<223).map { _ in UInt8.random(in: 0...255, using: &rng) }
                let codeword = data + SSDVReedSolomon.encode(data)
                #expect(codeword.count == 255)
                var damaged = codeword
                for pos in Array(0..<255).shuffled(using: &rng).prefix(errors) {
                    damaged[pos] ^= UInt8.random(in: 1...255, using: &rng)
                }
                let fixed = SSDVReedSolomon.decode(&damaged)
                #expect(fixed == errors)
                #expect(damaged == codeword)
            }
        }
    }

    @Test func reedSolomonReportsTooManyErrors() {
        var rng = SeededRNG(state: 0xBAD)
        for errors in [17, 20, 32, 60] {
            for _ in 0..<5 {
                let data = (0..<223).map { _ in UInt8.random(in: 0...255, using: &rng) }
                var damaged = data + SSDVReedSolomon.encode(data)
                for pos in Array(0..<255).shuffled(using: &rng).prefix(errors) {
                    damaged[pos] ^= UInt8.random(in: 1...255, using: &rng)
                }
                let before = damaged
                #expect(SSDVReedSolomon.decode(&damaged) == nil)
                #expect(damaged == before)           // left untouched on failure
            }
        }
    }

    @Test func parsesFECAndNoFECPackets() throws {
        let payload = (0..<237).map { UInt8($0 & 0xFF) }
        for fec in [true, false] {
            let p = SSDVPacket(fec: fec, callsign: "YB0X1", imageID: 7, packetID: 300, width: 320, height: 240,
                               quality: 5, eoi: true, sampling: 0, mcuOffset: 12, mcuIndex: 1234,
                               payload: Array(payload.prefix(SSDV.payloadSize(fec: fec))))
            let raw = SSDV.build(p)
            #expect(raw.count == 256)
            #expect(raw[0] == 0x55 && raw[1] == (fec ? 0x66 : 0x67))
            let parsed = try #require(SSDV.parse(raw))
            #expect(parsed == p)
            // A flipped payload bit fails the CRC; FEC packets are repaired, no-FEC dropped.
            var bad = raw
            bad[40] ^= 0x10; bad[100] ^= 0xFF; bad[230] ^= 0x01
            if fec {
                let repaired = try #require(SSDV.parse(bad))
                #expect(repaired.repairedBytes == 3)
                #expect(repaired.payload == p.payload)
            } else {
                #expect(SSDV.parse(bad) == nil)
            }
        }
    }

    @Test func rejectsNoise() {
        var rng = SeededRNG(state: 42)
        for _ in 0..<20 {
            var raw = (0..<256).map { _ in UInt8.random(in: 0...255, using: &rng) }
            raw[0] = 0x55; raw[1] = 0x66
            #expect(SSDV.parse(raw) == nil)
        }
        #expect(SSDV.packet(inFrame: Array("=3854.00N/07702.00W`Hello".utf8)) == nil)
    }

    @Test func findsPacketsInAX25FramesWithAndWithoutSync() throws {
        let jpeg = try testJPEG(width: 32, height: 32)
        let packets = try SSDV.encode(jpeg: jpeg, callsign: "N8HM", imageID: 3)
        let raw = try #require(packets.first)
        let expected = try #require(SSDV.parse(raw))
        // Whole packet, sync omitted, after a short satellite header, and a damaged copy.
        var damaged = raw
        for i in stride(from: 20, to: 200, by: 20) { damaged[i] ^= 0x5A }
        let infos: [[UInt8]] = [raw, Array(raw.dropFirst()), [0x01, 0x02, 0x03] + raw,
                                [0xAA, 0xBB] + raw.dropFirst(), damaged]
        for info in infos {
            let frame = try ax25(info)
            let found = try #require(SSDV.packet(inFrame: frame.info))
            #expect(found.payload == expected.payload)
            #expect(found.callsign == "N8HM" && found.imageID == 3 && found.packetID == 0)
        }
    }
}

struct SSDVImageTests {
    @Test func encodesAndRebuildsAllPacketsFaithfully() throws {
        let jpeg = try testJPEG(width: 64, height: 48)
        let original = try #require(UIImage(data: Data(jpeg)))
        for quality in [4, 7] {
            for fec in [true, false] {
                let packets = try SSDV.encode(jpeg: jpeg, callsign: "N8HM", imageID: 9, quality: quality, fec: fec)
                #expect(packets.count >= 1)
                let parsed = packets.compactMap(SSDV.parse)
                #expect(parsed.count == packets.count)
                #expect(parsed.last?.eoi == true)
                #expect(parsed.dropLast().allSatisfy { !$0.eoi })
                var asm = SSDVImageAssembly(first: parsed[0])
                for p in parsed.dropFirst() { asm.add(p) }
                #expect(asm.isComplete)
                #expect(asm.missingRanges.isEmpty)
                let r = asm.render()
                #expect(r.decodedMCUs == r.totalMCUs)
                let image = try #require(UIImage(data: Data(r.jpeg)))
                #expect(image.size == CGSize(width: 64, height: 48))
                // Requantizing to the SSDV tables loses a little detail, not the picture.
                #expect(try meanDifference(image, original) < (quality == 7 ? 8 : 16))
            }
        }
    }

    @Test func rebuildsPartialPictureWithLostPackets() throws {
        let jpeg = try testJPEG(width: 160, height: 128)
        let packets = try SSDV.encode(jpeg: jpeg, callsign: "LAPAN", imageID: 200, quality: 6)
        #expect(packets.count >= 5)
        let parsed = packets.compactMap(SSDV.parse)
        // Lose the first packet, one in the middle and the last (EOI) one.
        let lost: Set<Int> = [0, parsed.count / 2, parsed.count - 1]
        let kept = parsed.enumerated().filter { !lost.contains($0.offset) }.map(\.element)
        var asm = SSDVImageAssembly(first: kept[0])
        for p in kept.dropFirst().reversed() { asm.add(p) }      // order of arrival doesn't matter
        #expect(!asm.isComplete)
        #expect(asm.expectedCount == nil)
        #expect(asm.receivedCount == parsed.count - 3)
        #expect(asm.missingRanges.contains(0...0))
        #expect(asm.missingRanges.contains(parsed.count / 2...parsed.count / 2))
        let r = asm.render()
        #expect(r.decodedMCUs > 0 && r.decodedMCUs < r.totalMCUs)
        let image = try #require(UIImage(data: Data(r.jpeg)))
        #expect(image.size == CGSize(width: 160, height: 128))
        // The missing start is mid gray.
        let cg = try #require(image.cgImage)
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = try #require(CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cg, in: CGRect(x: 0, y: -127, width: 160, height: 128))    // top-left pixel
        #expect(abs(Int(px[0]) - 128) < 6 && abs(Int(px[1]) - 128) < 6 && abs(Int(px[2]) - 128) < 6)
    }

    @Test func survivesGarbageAndOddPackets() throws {
        // A lone continuation packet, a packet claiming an MCU beyond the picture, and
        // random payloads all decode to something (gray) without crashing.
        var rng = SeededRNG(state: 7)
        var p = SSDVPacket(fec: true, callsign: "TEST", imageID: 1, packetID: 0, width: 32, height: 32,
                           quality: 4, eoi: false, sampling: 0, mcuOffset: 0xFF, mcuIndex: 0xFFFF,
                           payload: [UInt8](repeating: 0x00, count: 205))
        var asm = SSDVImageAssembly(first: p)
        for id in 1..<12 {
            p.packetID = UInt16(id)
            p.mcuOffset = Int.random(in: 0...204, using: &rng)
            p.mcuIndex = id == 5 ? 9999 : Int.random(in: 0...3, using: &rng)
            p.payload = (0..<205).map { _ in UInt8.random(in: 0...255, using: &rng) }
            p.eoi = id == 11
            asm.add(p)
        }
        let r = asm.render()
        #expect(r.totalMCUs == 4)
        let image = try #require(UIImage(data: Data(r.jpeg)))
        #expect(image.size == CGSize(width: 32, height: 32))
    }

    @MainActor @Test func receiverGroupsPicturesFromFrames() throws {
        let receiver = SSDVReceiver()
        let jpeg = try testJPEG(width: 48, height: 32)
        let a = try SSDV.encode(jpeg: jpeg, callsign: "N8HM", imageID: 1)
        let b = try SSDV.encode(jpeg: jpeg, callsign: "N8HM", imageID: 2, fec: false)
        #expect(!receiver.ingest(Array("not ssdv".utf8)))
        for raw in a { #expect(receiver.ingest(try ax25(Array(raw.dropFirst())).info)) }
        for raw in b { #expect(receiver.ingest(raw)) }
        #expect(receiver.ingest(a[0]))                      // a repeat is still an SSDV packet
        #expect(receiver.pictures.count == 2)
        #expect(receiver.packetsHeard == a.count + b.count + 1)
        let first = try #require(receiver.pictures.first { $0.imageID == 1 })
        #expect(first.complete && first.received == a.count && first.expected == a.count)
        #expect(first.width == 48 && first.height == 32)
    }
}

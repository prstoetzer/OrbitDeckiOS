import Testing
@testable import OrbitDeck

// MARK: - IC-705 / IC-905 Bluetooth sign-in name (1.2, PR #10)
//
// The radio wants exactly 16 bytes of printable ASCII. OrbitDeck sends the phone's
// name, cleaned up, so every app on the phone signs in the same way and shares the
// radio's single per-phone pairing.

struct IcomBLEDeviceNameTests {
    @Test(arguments: [
        ("iPhone", "IPHONE          "),
        ("Paul’s iPhone", "PAUL'S IPHONE   "),
        ("Jürgen's iPhone 16 Pro Max", "JURGEN'S IPHONE "),
        ("Иван", "IVAN            "),
        ("Ëmîlé\tPhone", "EMILE PHONE     "),
        ("a    b", "A B             "),
        ("", "IPHONE          "),
        ("   ", "IPHONE          "),
        ("😀📡", "IPHONE          "),
    ])
    func cleansToSixteenPrintableBytes(input: String, expected: String) {
        let name = IComBLESerialTransport.deviceName(from: input)
        #expect(name == expected)
        #expect(name.utf8.count == 16)
        #expect(name.utf8.allSatisfy { (0x20...0x7E).contains($0) })
    }

    @Test func anyScriptYieldsSixteenPrintableBytes() {
        for input in ["山田の iPhone", "محمد", "Ελένη", "A\u{0}B\u{7F}C", String(repeating: "x", count: 100)] {
            let name = IComBLESerialTransport.deviceName(from: input)
            #expect(name.utf8.count == 16, "\(input)")
            #expect(name.utf8.allSatisfy { (0x20...0x7E).contains($0) }, "\(input)")
            #expect(name == name.uppercased())
        }
    }
}

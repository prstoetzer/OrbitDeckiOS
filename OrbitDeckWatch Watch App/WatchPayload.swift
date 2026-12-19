import Foundation

// MARK: - Apple Watch payload
//
// KEEP IN SYNC: an identical copy lives in the watch app ("OrbitDeckWatch Watch
// App/WatchPayload.swift"). The iPhone encodes it as JSON into the WatchConnectivity
// application context; the watch decodes the same shape.

/// The upcoming passes the iPhone hands the watch: the same candidates as the
/// Live Activity (the auto-switch priority list, else the favorites, else the
/// selected satellite), each with a coarse sky track so the watch can point at the
/// satellite during the pass without running SGP4 itself.
struct OrbitDeckWatchPayload: Codable, Equatable, Sendable {
    /// The application-context key; bump the suffix on an incompatible change.
    static let contextKey = "orbitdeck.watch.v1"
    /// Message the watch sends to ask a reachable iPhone for fresh data.
    static let requestKey = "orbitdeck.watch.request"
    /// Samples per pass track (a 15-minute LEO pass at ~25 s steps).
    static let maxTrackSamples = 40

    var generatedAt: Date
    var siteName: String
    /// Show clock times in UTC (the app's default) rather than local time.
    var utc: Bool
    /// True when the passes come from the auto-switch priority list.
    var priorities: Bool
    var passes: [Pass]

    struct Pass: Codable, Equatable, Identifiable, Sendable {
        var satellite: String
        var norad: UInt
        var aos: Date
        var tca: Date
        var los: Date
        var maxElevation: Double
        var aosAzimuth: Double
        var losAzimuth: Double
        /// Seconds after AOS of each track sample, with its azimuth and elevation
        /// in tenths of a degree (compact JSON).
        var trackOffsets: [Int]
        var trackAzimuths: [Int]
        var trackElevations: [Int]

        var id: String { "\(norad)-\(Int(aos.timeIntervalSince1970))" }
        var duration: TimeInterval { max(0, los.timeIntervalSince(aos)) }

        /// Azimuth and elevation (degrees) at `date`, interpolated along the track;
        /// nil outside the pass or without a track. Azimuth takes the short way
        /// round through north (350° → 10° passes 0°, not 180°).
        func look(at date: Date) -> (azimuth: Double, elevation: Double)? {
            let count = min(trackOffsets.count, trackAzimuths.count, trackElevations.count)
            guard count > 0, date >= aos, date <= los else { return nil }
            let t = date.timeIntervalSince(aos)
            func sample(_ i: Int) -> (t: Double, az: Double, el: Double) {
                (Double(trackOffsets[i]), Double(trackAzimuths[i]) / 10, Double(trackElevations[i]) / 10)
            }
            if count == 1 || t <= Double(trackOffsets[0]) { let s = sample(0); return (s.az, s.el) }
            for i in 1..<count where Double(trackOffsets[i]) >= t {
                let a = sample(i - 1), b = sample(i)
                let f = b.t > a.t ? (t - a.t) / (b.t - a.t) : 0
                var dAz = b.az - a.az
                if dAz > 180 { dAz -= 360 } else if dAz < -180 { dAz += 360 }
                let az = (a.az + dAz * f).truncatingRemainder(dividingBy: 360)
                return (az < 0 ? az + 360 : az, a.el + (b.el - a.el) * f)
            }
            let s = sample(count - 1)
            return (s.az, s.el)
        }
    }

    /// Passes not yet over at `date`, earliest first.
    func upcoming(at date: Date) -> [Pass] {
        passes.filter { $0.los > date }.sorted { $0.aos < $1.aos }
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> OrbitDeckWatchPayload {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(OrbitDeckWatchPayload.self, from: data)
    }
}

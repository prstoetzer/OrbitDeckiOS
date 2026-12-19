import Testing
import Foundation
@testable import OrbitDeck

// MARK: - AMSAT GP feed host (1.2)
//
// AMSAT moved its orbital data to orbdata.amsat.org. The built-in URL points
// there, and an operator override saved against the retired host is rewritten
// to the same path on the new one. Anything else is left alone.

struct AMSATFeedHostTests {
    @Test func defaultFeedIsOnOrbdata() {
        #expect(GPService.amsatURL.host == "orbdata.amsat.org")
        #expect(GPService.amsatURL.path == "/gpdata/current/daily-bulletin.json")
        #expect(GPService.amsatURL.scheme == "https")
    }

    @Test func retiredHostIsRewritten() {
        let old = "https://newark192.amsat.org/gpdata/current/daily-bulletin.json"
        #expect(GPService.migratedAMSATURLString(old) == GPService.amsatURL.absoluteString)
        // Other paths on the old host keep their path, and http is upgraded.
        #expect(GPService.migratedAMSATURLString("http://NEWARK192.amsat.org/gpdata/current/daily-bulletin.xml")
                == "https://orbdata.amsat.org/gpdata/current/daily-bulletin.xml")
    }

    @Test func otherURLsAreUntouched() {
        let mine = "https://example.com/my-elements.json"
        #expect(GPService.migratedAMSATURLString(mine) == mine)
        #expect(GPService.migratedAMSATURLString("not a url") == "not a url")
    }

    @Test func overrideOnRetiredHostResolvesToNewHost() throws {
        var prefs = StorePreferences()
        prefs.sourceKind = .amsat
        prefs.amsatURLOverride = "https://newark192.amsat.org/gpdata/current/daily-bulletin.json"
        #expect(try GPService.sourceURL(preferences: prefs).host == "orbdata.amsat.org")
    }
}

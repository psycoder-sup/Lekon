import Foundation
import Testing
@testable import LekonApp

@Suite struct UpdatesTests {
    private let key = Data(repeating: 7, count: 32).base64EncodedString()

    @Test func onlyAFeedWithARealKeyStartsTheUpdater() {
        #expect(Updates.isConfigured(info: ["SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": key]))
        #expect(!Updates.isConfigured(info: [:]))
        #expect(!Updates.isConfigured(info: ["SUFeedURL": "https://example.com/appcast.xml"]))
        #expect(!Updates.isConfigured(info: ["SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": "REPLACE_WITH_SPARKLE_PUBLIC_KEY"]))
        #expect(!Updates.isConfigured(info: ["SUFeedURL": "http://example.com/appcast.xml", "SUPublicEDKey": key]))
        #expect(!Updates.isConfigured(info: ["SUPublicEDKey": key]))
    }

    @Test @MainActor func aDevelopmentBundleCannotCheck() {
        let updates = Updates(info: [:], isolated: false)
        #expect(!updates.canCheck)
        updates.check()
    }
}

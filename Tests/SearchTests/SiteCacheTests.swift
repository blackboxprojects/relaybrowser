import XCTest
import WebKit
@testable import Relay

/// Fork: View › Clear This Site's Cache (Browser.clearSiteCache).
@MainActor
final class SiteCacheTests: XCTestCase {
    func testARecordIsTheSitesByItsDomain() {
        XCTAssertTrue(Browser.cacheRecord("fedramp.gov", holds: "www.fedramp.gov"))
        XCTAssertTrue(Browser.cacheRecord("fedramp.gov", holds: "fedramp.gov"))
        XCTAssertTrue(Browser.cacheRecord("Example.com", holds: "a.b.example.COM"))
        XCTAssertFalse(Browser.cacheRecord("ramp.gov", holds: "fedramp.gov"))
        XCTAssertFalse(Browser.cacheRecord("example.com", holds: "example.com.evil.net"))
        XCTAssertFalse(Browser.cacheRecord("www.example.com", holds: "example.com"))
        XCTAssertFalse(Browser.cacheRecord("", holds: "example.com"))
    }

    func testNothingThatSignsYouInIsCleared() {
        let types = Browser.siteCacheTypes
        XCTAssertTrue(types.contains(WKWebsiteDataTypeDiskCache))
        XCTAssertTrue(types.contains(WKWebsiteDataTypeFetchCache))
        XCTAssertTrue(types.contains(WKWebsiteDataTypeServiceWorkerRegistrations))
        for kept in [WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage,
                     WKWebsiteDataTypeIndexedDBDatabases] {
            XCTAssertFalse(types.contains(kept), kept)
        }
    }

    func testTheCommandIsOffered() {
        XCTAssertTrue(Command.all.contains { $0.id == "view.clearSiteCache" && $0.title == "Clear This Site's Cache" })
    }
}

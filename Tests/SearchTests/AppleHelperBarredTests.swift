import XCTest
@testable import Relay

/// Fork: Apple's Passwords helper runs only under a browser Apple has
/// approved. A copy of Relay without the browser entitlement knows it is
/// not one before trying, and never starts the helper.
final class AppleHelperBarredTests: XCTestCase {
    private let helper = "/System/Cryptexes/App/System/Library/CoreServices/PasswordManagerBrowserExtensionHelper.app/Contents/MacOS/PasswordManagerBrowserExtensionHelper"

    func testACopyWithoutTheEntitlementIsBarredFromApplesHelper() {
        XCTAssertTrue(AppleHelper.barred(helper, entitled: false))
        XCTAssertTrue(AppleHelper.barred(
            "/System/Library/CoreServices/PasswordManagerBrowserExtensionHelper.app/Contents/MacOS/PasswordManagerBrowserExtensionHelper",
            entitled: false))
    }

    func testACopyWithTheEntitlementIsNot() {
        XCTAssertFalse(AppleHelper.barred(helper, entitled: true))
    }

    func testAnyOtherProgramIsNeverBarred() {
        XCTAssertFalse(AppleHelper.barred("/usr/local/bin/keeper-host", entitled: false))
        // A file elsewhere that only claims the name is not Apple's helper.
        XCTAssertFalse(AppleHelper.barred("/tmp/PasswordManagerBrowserExtensionHelper.app/Contents/MacOS/x", entitled: false))
        XCTAssertFalse(AppleHelper.barred("", entitled: false))
    }

    func testWhatIsSaidNamesTheCauseAndTheExtension() {
        XCTAssertTrue(AppleHelper.barredDetail.contains("iCloud Passwords extension"))
        XCTAssertTrue(AppleHelper.barredWhy.contains("approved"))
    }
}

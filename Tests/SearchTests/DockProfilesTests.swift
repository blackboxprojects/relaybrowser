import XCTest
@testable import Relay

/// Fork: the Dock icon's New Window In lists every profile, and is not
/// there until there is more than one.
final class DockProfilesTests: XCTestCase {
    private let work = Profile(id: UUID(), name: "Work", home: UUID())

    func testOneProfileShowsNothing() {
        XCTAssertEqual(DockProfiles.rows([.personal]), [])
        XCTAssertEqual(DockProfiles.rows([]), [])
    }

    func testSeveralAreListedInTheirOwnOrder() {
        let rows = DockProfiles.rows([work, .personal])
        XCTAssertEqual(rows.map(\.title), ["Work", "Personal"])
        XCTAssertEqual(rows.map(\.id), [work.id, Profile.personalID])
    }

    func testANamelessProfileStillHasARow() {
        let blank = Profile(id: UUID(), name: "  ", home: UUID())
        XCTAssertEqual(DockProfiles.rows([.personal, blank]).last?.title, "Untitled")
    }
}

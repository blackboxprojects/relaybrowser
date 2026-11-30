import XCTest
@testable import Relay

/// Fork: a group's name wears the group's colour, and stays grey without one.
final class GroupHeadingTintTests: XCTestCase {
    func testAColouredGroupWearsItsColour() {
        XCTAssertEqual(GroupHeading.tintIndex(1), 1)
        XCTAssertEqual(GroupHeading.tintIndex(Spaces.colours.count - 1), Spaces.colours.count - 1)
    }

    func testNoColourStaysGrey() {
        XCTAssertNil(GroupHeading.tintIndex(nil))
        XCTAssertNil(GroupHeading.tintIndex(0))
    }

    func testAnUnknownColourStaysGrey() {
        XCTAssertNil(GroupHeading.tintIndex(Spaces.colours.count))
        XCTAssertNil(GroupHeading.tintIndex(-1))
    }
}

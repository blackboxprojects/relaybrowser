import XCTest
@testable import Relay

/// Fork: spaces whose pages load with no extension.
final class SpaceExtensionsTests: XCTestCase {
    private var store: UserDefaults!
    private let suite = "space-extensions-\(UUID().uuidString)"

    override func setUp() { store = UserDefaults(suiteName: suite) }
    override func tearDown() { store.removePersistentDomain(forName: suite) }

    func testASpaceIsOnUntilSwitchedOffAndTheChoiceIsKept() {
        let work = UUID(), home = UUID()
        XCTAssertFalse(SpaceExtensions.isOff(work, in: store))
        SpaceExtensions.set(work, off: true, in: store)
        XCTAssertTrue(SpaceExtensions.isOff(work, in: store))
        XCTAssertFalse(SpaceExtensions.isOff(home, in: store))
        XCTAssertEqual(store.stringArray(forKey: SpaceExtensions.key), [work.uuidString])
        SpaceExtensions.set(work, off: false, in: store)
        XCTAssertTrue(SpaceExtensions.off(in: store).isEmpty)
    }

    func testWhatIsSavedThatIsNoSpaceIsPassedOver() {
        store.set(["not a space", UUID().uuidString], forKey: SpaceExtensions.key)
        XCTAssertEqual(SpaceExtensions.off(in: store).count, 1)
    }

    func testATabIsHandedToExtensionsUnlessItsSpaceIsOffOrItIsPrivate() {
        XCTAssertTrue(SpaceExtensions.attaches(shy: false, letIntoPrivate: false, spaceOff: false))
        XCTAssertFalse(SpaceExtensions.attaches(shy: false, letIntoPrivate: true, spaceOff: true))
        // A private tab as before: only with an extension let in, whatever its space.
        XCTAssertFalse(SpaceExtensions.attaches(shy: true, letIntoPrivate: false, spaceOff: false))
        XCTAssertTrue(SpaceExtensions.attaches(shy: true, letIntoPrivate: true, spaceOff: true))
    }
}

import XCTest
@testable import Relay

/// Fork: the lists' pop-up filters, asked by Relay of a window a page opens.
@MainActor
final class PopupRulesTests: XCTestCase {
    private let list = """
    ! Title: a list
    ||ads.example^$popup
    ||broad.example^$popup,third-party
    ||tracker.example^
    /earn.php?z=$popup
    ||safe.example^$popup,domain=shady.example
    $popup,third-party,domain=every.example
    @@||ads.example/allowed^$popup
    @@||fine.example^$popup
    ||fine.example^$popup
    ||regex.example^$popup,redirect=noop
    ||gone.example^$all
    ||own.example^$popup,first-party
    """

    private func block(_ rules: PopupRules) -> PopupBlock {
        let block = PopupBlock()
        block.set(rules, as: "test")
        return block
    }

    func testWholeSitesAreKeptByNameAndTheRestAsRules() {
        let rules = PopupRules.parse(list)
        XCTAssertEqual(rules.hosts, ["ads.example", "fine.example", "gone.example"])
        XCTAssertEqual(rules.allowHosts, ["fine.example"])
        XCTAssertEqual(rules.rules.count, 4)
        XCTAssertEqual(rules.allow.count, 1)
        // Not about windows, or more than is kept: left out.
        XCTAssertNil(PopupRules.read("||tracker.example^"))
        XCTAssertNil(PopupRules.read("||regex.example^$popup,redirect=noop"))
        XCTAssertNil(PopupRules.read("||own.example^$popup,first-party"))
        XCTAssertNil(PopupRules.read("$popup,third-party"))
    }

    func testAWindowToANamedSiteIsStoppedFromAnywhere() {
        let block = block(PopupRules.parse(list))
        let page = URL(string: "https://ext.example/")
        XCTAssertTrue(block.blocks(URL(string: "https://ads.example/x"), from: page))
        XCTAssertTrue(block.blocks(URL(string: "https://cdn.ads.example/x"), from: page))
        XCTAssertTrue(block.blocks(URL(string: "https://gone.example/"), from: page))
        XCTAssertTrue(block.blocks(URL(string: "https://other.example/earn.php?z=4"), from: page))
        XCTAssertTrue(block.blocks(URL(string: "https://broad.example/"), from: page))
        XCTAssertFalse(block.blocks(URL(string: "https://news.example/"), from: page))
        XCTAssertFalse(block.blocks(URL(string: "https://notads.example/"), from: page))
        XCTAssertFalse(block.blocks(URL(string: "about:blank"), from: page))
        XCTAssertFalse(block.blocks(nil, from: page))
    }

    func testExceptionsAndASitesOwnWindowsAreLetThrough() {
        let block = block(PopupRules.parse(list))
        let page = URL(string: "https://ext.example/")
        XCTAssertFalse(block.blocks(URL(string: "https://ads.example/allowed/"), from: page))
        XCTAssertFalse(block.blocks(URL(string: "https://fine.example/"), from: page))
        // The site's own page, whatever a filter says.
        XCTAssertFalse(block.blocks(URL(string: "https://www.ads.example/x"), from: URL(string: "https://ads.example/")))
    }

    func testAFilterSaidOfSomeSitesIsOnlyAskedThere() {
        let block = block(PopupRules.parse(list))
        XCTAssertTrue(block.blocks(URL(string: "https://safe.example/"), from: URL(string: "https://www.shady.example/a")))
        XCTAssertFalse(block.blocks(URL(string: "https://safe.example/"), from: URL(string: "https://ext.example/")))
        XCTAssertTrue(block.blocks(URL(string: "https://anything.example/"), from: URL(string: "https://every.example/")))
        XCTAssertFalse(block.blocks(URL(string: "https://anything.example/"), from: URL(string: "https://ext.example/")))
    }

    func testTakenOffItStopsNothing() {
        let block = block(PopupRules.parse(list))
        block.set(nil, as: "test")
        XCTAssertTrue(block.isEmpty)
        XCTAssertFalse(block.blocks(URL(string: "https://ads.example/x"), from: URL(string: "https://ext.example/")))
    }

    func testTheLevelsDifferOnlyInWhatIsHidden() {
        let text = "||ads.example^\n##.ad\nnews.example##.promo\n"
        XCTAssertEqual(FilterRules.convert(text, level: .basic).hide.count, 0)
        XCTAssertEqual(FilterRules.convert(text, level: .optimal).hide.count, 1)
        XCTAssertEqual(FilterRules.convert(text, level: .complete).hide.count, 2)
        for level in FilterRules.Level.allCases { XCTAssertEqual(FilterRules.convert(text, level: level).block.count, 1) }
    }

    func testTheListsStandDownOnlyForUBlockOriginLiteSwitchedOn() {
        XCTAssertTrue(ShieldLists.yields(to: [(Shipped.ublockLite, true)]))
        XCTAssertFalse(ShieldLists.yields(to: [(Shipped.ublockLite, false)]))
        XCTAssertFalse(ShieldLists.yields(to: [("another", true)]))
        XCTAssertFalse(ShieldLists.yields(to: []))
    }

    func testUBlocksOwnListIsAFileToAYear() {
        let then = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2022, month: 6, day: 1).date!
        XCTAssertEqual(ShieldLists.years(now: then), ["filters-2020", "filters-2021", "filters-2022"])
    }
}

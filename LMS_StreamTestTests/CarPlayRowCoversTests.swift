import XCTest
import CarPlay
@testable import LMS_StreamTest

/// `CarPlayRowCovers` — which covers of a CarPlay list load, how many at once,
/// and what stops them. Downloads are faked; the list and rows are real.
@MainActor
final class CarPlayRowCoversTests: XCTestCase {

    private var replies: [(id: String, reply: (UIImage?) -> Void)] = []
    private var cancelled: [String] = []
    private lazy var covers = CarPlayRowCovers { [unowned self] url, completion in
        let id = url.lastPathComponent
        self.replies.append((id, completion))
        return { self.cancelled.append(id) }
    }

    private func list(_ ids: [String?], ignoresCap: Bool = false) -> CPListTemplate {
        let items = ids.map { id -> CPListItem in
            let item = CPListItem(text: id, detailText: nil)
            item.userInfo = id.map { CarPlayRowCover(url: URL(string: "http://lms/\($0)")!, ignoresCap: ignoresCap) }
            return item
        }
        return CPListTemplate(title: "List", sections: [CPListSection(items: items)])
    }

    private func loaded(_ list: CPListTemplate) -> [String] {
        list.sections.flatMap { $0.items }.compactMap { $0 as? CPListItem }
            .filter { $0.image != nil }.compactMap { $0.text }
    }

    private var asked: [String] { replies.map { $0.id } }

    private func answer(_ id: String, with image: UIImage? = CarPlayRowCoversTests.image) {
        replies.last { $0.id == id }?.reply(image)
    }

    /// Answers every download, also those the answers start; returns how many.
    private func answerAll() -> Int {
        var answered = 0
        while answered < replies.count {
            replies[answered].reply(Self.image)
            answered += 1
        }
        return answered
    }

    private static let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image {
        UIColor.red.setFill()
        $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    }

    func testLeavesConnectionsForCommands() {
        // URLSession opens six connections to a server.
        XCTAssertLessThanOrEqual(CarPlayRowCovers.maxAtOnce, 3)
        let page = list(["a", "b", "c", "d", "e"])
        covers.load(page)
        XCTAssertEqual(asked, ["a", "b", "c"])
        answer("b")
        XCTAssertEqual(asked, ["a", "b", "c", "d"])
        XCTAssertEqual(loaded(page), ["b"])
    }

    func testAFailedCoverDoesNotHoldUpTheRest() {
        let page = list(["a", "b", "c", "d"])
        covers.load(page)
        ["a", "b", "c"].forEach { answer($0, with: nil) }
        answer("d")
        XCTAssertEqual(loaded(page), ["d"])
    }

    func testOnlyTheFirstRowsOfAPage() {
        let page = list((0..<40).map { "\($0)" })
        covers.load(page)
        withExtendedLifetime(page) {
            XCTAssertEqual(answerAll(), CarPlayRowCovers.rowsPerPage)
        }
    }

    func testTheCapGoesByPlaceOnThePage() {
        // Favorites: 16 without an icon, then 16 with one. None is among the first rows.
        let ids: [String?] = Array(repeating: nil, count: CarPlayRowCovers.rowsPerPage) + (0..<16).map { "\($0)" }
        covers.load(list(ids))
        XCTAssertEqual(asked, [])
    }

    func testAListThatIsGoneStopsItsCovers() {
        // Its "did disappear" never came.
        weak var gone: CPListTemplate?
        autoreleasepool {
            let page = list(["a", "b", "c", "d", "e"])
            gone = page
            covers.load(page)
        }
        XCTAssertNil(gone)
        answer("a")
        XCTAssertEqual(asked, ["a", "b", "c"])
        XCTAssertEqual(cancelled.sorted(), ["b", "c"])
    }

    func testAlbumListsLoadEveryRowFromTheTop() {
        let page = list((0..<40).map { "\($0)" }, ignoresCap: true)
        covers.load(page)
        XCTAssertEqual(asked, ["0", "1", "2"])
        let rows = page.sections.flatMap { $0.items }.count
        XCTAssertGreaterThan(rows, CarPlayRowCovers.rowsPerPage)
        XCTAssertEqual(answerAll(), rows)
        XCTAssertEqual(asked, (0..<rows).map { "\($0)" })
        XCTAssertEqual(loaded(page).count, rows)
    }

    func testRowsWithTheSameCoverShareOneDownload() {
        // Also past the cap: a long album has one cover.
        let page = list(Array(repeating: "a", count: 40))
        covers.load(page)
        XCTAssertEqual(asked, ["a"])
        answer("a")
        XCTAssertEqual(loaded(page).count, page.sections.flatMap { $0.items }.count)
    }

    func testRowsWithoutACoverAreSkipped() {
        covers.load(list([nil, "a", nil]))
        XCTAssertEqual(asked, ["a"])
        covers.load(CPNowPlayingTemplate.shared)
        XCTAssertEqual(asked, ["a"])
    }

    func testLeavingTheListCancelsItsCovers() {
        let page = list(["a", "b", "c", "d"])
        covers.load(page)
        covers.stop(page)
        XCTAssertEqual(cancelled.sorted(), ["a", "b", "c"])
        answer("a")  // was already on its way
        XCTAssertEqual(loaded(page), [])
        XCTAssertEqual(asked, ["a", "b", "c"])
    }

    func testANewListReplacesTheOldOnesCovers() {
        let old = list(["a", "b", "c", "d"]), new = list(["x"])
        covers.load(old)
        covers.load(new)
        covers.stop(old)  // the old list's "did disappear" comes after the push
        answer("a")
        answer("x")
        XCTAssertEqual(cancelled.sorted(), ["a", "b", "c"])
        XCTAssertEqual(loaded(old), [])
        XCTAssertEqual(loaded(new), ["x"])
    }

    func testComingBackLoadsWhatIsMissing() {
        let page = list(["a", "b", "c", "d"])
        covers.load(page)
        answer("a")
        covers.stop(page)
        replies = []
        covers.load(page)
        XCTAssertEqual(asked, ["b", "c", "d"])
    }

    func testShownTwiceLoadsOnce() {
        // The push starts the covers; "did appear" follows.
        let page = list(["a"])
        covers.load(page)
        covers.load(page)
        XCTAssertEqual(asked, ["a"])
        XCTAssertEqual(cancelled, [])
    }

    func testReplacedRowsAreLeftAlone() {
        // A reload in place, as finishReload does it.
        let page = list(["a", "b"])
        let oldRow = page.sections[0].items[0] as? CPListItem
        covers.load(page)
        covers.stop(page)
        page.updateSections(list(["n"]).sections)
        covers.load(page)
        answer("a")
        answer("n")
        XCTAssertNil(oldRow?.image)
        XCTAssertEqual(loaded(page), ["n"])
    }
}

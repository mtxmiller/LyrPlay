import XCTest
import CarPlay
import ObjectiveC
@testable import LMS_StreamTest

/// CarPlay's screen stack, faked: pushes and pops answer at once.
final class FakeInterfaceController: CPInterfaceController {
    final class Stack {
        var templates: [CPTemplate] = []
        var pushFails = false
    }
    var stack: Stack!

    /// `CPInterfaceController` has no public init; everything the lists use is overridden.
    static func make(root: CPTemplate) -> FakeInterfaceController {
        let fake = class_createInstance(FakeInterfaceController.self, 0) as! FakeInterfaceController
        fake.stack = Stack()
        fake.stack.templates = [root]
        return fake
    }

    override var templates: [CPTemplate] { stack.templates }
    override var topTemplate: CPTemplate? { stack.templates.last }

    override func pushTemplate(_ templateToPush: CPTemplate, animated: Bool, completion: ((Bool, Error?) -> Void)?) {
        if !stack.pushFails {
            stack.templates.append(templateToPush)
        }
        completion?(!stack.pushFails, nil)
    }

    override func popTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?) {
        stack.templates.removeLast()
        completion?(true, nil)
    }

    override func popToRootTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?) {
        stack.templates = Array(stack.templates.prefix(1))
        completion?(true, nil)
    }
}

/// The lists `CarPlaySceneDelegate` builds: rows are on screen before any
/// cover has answered, and covers arrive in them afterwards. The stack and
/// the downloads are faked; the scene delegate, lists and rows are real.
@MainActor
final class CarPlayListCoversTests: XCTestCase {

    private var replies: [(id: String, reply: (UIImage?) -> Void)] = []
    private var cancelled: [String] = []
    private var answered = 0
    private lazy var carPlay = FakeInterfaceController.make(root: CPListTemplate(title: "Home", sections: []))
    private lazy var scene: CarPlaySceneDelegate = {
        let scene = CarPlaySceneDelegate()
        scene.interfaceController = carPlay
        scene.coverFetch = { [unowned self] url, completion in
            // …/music/<coverid>/cover_200x200_o.jpg
            let id = url.pathComponents.dropLast().last ?? ""
            self.replies.append((id, completion))
            return { self.cancelled.append(id) }
        }
        return scene
    }()

    private static let cover = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image {
        UIColor.red.setFill()
        $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    }

    private var asked: [String] { replies.map { $0.id } }

    /// A `status` reply with these tracks in the queue.
    private func queue(_ ids: [Int]) -> [String: Any] {
        let loop = ids.map { ["title": "Track \($0)", "id": $0, "coverid": "\($0)", "playlist index": $0] as [String: Any] }
        return ["playlist_cur_index": 0, "playlist_tracks": ids.count, "playlist_loop": loop]
    }

    /// Shows Up Next; returns its rows.
    private func showUpNext(_ ids: [Int]) throws -> (list: CPListTemplate, rows: [CPListItem]) {
        scene.displayUpNextQueue(from: queue(ids))
        let list = try XCTUnwrap(carPlay.topTemplate as? CPListTemplate)
        return (list, list.sections.flatMap { $0.items }.compactMap { $0 as? CPListItem })
    }

    /// Answers every download not answered yet, also those the answers start.
    private func answerAll() {
        while answered < replies.count {
            replies[answered].reply(Self.cover)
            answered += 1
        }
    }

    func testUpNextShowsItsRowsBeforeAnyCoverAnswers() throws {
        let (list, rows) = try showUpNext([1, 2, 3, 4, 5])
        XCTAssertEqual(list.title, "Up Next (1/5)")
        XCTAssertEqual(rows.count, 5)
        // On screen with nothing answered: three covers asked for, every row a placeholder.
        XCTAssertEqual(asked, ["1", "2", "3"])
        let placeholders = rows.map { $0.image?.pngData() }
        XCTAssertFalse(placeholders.contains(nil))

        replies[1].reply(Self.cover)
        XCTAssertEqual(rows.indices.filter { rows[$0].image?.pngData() != placeholders[$0] }, [1])
        XCTAssertEqual(asked, ["1", "2", "3", "4"])

        answerAll()
        XCTAssertEqual(rows.indices.filter { rows[$0].image?.pngData() != placeholders[$0] }, [0, 1, 2, 3, 4])
    }

    /// LMS sends the index as text once a song has started from it.
    func testUpNextCountsFromAnIndexSentAsText() throws {
        var status = queue([1, 2, 3, 4, 5])
        status["playlist_cur_index"] = "3"
        scene.displayUpNextQueue(from: status)
        XCTAssertEqual((carPlay.topTemplate as? CPListTemplate)?.title, "Up Next (4/5)")
    }

    func testAFailedPushGivesTheListOnScreenItsCoversBack() throws {
        let (list, rows) = try showUpNext([1, 2, 3, 4, 5])
        let placeholders = rows.map { $0.image?.pngData() }
        replies[0].reply(Self.cover)
        XCTAssertEqual(asked, ["1", "2", "3", "4"])

        // The next screen takes the covers over, then CarPlay refuses it.
        carPlay.stack.pushFails = true
        scene.displayFavorites([])
        XCTAssertTrue(carPlay.topTemplate === list)
        XCTAssertEqual(cancelled.sorted(), ["2", "3", "4"])
        XCTAssertEqual(asked, ["1", "2", "3", "4", "2", "3", "4"])

        answered = 4
        answerAll()
        XCTAssertEqual(rows.indices.filter { rows[$0].image?.pngData() != placeholders[$0] }, [0, 1, 2, 3, 4])
    }
}

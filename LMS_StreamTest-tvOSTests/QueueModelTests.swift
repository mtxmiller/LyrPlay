import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

/// What the Up Next screen asks of the server, and when a row may be acted on.
/// The runner keeps every request so a test answers them late, out of order or not at all.
@MainActor
struct QueueModelTests {

    final class FakeRunner: SlimProtoJSONRPCRunner {
        private(set) var sent: [(player: String, command: String, complete: ([String: Any]) -> Void)] = []

        func sendJSONRPCCommandDirect(_ jsonRPC: [String: Any], completion: @escaping ([String: Any]) -> Void) {
            let params = jsonRPC["params"] as? [Any] ?? []
            let command = (params.last as? [Any] ?? []).map { "\($0)" }.joined(separator: " ")
            sent.append((params.first as? String ?? "?", command, completion))
        }

        var commands: [String] { sent.map(\.command) }
        var jumps: [String] { commands.filter { $0.hasPrefix("playlist index") } }
    }

    final class Rig {
        let runner = FakeRunner()
        var scope = QueueScope(server: "http://a.example:9000", identity: nil, playerID: "aa:bb:cc:00:00:01")
        /// Scheduled work, by what it is for (told apart by the delay asked for).
        var retries: [() -> Void] = []
        var idleTicks: [() -> Void] = []
        private(set) lazy var model: QueueModel = {
            let model = QueueModel(runner: runner) { [unowned self] in self.scope }
            model.retryDelay = 3
            model.idleInterval = 5
            model.schedule = { [unowned self] delay, work in
                if delay == 5 { self.idleTicks.append(work) } else { self.retries.append(work) }
            }
            return model
        }()

        /// Answers request `number` (in the order sent) and lets the model apply it.
        func answer(_ number: Int, _ result: [String: Any]?) async {
            runner.sent[number].complete(result.map { ["result": $0] } ?? [:])
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        /// The screen with `titles` loaded and row `index` playing: request 0 answered.
        func load(_ titles: [String] = QueueModelTests.songs, index: Int = 1, shuffle: Int = 0) async {
            model.start()
            await answer(0, QueueModelTests.full(titles, index: index, shuffle: shuffle))
        }
    }

    static let songs = ["Song 0", "Song 1", "Song 2", "Song 3"]
    static let loadedAt = 1798209129.67075
    static let editedAt = 1798209133.28984
    static let fullCommand = "status 0 9999 tags:dalcK"
    static let lightCommand = "status - 1 tags:dalcK"

    static func row(_ index: Int, _ title: String) -> [String: Any] {
        // The track is known by its title here: the same title is the same track.
        // "No id …": a row LMS sent without an id.
        var row: [String: Any] = ["title": title, "artist": "A", "duration": 180.5, "playlist index": index]
        if !title.hasPrefix("No id") { row["id"] = "id-\(title)" }
        return row
    }

    static func status(index: Int, count: Int, timestamp: Double = loadedAt, shuffle: Int = 0,
                       rows: [[String: Any]]) -> [String: Any] {
        let result: [String: Any] = [
            "playlist_timestamp": timestamp, "playlist_tracks": count,
            "playlist_cur_index": "\(index)", "playlist shuffle": shuffle, "playlist_loop": rows
        ]
        // Through JSON, so numbers have the types a real reply has.
        let data = try! JSONSerialization.data(withJSONObject: result)
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    /// Reply to the request for all rows.
    static func full(_ titles: [String], index: Int, timestamp: Double = loadedAt, shuffle: Int = 0) -> [String: Any] {
        status(index: index, count: titles.count, timestamp: timestamp, shuffle: shuffle,
               rows: titles.enumerated().map { row($0.offset, $0.element) })
    }

    /// Reply to a request for one row: `rowIndex` of `titles` (the current row when nil).
    static func one(_ titles: [String], index: Int, row rowIndex: Int? = nil, timestamp: Double = loadedAt,
                    shuffle: Int = 0) -> [String: Any] {
        let shown = rowIndex ?? index
        return status(index: index, count: titles.count, timestamp: timestamp, shuffle: shuffle,
                      rows: [row(shown, titles[shown])])
    }

    private func stamp(_ rig: Rig, index: Int, count: Int = 4, timestamp: Double = loadedAt) -> QueueStamp {
        // What a status poll hands over: the reply's own fields.
        QueueStamp(playerID: rig.scope.playerID, result: Self.status(index: index, count: count, timestamp: timestamp, rows: []))
    }

    // MARK: - A song change

    @Test func songChange_asksForOneRow_andMovesTheHighlight() async {
        let rig = Rig()
        await rig.load()
        #expect(rig.model.rowsAreCurrent)
        #expect(rig.model.currentIndex == 1)

        rig.model.trackMayHaveChanged()
        await rig.answer(1, Self.one(Self.songs, index: 2))
        // The status poll then reports the same place: nothing more to ask.
        rig.model.queueSeen(stamp(rig, index: 2))

        #expect(rig.runner.commands == [Self.fullCommand, Self.lightCommand])
        #expect(rig.model.currentIndex == 2)
        #expect(rig.model.rowsAreCurrent)
    }

    @Test func nextSongWithTheSameTitle_movesTheHighlight() async {
        let rig = Rig()
        let titles = ["Intro", "Same", "Same", "Outro"]
        await rig.load(titles)

        // No title change to see: only the status poll says the index moved.
        rig.model.queueSeen(stamp(rig, index: 2))
        // A poll that arrives before the answer asks nothing more.
        rig.model.queueSeen(stamp(rig, index: 2))
        await rig.answer(1, Self.one(titles, index: 2))

        #expect(rig.runner.commands == [Self.fullCommand, Self.lightCommand])
        #expect(rig.model.currentIndex == 2)
    }

    @Test func pollOfTheSamePlace_asksNothing() async {
        let rig = Rig()
        await rig.load()
        rig.model.queueSeen(stamp(rig, index: 1))
        #expect(rig.runner.commands == [Self.fullCommand])
    }

    // MARK: - The queue changed elsewhere

    @Test func editFromAnotherController_loadsAgain_andAStaleRowSendsNothing() async {
        let rig = Rig()
        await rig.load()
        let staleRow = rig.model.tracks[3]   // "Song 3" at index 3

        // Another controller moved rows while "Song 1" plays on: same index, same title.
        let edited = ["Song 3", "Song 1", "Song 0", "Song 2"]
        rig.model.queueSeen(stamp(rig, index: 1, timestamp: Self.editedAt))
        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands == [Self.fullCommand, Self.fullCommand])

        rig.model.select(staleRow)
        #expect(rig.runner.commands.count == 2)   // nothing sent for it, not even a check

        await rig.answer(1, Self.full(edited, index: 1, timestamp: Self.editedAt))
        #expect(rig.model.rowsAreCurrent)
        #expect(rig.model.tracks.map(\.title) == edited)

        // The new rows can be acted on: "Song 2" is at index 3 now.
        rig.model.select(rig.model.tracks[3])
        #expect(rig.runner.commands.last == "status 3 1 tags:dalcK")
        await rig.answer(2, Self.one(edited, index: 1, row: 3, timestamp: Self.editedAt))
        #expect(rig.runner.jumps == ["playlist index 3"])
    }

    @Test func editNoPollHasSeen_theSelectedRowIsCheckedFirst_andNotJumpedTo() async {
        let rig = Rig()
        await rig.load()

        // Paused player, no poll running: the rows look current but are not.
        let edited = ["Song 3", "Song 1", "Song 0", "Song 2"]
        rig.model.select(rig.model.tracks[3])
        #expect(rig.runner.commands.last == "status 3 1 tags:dalcK")
        await rig.answer(1, Self.one(edited, index: 1, row: 3, timestamp: Self.editedAt))

        #expect(rig.runner.jumps.isEmpty)
        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands.last == Self.fullCommand)
    }

    @Test func reshuffleWithoutANewTimestamp_theSelectedRowIsNotJumpedTo() async {
        let rig = Rig()
        await rig.load(shuffle: 1)

        // Same timestamp and count, another track at the index.
        rig.model.select(rig.model.tracks[3])
        await rig.answer(1, Self.one(["Song 2", "Song 1", "Song 3", "Song 0"], index: 1, row: 3, shuffle: 1))

        #expect(rig.runner.jumps.isEmpty)
        #expect(!rig.model.rowsAreCurrent)
    }

    @Test func rowStillThere_isJumpedTo_once() async {
        let rig = Rig()
        await rig.load()

        rig.model.select(rig.model.tracks[3])
        rig.model.select(rig.model.tracks[3])   // pressed twice
        #expect(rig.runner.commands == [Self.fullCommand, "status 3 1 tags:dalcK"])
        await rig.answer(1, Self.one(Self.songs, index: 1, row: 3))

        #expect(rig.runner.jumps == ["playlist index 3"])
        #expect(rig.runner.sent.last?.player == rig.scope.playerID)
    }

    @Test func noAnswerForTheSelectedRow_sendsNothing() async {
        let rig = Rig()
        await rig.load()
        rig.model.select(rig.model.tracks[3])
        await rig.answer(1, nil)
        #expect(rig.runner.jumps.isEmpty)
        // Dimmed and loaded again: the press is seen to have done something.
        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands.last == Self.fullCommand)
    }

    @Test func pressedAgainBeforeTheJumpIsAnswered_jumpsOnce() async {
        let rig = Rig()
        await rig.load()
        rig.model.select(rig.model.tracks[3])
        await rig.answer(1, Self.one(Self.songs, index: 1, row: 3))   // confirmed, the jump is out
        rig.model.select(rig.model.tracks[3])
        rig.model.select(rig.model.tracks[2])
        #expect(rig.runner.commands.count == 3)

        // The jump is answered; the highlight has not moved yet (no poll, no title).
        await rig.answer(2, [:])
        rig.model.select(rig.model.tracks[3])
        await rig.answer(3, Self.one(Self.songs, index: 3, row: 3))   // the server is already there
        #expect(rig.runner.jumps == ["playlist index 3"])
        #expect(rig.model.currentIndex == 3)
    }

    @Test func highlightedRow_isCheckedToo() async {
        let rig = Rig()
        await rig.load()
        // Stopped player: the queue was replaced, the highlight is as old as the rows.
        rig.model.select(rig.model.tracks[1])
        #expect(rig.runner.commands.last == "status 1 1 tags:dalcK")
        await rig.answer(1, Self.one(["Other 0", "Other 1"], index: 0, row: 1, timestamp: Self.editedAt))
        #expect(rig.runner.jumps.isEmpty)
        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands.last == Self.fullCommand)
    }

    @Test func highlightedRow_stillPlaying_sendsNoJump() async {
        let rig = Rig()
        await rig.load()
        rig.model.select(rig.model.tracks[1])
        await rig.answer(1, Self.one(Self.songs, index: 1))
        #expect(rig.runner.jumps.isEmpty)
        #expect(rig.model.rowsAreCurrent)
    }

    @Test func rowsWithoutAnId_canBeSelected_andFollowed() async {
        let rig = Rig()
        let titles = ["No id 0", "No id 1", "No id 2", "No id 3"]
        await rig.load(titles)

        rig.model.trackMayHaveChanged()
        await rig.answer(1, Self.one(titles, index: 2))
        #expect(rig.model.currentIndex == 2)
        #expect(rig.runner.commands == [Self.fullCommand, Self.lightCommand])

        rig.model.select(rig.model.tracks[3])
        await rig.answer(2, Self.one(titles, index: 2, row: 3))
        #expect(rig.runner.jumps == ["playlist index 3"])
    }

    // MARK: - Polls that arrive while a request is out

    @Test func editSeenWhileTheRowsLoad_isNotLostToTheOlderReply() async {
        let rig = Rig()
        await rig.load()
        rig.model.queueSeen(stamp(rig, index: 1, timestamp: Self.editedAt))            // request 1
        // A second edit, seen once while request 1 is out. Its reply is from before it.
        rig.model.queueSeen(stamp(rig, index: 1, count: 5, timestamp: Self.editedAt + 5))
        await rig.answer(1, Self.full(["Song 3", "Song 1", "Song 0", "Song 2"], index: 1, timestamp: Self.editedAt))

        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands == [Self.fullCommand, Self.fullCommand, Self.fullCommand])
        await rig.answer(2, Self.full(Self.songs + ["Song 4"], index: 1, timestamp: Self.editedAt + 5))
        #expect(rig.model.rowsAreCurrent)
        #expect(rig.model.tracks.count == 5)
        #expect(rig.runner.commands.count == 3)
    }

    @Test func advanceSeenWhileTheCurrentRowIsAsked_isNotLostToTheOlderReply() async {
        let rig = Rig()
        let titles = ["Same", "Same", "Same", "Same"]
        await rig.load(titles)
        rig.model.queueSeen(stamp(rig, index: 2))   // request 1
        rig.model.queueSeen(stamp(rig, index: 3))   // seen once while it is out
        await rig.answer(1, Self.one(titles, index: 2))
        #expect(rig.model.currentIndex == 2)
        #expect(rig.runner.commands == [Self.fullCommand, Self.lightCommand, Self.lightCommand])
        await rig.answer(2, Self.one(titles, index: 3))
        #expect(rig.model.currentIndex == 3)
        #expect(rig.runner.commands.count == 3)
    }

    // MARK: - No poll running

    @Test func noPollRunning_theModelAsksItself_andFollowsAReplacedQueue() async {
        let rig = Rig()
        await rig.load()
        #expect(rig.idleTicks.count == 1)

        rig.idleTicks[0]()   // nothing was heard from a poll
        #expect(rig.runner.commands.last == "status - 1 tags:")
        #expect(rig.idleTicks.count == 2)
        await rig.answer(1, Self.status(index: 0, count: 2, timestamp: Self.editedAt, rows: []))

        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands.last == Self.fullCommand)
        await rig.answer(2, Self.full(["Other 0", "Other 1"], index: 0, timestamp: Self.editedAt))
        #expect(rig.model.tracks.map(\.title) == ["Other 0", "Other 1"])
    }

    @Test func noPollRunning_unchangedQueue_asksNothingMore() async {
        let rig = Rig()
        await rig.load()
        rig.idleTicks[0]()
        await rig.answer(1, Self.status(index: 1, count: 4, rows: []))
        #expect(rig.runner.commands == [Self.fullCommand, "status - 1 tags:"])
        #expect(rig.model.rowsAreCurrent)
    }

    @Test func pollRunning_theModelDoesNotAskItself() async {
        let rig = Rig()
        await rig.load()
        rig.model.queueSeen(stamp(rig, index: 1))
        rig.idleTicks[0]()
        #expect(rig.runner.commands == [Self.fullCommand])
        // The poll stopped: the next tick asks.
        rig.idleTicks[1]()
        #expect(rig.runner.commands.count == 2)
    }

    @Test func screenClosed_theModelStopsAsking() async {
        let rig = Rig()
        await rig.load()
        rig.model.stop()
        rig.idleTicks[0]()
        #expect(rig.runner.commands == [Self.fullCommand])
        #expect(rig.idleTicks.count == 1)

        // Opened again: one chain of ticks, not two.
        rig.model.start()
        await rig.answer(1, Self.full(Self.songs, index: 1))
        rig.idleTicks[0]()
        #expect(rig.idleTicks.count == 2)
    }

    // MARK: - A load that fails

    @Test func failedReload_isTriedAgain_andRowsSendNothingMeanwhile() async {
        let rig = Rig()
        await rig.load()
        let row = rig.model.tracks[3]

        rig.model.queueSeen(stamp(rig, index: 1, count: 5, timestamp: Self.editedAt))
        await rig.answer(1, nil)
        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.retries.count == 1)

        rig.model.select(row)
        #expect(rig.runner.commands == [Self.fullCommand, Self.fullCommand])   // waits for the retry

        rig.retries[0]()
        #expect(rig.runner.commands.count == 3)
        await rig.answer(2, nil)
        #expect(rig.retries.count == 2)   // and again

        rig.retries[1]()
        await rig.answer(3, Self.full(Self.songs + ["Song 4"], index: 1, timestamp: Self.editedAt))
        #expect(rig.model.rowsAreCurrent)
        #expect(rig.model.tracks.count == 5)
        #expect(rig.runner.jumps.isEmpty)
    }

    @Test func firstLoadFails_theHighlightIsRestoredOnlyWithTheRows() async {
        let rig = Rig()
        var loaded = 0
        rig.model.start { loaded += 1 }
        await rig.answer(0, nil)
        #expect(loaded == 0)
        #expect(!rig.model.rowsAreCurrent)

        rig.retries[0]()
        await rig.answer(1, Self.full(Self.songs, index: 2))
        #expect(loaded == 1)
        #expect(rig.model.currentIndex == 2)
    }

    @Test func noRetryAfterTheScreenClosed() async {
        let rig = Rig()
        await rig.load()
        rig.model.queueSeen(stamp(rig, index: 1, timestamp: Self.editedAt))
        rig.model.stop()
        await rig.answer(1, nil)
        #expect(rig.retries.isEmpty)
    }

    @Test func failedCheck_rowsSendNothingUntilLoadedAgain() async {
        let rig = Rig()
        await rig.load()
        rig.model.trackMayHaveChanged()
        await rig.answer(1, nil)
        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands.last == Self.fullCommand)
    }

    // MARK: - Another server or player

    @Test func lateReplyFromThePreviousServer_isDropped() async {
        let rig = Rig()
        rig.model.start()
        // The server changed (same player id) while the rows were on their way.
        rig.scope = QueueScope(server: "http://b.example:9000", identity: nil, playerID: rig.scope.playerID)
        await rig.answer(0, Self.full(Self.songs, index: 1))

        #expect(rig.model.tracks.isEmpty)
        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands == [Self.fullCommand, Self.fullCommand])   // asked of the new one

        await rig.answer(1, Self.full(["Other 0", "Other 1"], index: 0))
        #expect(rig.model.tracks.map(\.title) == ["Other 0", "Other 1"])
        #expect(rig.model.rowsAreCurrent)
    }

    @Test func serverChange_dropsTheRows_andLateRepliesForThem() async {
        let rig = Rig()
        await rig.load()
        let oldRow = rig.model.tracks[3]
        rig.model.trackMayHaveChanged()          // request 1, to the old server
        rig.model.select(rig.model.tracks[2])    // request 2, to the old server

        rig.scope = QueueScope(server: "http://b.example:9000", identity: nil, playerID: rig.scope.playerID)
        rig.model.checkScope()
        #expect(rig.model.tracks.isEmpty)
        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands.last == Self.fullCommand)   // request 3, to the new one

        await rig.answer(1, Self.one(Self.songs, index: 2))
        await rig.answer(2, Self.one(Self.songs, index: 1, row: 2))
        rig.model.select(oldRow)
        #expect(rig.model.tracks.isEmpty)
        #expect(rig.runner.jumps.isEmpty)
        #expect(rig.runner.commands.count == 4)
    }

    @Test func sameAddress_anotherLMS_dropsTheRows() async throws {
        let rig = Rig()
        let first = try #require(ServerIdentity(uuid: "11111111-1111-4111-8111-111111111111"))
        let second = try #require(ServerIdentity(uuid: "22222222-2222-4222-8222-222222222222"))
        rig.scope = QueueScope(server: rig.scope.server, identity: first, playerID: rig.scope.playerID)
        await rig.load()

        // Reconnecting: the LMS is not known for a moment. The rows stay.
        rig.scope = QueueScope(server: rig.scope.server, identity: nil, playerID: rig.scope.playerID)
        rig.model.queueSeen(stamp(rig, index: 1))
        #expect(rig.model.tracks.count == 4)

        rig.scope = QueueScope(server: rig.scope.server, identity: second, playerID: rig.scope.playerID)
        rig.model.queueSeen(stamp(rig, index: 1))
        #expect(rig.model.tracks.isEmpty)
        #expect(rig.runner.commands == [Self.fullCommand, Self.fullCommand])
    }

    @Test func anotherPlayer_dropsTheRows_andItsPollIsNotThisQueue() async {
        let rig = Rig()
        await rig.load()
        // A poll reply for a player that is not the one shown.
        rig.model.queueSeen(QueueStamp(playerID: "11:11:11:11:11:11",
                                       result: Self.status(index: 5, count: 9, timestamp: Self.editedAt, rows: [])))
        #expect(rig.model.rowsAreCurrent)
        #expect(rig.runner.commands.count == 1)

        rig.scope = QueueScope(server: rig.scope.server, identity: nil, playerID: "11:11:11:11:11:11")
        rig.model.checkScope()
        #expect(rig.model.tracks.isEmpty)
        #expect(rig.runner.sent.last?.player == "11:11:11:11:11:11")
    }

    // MARK: - Shuffle

    @Test func shuffled_nextRow_keepsTheRows() async {
        let rig = Rig()
        await rig.load(shuffle: 1)
        rig.model.trackMayHaveChanged()
        await rig.answer(1, Self.one(Self.songs, index: 2, shuffle: 1))
        #expect(rig.runner.commands == [Self.fullCommand, Self.lightCommand])
        #expect(rig.model.currentIndex == 2)
    }

    @Test func shuffled_jumpThatMayHaveWrapped_loadsAgain() async {
        let rig = Rig()
        await rig.load(shuffle: 1)   // row 1 of 4 playing

        // A relative jump past the end reshuffles without a new timestamp and
        // lands on a higher index; the row there happens to be the same track.
        rig.model.trackMayHaveChanged()
        await rig.answer(1, Self.one(Self.songs, index: 3, shuffle: 1))

        #expect(!rig.model.rowsAreCurrent)
        #expect(rig.runner.commands == [Self.fullCommand, Self.lightCommand, Self.fullCommand])
        await rig.answer(2, Self.full(["Song 1", "Song 2", "Song 0", "Song 3"], index: 3, shuffle: 1))
        #expect(rig.model.currentIndex == 3)
        #expect(rig.model.tracks.first?.title == "Song 1")
    }

    // MARK: - Rows that are not the whole queue

    @Test func queueLongerThanTheRowsLoaded_everySongChangeIsOneFullLoad() async {
        let rig = Rig()
        rig.model.start()
        // 12 000 tracks, 4 of them came (stands for the 9999 asked for).
        let long = Self.status(index: 1, count: 12_000, rows: Self.songs.enumerated().map { Self.row($0.offset, $0.element) })
        await rig.answer(0, long)
        #expect(rig.model.rowsAreCurrent)

        rig.model.trackMayHaveChanged()
        #expect(rig.runner.commands == [Self.fullCommand, Self.fullCommand])
        #expect(rig.model.rowsAreCurrent)   // as before: the rows stay usable while they load

        await rig.answer(1, Self.status(index: 2, count: 12_000,
                                        rows: Self.songs.enumerated().map { Self.row($0.offset, $0.element) }))
        #expect(rig.model.currentIndex == 2)
        // The same when only the poll saw the change. The title and more
        // polls arriving while it loads start no second load.
        rig.model.queueSeen(stamp(rig, index: 3, count: 12_000))
        rig.model.trackMayHaveChanged()
        rig.model.queueSeen(stamp(rig, index: 3, count: 12_000))
        #expect(rig.runner.commands == [Self.fullCommand, Self.fullCommand, Self.fullCommand])
        await rig.answer(2, Self.status(index: 3, count: 12_000,
                                        rows: Self.songs.enumerated().map { Self.row($0.offset, $0.element) }))
        #expect(rig.model.currentIndex == 3)
        #expect(rig.runner.commands.count == 3)
    }

    @Test func olderLoad_doesNotReplaceANewerOne() async {
        let rig = Rig()
        await rig.load()
        rig.model.queueSeen(stamp(rig, index: 1, timestamp: Self.editedAt))        // request 1
        rig.scope = QueueScope(server: rig.scope.server, identity: nil, playerID: "11:11:11:11:11:11")
        rig.model.checkScope()                                                     // request 2
        await rig.answer(2, Self.full(["New 0", "New 1"], index: 0, timestamp: Self.editedAt + 5))
        await rig.answer(1, Self.full(Self.songs, index: 3, timestamp: Self.editedAt))
        #expect(rig.model.tracks.map(\.title) == ["New 0", "New 1"])
        #expect(rig.model.currentIndex == 0)
    }

    @Test func emptyQueue_pollsAskNothing() async {
        let rig = Rig()
        rig.model.start()
        await rig.answer(0, ["playlist_tracks": 0, "playlist shuffle": 0])
        #expect(rig.model.rowsAreCurrent)
        rig.model.queueSeen(QueueStamp(playerID: rig.scope.playerID, result: ["playlist_tracks": 0]))
        #expect(rig.runner.commands == [Self.fullCommand])
    }
}

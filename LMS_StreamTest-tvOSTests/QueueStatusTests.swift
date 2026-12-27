import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

/// The queue screen loads its rows again only when a light status says they changed.
struct QueueStatusTests {

    private let player = "aa:bb:cc:00:00:01"

    private func row(_ index: Int, title: String? = nil) -> [String: Any] {
        // LMS sends the first row's index as a string.
        ["id": 100 + index, "title": title ?? "Song \(index)", "artist": "A", "duration": 180.5,
         "playlist index": index == 0 ? "0" : index as Any]
    }

    private func reply(index: Int, count: Int = 4, shuffle: Int = 0, _ changes: [String: Any?] = [:]) -> [String: Any] {
        var result: [String: Any] = [
            "playlist_timestamp": 1798209129.67075, "playlist_tracks": count,
            "playlist_cur_index": "\(index)", "playlist shuffle": shuffle, "playlist_loop": [row(index)]
        ]
        for (key, value) in changes { result[key] = value }
        // Through JSON, so numbers have the types a real reply has.
        let data = try! JSONSerialization.data(withJSONObject: result)
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    /// Rows 0-3 loaded with row 1 playing, then `light` arrives.
    private func confirms(_ light: [String: Any], from lightPlayer: String? = nil, highlighted: Int = 1,
                          loaded: [String: Any]? = nil, rows: Range<Int> = 0..<4) -> Bool {
        QueueStatus(playerID: lightPlayer ?? player, result: light).confirms(
            rows: PlaylistTrack.parseLoop(rows.map { row($0) }),
            loadedWith: QueueStatus(playerID: player, result: loaded ?? reply(index: 1)),
            highlighted: highlighted)
    }

    @Test func songChange_keepsRows() {
        #expect(confirms(reply(index: 2)))
        #expect(confirms(reply(index: 0)))   // repeat all: back to the start
        #expect(confirms(reply(index: 2, shuffle: 1)))
    }

    @Test func numbersAsStrings_areTheSameQueue() {
        #expect(confirms(reply(index: 2, ["playlist_timestamp": "1798209129.67075",
                                          "playlist_tracks": "4", "playlist_cur_index": 2])))
    }

    @Test func edit_loadsAgain() {
        #expect(!confirms(reply(index: 2, ["playlist_timestamp": 1798209133.28984])))
        #expect(!confirms(reply(index: 2, ["playlist_timestamp": 1798209001.5])))   // server clock went back
        #expect(!confirms(reply(index: 2, count: 5)))
        #expect(!confirms(reply(index: 2), from: "11:11:11:11:11:11"))
    }

    @Test func missingField_loadsAgain() {
        for key in ["playlist_timestamp", "playlist_tracks", "playlist_cur_index", "playlist shuffle", "playlist_loop"] {
            // A missing shuffle mode only matters when the index went down.
            #expect(!confirms(reply(index: 0, [key: nil as Any?])), "\(key)")
        }
        #expect(!confirms(reply(index: 2), loaded: reply(index: 1, ["playlist_timestamp": nil as Any?])))
        #expect(!confirms([:]))
    }

    @Test func currentRowDiffers_loadsAgain() {
        // Radio: LMS changes the title without a new timestamp.
        #expect(!confirms(reply(index: 1, ["playlist_loop": [row(1, title: "New title")]])))
        #expect(!confirms(reply(index: 2, ["playlist_loop": [row(3)]])))
    }

    @Test func shuffledAndNotTheNextRow_loadsAgain() {
        // A jump past the end with "reshuffle on repeat": new order, old
        // timestamp, and the index it lands on can be lower, equal or higher.
        #expect(!confirms(reply(index: 0, shuffle: 1), highlighted: 3))
        #expect(!confirms(reply(index: 3, shuffle: 1), highlighted: 1))
        #expect(confirms(reply(index: 3), highlighted: 1))   // not shuffled: a plain jump
        #expect(confirms(reply(index: 1, shuffle: 1), highlighted: 1))
    }

    @Test func incompleteRows_loadAgain() {
        // A row LMS or the parser skipped, or a queue longer than the 9999 asked for.
        #expect(!confirms(reply(index: 2), rows: 0..<3))
        #expect(!confirms(reply(index: 7), rows: 0..<4))
    }
}

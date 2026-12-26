import Testing
import Foundation
import Combine
@testable import LMS_StreamTest_tvOS

/// bd 9dtq (GH #103): choosing and controlling another LMS player.
struct ControlledPlayerTests {

    private let tv = "aa:bb:cc:00:00:01"

    private func playersResult() -> [String: Any] {
        ["count": 4, "players_loop": [
            ["playerid": "AA:BB:CC:00:00:01", "name": "Living Room", "modelname": "LyrPlay", "connected": 1, "power": 1, "isplaying": 0],
            ["playerid": "11:11:11:11:11:11", "name": "WiiM Ultra", "modelname": "SqueezeLite", "connected": 1, "power": 1, "isplaying": 1],
            ["playerid": "22:22:22:22:22:22", "name": "Bedroom", "model": "baby", "connected": "1", "power": 0, "isplaying": 0],
            ["playerid": "33:33:33:33:33:33", "name": "Garage Pi", "connected": 0, "power": 0, "isplaying": 0],
        ]]
    }

    @Test func players_parsesFlagsAsIntsOrStrings() {
        let players = PlayerList.players(from: playersResult())
        #expect(players.count == 4)
        #expect(players[1].name == "WiiM Ultra" && players[1].isPlaying && players[1].isConnected)
        #expect(players[2].model == "baby" && players[2].isConnected && !players[2].isPoweredOn)
        #expect(!players[3].isConnected)
    }

    @Test func choices_thisDeviceFirstThenByName() {
        let players = PlayerList.players(from: playersResult())
        let choices = PlayerList.choices(players: players, groups: [], thisDeviceID: tv)
        #expect(choices.map(\.name) == ["Living Room", "Bedroom", "Garage Pi", "WiiM Ultra"])
        #expect(choices[0].isThisDevice)
        #expect(!choices[2].isConnected)
    }

    @Test func choices_syncedGroupIsOneRowTargetingAConnectedMember() {
        let players = PlayerList.players(from: playersResult())
        let groups = PlayerList.syncGroups(from: ["syncgroups_loop": [
            ["sync_members": "33:33:33:33:33:33,11:11:11:11:11:11", "sync_member_names": "Garage Pi,WiiM Ultra"]
        ]])
        let choices = PlayerList.choices(players: players, groups: groups, thisDeviceID: tv)
        let group = try! #require(choices.first { $0.isGroup })
        #expect(group.name == "Garage Pi + WiiM Ultra")
        #expect(group.id == "11:11:11:11:11:11")   // Garage Pi is not connected
        #expect(choices.count == 3)
    }

    @Test func choices_groupWithThisDeviceIsThisDevice() {
        let players = PlayerList.players(from: playersResult())
        let groups = [LMSSyncGroup(memberIDs: ["11:11:11:11:11:11", "AA:BB:CC:00:00:01"])]
        let choices = PlayerList.choices(players: players, groups: groups, thisDeviceID: tv)
        #expect(choices[0].isThisDevice && choices[0].isGroup)
        #expect(choices[0].id == tv)
    }

    @Test func status_parsesLibraryTrack() {
        let status = PlayerStatus.parse([
            "mode": "play", "time": "51.2", "duration": 278.0, "mixer volume": 62,
            "playlist repeat": 2, "playlist shuffle": 1, "power": 1,
            "playlist_loop": [["title": "Coastline Static", "artist": "Marisol Vega",
                               "album": "Blue Hour Drive", "coverid": 12345]]
        ])
        #expect(status.isPlaying && status.hasTrack)
        #expect(status.time == 51.2 && status.duration == 278)
        #expect(status.title == "Coastline Static" && status.coverID == "12345")
        #expect(status.volume == 62 && status.repeatMode == 2 && status.shuffleMode == 1)
    }

    @Test func status_radioShowsTheSongAndKeepsTheStation() {
        let status = PlayerStatus.parse([
            "mode": "play", "remote": 1, "current_title": "Artist - Song",
            "playlist_loop": [["title": "Radio Paradise", "artwork_url": "/imageproxy/x/image.png"]]
        ])
        #expect(status.title == "Artist - Song")
        #expect(status.album == "Radio Paradise")
        #expect(status.duration == 0)
    }

    @Test func status_emptyPlaylistHasNoTrack() {
        let status = PlayerStatus.parse(["mode": "stop", "power": 0])
        #expect(!status.hasTrack && !status.isPoweredOn && !status.isPlaying)
    }

    /// bd 92bz.10: a poll reply that changes nothing must not publish, or
    /// every observing view redraws once a second for a paused player.
    @MainActor @Test func pollResult_unchangedPausedStatusPublishesNothing() {
        let id = "11:11:11:11:11:11"
        let player = ControlledPlayer(testingSelectedID: id)
        let paused: [String: Any] = [
            "mode": "pause", "time": 12.5, "duration": 278.0, "mixer volume": 62, "power": 1,
            "playlist_loop": [["title": "Coastline Static", "artist": "Marisol Vega"]]
        ]

        var published = 0
        let observer = player.objectWillChange.sink { published += 1 }
        defer { observer.cancel() }

        player.handlePollResult(paused, for: id, generation: 0)
        #expect(player.status?.title == "Coastline Static")
        #expect(published > 0)

        published = 0
        player.handlePollResult(paused, for: id, generation: 0)
        player.handlePollResult(paused, for: id, generation: 0)
        #expect(published == 0)

        var moved = paused
        moved["time"] = 13.5
        player.handlePollResult(moved, for: id, generation: 0)
        #expect(published == 1)
        #expect(player.status?.time == 13.5)
    }

    /// Up Next hears of the queue with every successful poll, also an
    /// unchanged one: it may have been busy when the queue changed.
    @MainActor @Test func pollResult_everySuccessfulPollReportsTheQueue() {
        let id = "11:11:11:11:11:11"
        let player = ControlledPlayer(testingSelectedID: id)
        let reply: [String: Any] = ["mode": "play", "playlist_timestamp": 1798209129.5, "playlist_tracks": "4",
                                    "playlist_cur_index": "2"]
        var seen: [QueueStamp] = []
        let observer = player.queuePolled.sink { seen.append($0) }
        defer { observer.cancel() }

        player.handlePollResult(reply, for: id, generation: 0)
        player.handlePollResult(reply, for: id, generation: 0)
        #expect(seen.count == 2)
        #expect(seen.last?.playerID == id && seen.last?.trackCount == 4 && seen.last?.currentIndex == 2)

        player.handlePollResult(nil, for: id, generation: 0)             // failed
        player.handlePollResult(reply, for: "22:22:22:22:22:22", generation: 0)   // another player's
        player.handlePollResult(reply, for: id, generation: 7)           // from before a command
        #expect(seen.count == 2)
    }

    /// A failing poll publishes once, not on every failed poll.
    @MainActor @Test func pollResult_repeatedFailurePublishesOnce() {
        let id = "11:11:11:11:11:11"
        let player = ControlledPlayer(testingSelectedID: id)
        var published = 0
        let observer = player.objectWillChange.sink { published += 1 }
        defer { observer.cancel() }

        player.handlePollResult(nil, for: id, generation: 0)
        player.handlePollResult([:], for: id, generation: 0)
        #expect(player.statusFailed)
        #expect(published == 1)
    }

    /// The previous song's cover must not stay under the new title. A failed
    /// download is tried three times, and only while its player is selected.
    @MainActor @Test func aFailedCoverIsClearedAndTriedThreeTimes() async throws {
        func until(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<5000 where !condition() { try? await Task.sleep(nanoseconds: 1_000_000) }
            return condition()
        }
        func status(cover port: Int) -> PlayerStatus {
            PlayerStatus.parse(["mode": "pause", "playlist_loop": [
                ["title": "Song", "artwork_url": "http://127.0.0.1:\(port)/\(UUID().uuidString).png"]]])
        }
        let covers = try CoverServer()
        let broken = try WebServer()   // answers a cover request with JSON
        defer { covers.stop(); broken.stop() }
        let player = ControlledPlayer(testingSelectedID: "11:11:11:11:11:11")
        player.artworkRetryDelay = 10_000_000

        player.apply(status(cover: covers.port))
        #expect(await until { player.artwork != nil })
        let next = status(cover: broken.port)
        player.apply(next)
        #expect(await until { player.artwork == nil }, "the previous song's cover is still shown")
        #expect(await until { broken.requestCount >= 3 }, "the cover was not asked for again")
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(broken.requestCount == 3, "a cover that never loads is asked for without end")

        player.artworkRetryDelay = 300_000_000
        player.apply(status(cover: broken.port))
        #expect(await until { broken.requestCount == 4 })
        player.selectThisDevice()
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(broken.requestCount == 4, "the cover of a player no longer selected was asked for")
    }
}

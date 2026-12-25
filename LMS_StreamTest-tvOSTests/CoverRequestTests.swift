import Testing
import UIKit
@testable import LMS_StreamTest_tvOS

/// One cover download per album, not one per track.
@MainActor
struct CoverRequestTests {

    /// LMS: `c` is coverid, `C` is compilation. With `C` every row fell back to
    /// its track id, a different URL for the same picture.
    @Test func trackListsAskForCoverID() {
        for tags in [BuiltinTrackListView.albumTags, BuiltinTrackListView.playlistTags] {
            #expect(tags.hasPrefix("tags:"))
            #expect(tags.dropFirst(5).contains("c"))
            #expect(!tags.contains("C"))
        }
    }

    private let url = URL(string: "http://127.0.0.1/music/0a1b2c3d/cover_200x200_o.jpg")!

    /// Lets every task that can run do so.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// Fetches that end when the test says so, or when they are cancelled.
    @MainActor private final class Fetches {
        var count = 0
        var open = false
        let picture = UIImage()
        func fetch(_ result: UIImage?) async -> UIImage? {
            count += 1
            while !open {
                if Task.isCancelled { return nil }
                await Task.yield()
            }
            return result
        }
    }

    @Test func rowsShowingTogetherShareOneRequest() async {
        let fetches = Fetches()
        let rows = (0..<8).map { _ in
            Task { await SharedImageFetch.image(for: url) { await fetches.fetch(fetches.picture) } }
        }
        await settle()
        #expect(fetches.count == 1)
        fetches.open = true
        for row in rows { #expect(await row.value === fetches.picture) }
        #expect(fetches.count == 1)
    }

    @Test func differentCoversAreFetchedSeparately() async {
        let fetches = Fetches()
        fetches.open = true
        for i in 0..<3 {
            _ = await SharedImageFetch.image(for: url.appendingPathComponent("\(i)")) { await fetches.fetch(fetches.picture) }
        }
        #expect(fetches.count == 3)
    }

    /// The row that fetches scrolls away: its request stops, and one of the
    /// rows still waiting asks again.
    @Test func waitingRowsSurviveTheFetchingRowsCancel() async {
        let fetches = Fetches()
        let rows = (0..<4).map { _ in
            Task { await SharedImageFetch.image(for: url) { await fetches.fetch(fetches.picture) } }
        }
        await settle()
        rows[0].cancel()
        #expect(await rows[0].value == nil)
        await settle()
        #expect(fetches.count == 2)
        fetches.open = true
        for row in rows.dropFirst() { #expect(await row.value === fetches.picture) }
        #expect(fetches.count == 2)
    }

    /// One dropped reply costs one row its cover, as it did when every row
    /// asked for itself.
    @Test func oneDroppedReplyLeavesTheOtherRowsTheirCover() async {
        let fetches = Fetches()
        let rows = (0..<8).map { _ in
            Task { await SharedImageFetch.image(for: url) { await fetches.fetch(fetches.count == 0 ? nil : fetches.picture) } }
        }
        await settle()
        fetches.open = true
        var covers = 0
        for row in rows where await row.value != nil { covers += 1 }
        #expect(covers == 7)
        #expect(fetches.count == 2)
    }

    /// A server that fails is asked twice, not once per waiting row; the next
    /// remount asks again.
    @Test func aFailureIsSharedAndNotRemembered() async {
        let fetches = Fetches()
        let rows = (0..<8).map { _ in
            Task { await SharedImageFetch.image(for: url) { await fetches.fetch(nil) } }
        }
        await settle()
        fetches.open = true
        for row in rows { #expect(await row.value == nil) }
        #expect(fetches.count == 2)
        let again = await SharedImageFetch.image(for: url) { await fetches.fetch(fetches.picture) }
        #expect(again === fetches.picture)
    }
}

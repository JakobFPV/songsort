import Foundation
import Testing
@testable import SongSortCore

private func track(seconds: Int = 200) -> Track {
    Track(id: "t", name: "Paper Lanterns", artists: ["Marlow Rivers"], album: "Night Market", releaseYear: 2019, durationMs: seconds * 1000)
}

private actor ScriptedSource: HighlightSource {
    private var answers: [Result<Int?, URLError>]
    private(set) var asked = 0

    init(_ answers: [Result<Int?, URLError>]) { self.answers = answers }

    func highlightMs(for track: Track) async throws -> Int? {
        asked += 1
        return try answers.removeFirst().get()
    }
}

@Suite("Where a song starts playing")
@MainActor
struct HighlightsTests {
    @Test func estimateLeavesRoomToListen() {
        #expect(track(seconds: 200).estimatedHighlightMs == 60_000)
        #expect(track(seconds: 40).estimatedHighlightMs == 10_000)
        #expect(track(seconds: 20).estimatedHighlightMs == 0)
    }

    @Test func withoutASourceTheEstimateIsReadyAtOnce() {
        let highlights = Highlights()
        #expect(highlights.isResolved(track()))
        #expect(highlights.startMs(for: track()) == 60_000)
    }

    @Test func asksTheSourceOnce() async {
        let source = ScriptedSource([.success(39_000)])
        let highlights = Highlights(source: source)
        await highlights.resolve(track()).value
        await highlights.resolve(track()).value
        #expect(highlights.startMs(for: track()) == 39_000)
        #expect(await source.asked == 1)
    }

    @Test func unknownSongUsesTheEstimate() async {
        let highlights = Highlights(source: ScriptedSource([.success(nil)]))
        await highlights.resolve(track()).value
        #expect(highlights.isResolved(track()))
        #expect(highlights.startMs(for: track()) == 60_000)
    }

    @Test func aFailedLookupIsTriedAgain() async {
        let highlights = Highlights(source: ScriptedSource([.failure(URLError(.timedOut)), .success(39_000)]))
        await highlights.resolve(track()).value
        #expect(!highlights.isResolved(track()))
        #expect(highlights.startMs(for: track()) == 60_000)
        await highlights.resolve(track()).value
        #expect(highlights.startMs(for: track()) == 39_000)
    }
}

import Foundation
import Testing
@testable import SongSortCore

@Suite("Bug fixes")
@MainActor
struct RegressionTests {
    @Test func anUnreadableProgressFileIsKept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("songsort-\(UUID()).json")
        try Data("not json".utf8).write(to: url)
        #expect(JSONFileStatePersistence(fileURL: url).load() == nil)
        #expect(try String(contentsOf: url.appendingPathExtension("unreadable"), encoding: .utf8) == "not json")
    }

    @Test func aProgressFileMissingNewerFieldsStillLoads() throws {
        let state = try JSONDecoder().decode(PersistedState.self, from: Data(#"{"version":1,"sourceNames":{"liked":"Liked Songs"}}"#.utf8))
        #expect(state.sourceNames["liked"] == "Liked Songs")
        #expect(state.ledgers.isEmpty)
    }

    @Test func aNullPlaylistDoesNotBreakTheList() async throws {
        let json = #"{"items":[null,{"id":"a","name":"Mine","owner":{"id":"me"}}],"total":2,"offset":0}"#
        let transport = StubTransport { _, _ in .init(json: json) }
        let page = try await SpotifyClient(transport: transport, tokens: FixedTokens()).myPlaylists(offset: 0, limit: 50)
        #expect(page.items.map(\.id) == ["a"])
        #expect(page.rawCount == 2)
    }

    @Test func aFailedPostIsNotRepeated() async {
        let transport = StubTransport { _, _ in .init(status: 502) }
        let client = SpotifyClient(transport: transport, tokens: FixedTokens(), sleep: { _ in })
        await #expect(throws: SpotifyError.server(status: 502)) {
            try await client.addToPlaylist(playlistID: "p", uris: ["spotify:track:a"])
        }
        #expect(transport.requests.count == 1)
    }

    @Test func aSongTakenOutOfRejectedInSpotifyIsAddedAgain() async throws {
        let clock = TestClock()
        let track = Track(id: "a", name: "A", artists: [], album: "", releaseYear: nil, durationMs: 1000)
        let api = InMemorySpotifyAPI(liked: [track])
        let store = StateStore(persistence: InMemoryStatePersistence())
        let sync = SyncEngine(store: store, api: api, now: { clock.now })

        store.update { $0.outbox.enqueue(SortSource.likedSongs.rejectOps(for: track), decisionID: UUID(), now: clock.now, hold: 0) }
        await sync.runOnce()
        let rejected = try #require(await api.playlist(named: "Rejected \u{2013} Liked Songs"))
        // In Spotify: moved back out of Rejected and liked again.
        try await api.removeFromPlaylist(playlistID: rejected.id, uris: [track.uri])
        try await api.saveToLibrary(uris: [track.uri])
        clock.advance(by: SyncEngine.contentsLifetime + 1)

        store.update { $0.outbox.enqueue(SortSource.likedSongs.rejectOps(for: track), decisionID: UUID(), now: clock.now, hold: 0) }
        await sync.runOnce()
        #expect(await api.playlist(id: rejected.id)?.uris == [track.uri])
    }
}

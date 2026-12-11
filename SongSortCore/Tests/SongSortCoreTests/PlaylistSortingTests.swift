import Foundation
import Testing
@testable import SongSortCore

private let songs = (1...5).map {
    Track(id: "p\($0)", name: "Song \($0)", artists: ["Artist"], album: "Album", releaseYear: 2020, durationMs: 200_000)
}
private func uris(_ numbers: Int...) -> [String] { numbers.map { songs[$0 - 1].uri } }
private let rejectedName = "Rejected \u{2013} Road Trip"

@Suite("Sorting a playlist")
@MainActor
struct PlaylistSortingTests {
    let clock = TestClock()
    let api = InMemorySpotifyAPI(liked: songs)
    let store = StateStore(persistence: InMemoryStatePersistence())

    private func start(_ contents: [String]) async -> (id: String, session: SortSession, sync: SyncEngine) {
        let id = await api.addPlaylist(name: "Road Trip", uris: contents)
        let clock = self.clock
        let sync = SyncEngine(store: store, api: api, now: { clock.now })
        let session = SortSession(source: .playlist(id: id, name: "Road Trip"), api: api, store: store, sync: nil, hold: 0, now: { clock.now })
        await session.load()
        return (id, session, sync)
    }

    private func contents(_ id: String) async -> [String] {
        await api.playlist(id: id)?.uris ?? []
    }

    @Test func showsTheSongsInPlaylistOrderOnce() async {
        let (_, session, _) = await start(uris(3, 1, 3, 2))
        #expect(session.queue.map(\.id) == ["p3", "p1", "p2"])
        #expect(session.counterText == "1 / 3")
    }

    @Test func rejectMovesEveryCopyToItsOwnRejectedPlaylist() async {
        let (id, session, sync) = await start(uris(1, 2, 3, 2))
        session.keep()
        session.reject()
        await sync.runOnce()
        #expect(await contents(id) == uris(1, 3))
        #expect(await api.playlist(named: rejectedName)?.uris == uris(2))
        #expect(await api.isLiked(songs[1].uri), "Liked Songs is left alone")
    }

    @Test func undoPutsEveryCopyBackWhereItWas() async {
        let original = uris(1, 2, 3, 2, 4, 2)
        let (id, session, sync) = await start(original)
        session.keep()
        session.reject()
        await sync.runOnce()
        session.undo()
        await sync.runOnce()
        #expect(await contents(id) == original)
        #expect(await api.playlist(named: rejectedName)?.uris == [])
        #expect(session.current?.id == "p2")
    }

    @Test func undoingSeveralRejectsRestoresTheOriginalOrder() async {
        let original = uris(1, 2, 3, 4, 5)
        let (id, session, sync) = await start(original)
        session.reject()
        session.keep()
        session.reject()
        session.reject()
        await sync.runOnce()
        #expect(await contents(id) == uris(2, 5))
        while session.canUndo { session.undo() }
        await sync.runOnce()
        #expect(await contents(id) == original)
    }

    @Test func undoBeforeSendingNeverTouchesSpotify() async {
        let (id, session, sync) = await start(uris(1, 2))
        await api.clearCalls()
        session.reject()
        session.undo()
        await sync.runOnce()
        #expect(await api.calls.filter(\.isWrite).isEmpty)
        #expect(await contents(id) == uris(1, 2))
    }

    @Test func ifThePlaylistGotShorterTheSongGoesToTheEnd() async throws {
        let (id, session, sync) = await start(uris(1, 2, 3, 4))
        session.keep()
        session.keep()
        session.keep()
        session.reject()
        await sync.runOnce()
        // Edited in Spotify meanwhile.
        try await api.removeFromPlaylist(playlistID: id, uris: uris(1, 2))
        session.undo()
        await sync.runOnce()
        #expect(await contents(id) == uris(3, 4))
        #expect(sync.failedWrites.isEmpty)
    }

    @Test func aRestoreThatAlreadyWentThroughIsNotRepeated() async throws {
        let (id, session, sync) = await start(uris(1, 2, 3))
        session.keep()
        session.reject()
        await sync.runOnce()
        session.undo()
        // The insert reached Spotify, but the answer never reached us.
        try await api.addToPlaylist(playlistID: id, uris: uris(2), position: 1)
        await sync.runOnce()
        #expect(await contents(id) == uris(1, 2, 3))
    }

    @Test func sortedSongsStayGoneAfterReloading() async {
        let (id, session, sync) = await start(uris(1, 2, 3))
        session.keep()
        session.reject()
        await sync.runOnce()
        let again = SortSession(source: .playlist(id: id, name: "Road Trip"), api: api, store: store, sync: nil)
        await again.load()
        #expect(again.queue.map(\.id) == ["p3"])
        #expect(again.counterText == "3 / 3")
    }

    @Test func aRejectStillWaitingCountsAsGoneAndUndoStillWorks() async {
        let (id, session, _) = await start(uris(1, 2, 3))
        session.reject()
        let again = SortSession(source: .playlist(id: id, name: "Road Trip"), api: api, store: store, sync: nil)
        await again.load()
        #expect(again.queue.map(\.id) == ["p2", "p3"])
        again.undo()
        #expect(again.queue.map(\.id) == ["p1", "p2", "p3"])
        #expect(store.state.outbox.unsentCount == 0)
    }

    @Test func listsOnlyPlaylistsYouCanEditWithoutTheRejectedOnes() async throws {
        let mine = await api.addPlaylist(name: "Mine")
        let shared = await api.addPlaylist(name: "Shared", ownerID: "friend", isCollaborative: true)
        _ = await api.addPlaylist(name: "Someone else's", ownerID: "friend")
        _ = await api.addPlaylist(name: "Rejected \u{2013} Mine")
        let renamed = await api.addPlaylist(name: "My bin")
        let list = try await api.sortablePlaylists(userID: "me", rejectedIDs: [renamed])
        #expect(Set(list.map(\.id)) == [mine, shared])
    }

    @Test func insertingAtAPositionSendsIt() async throws {
        let transport = StubTransport { _, _ in .init() }
        let client = SpotifyClient(transport: transport, tokens: FixedTokens())
        try await client.addToPlaylist(playlistID: "PL1", uris: ["spotify:track:a"], position: 3)
        #expect(transport.requests[0].jsonBody?["position"] as? Int == 3)
        try await client.addToPlaylist(playlistID: "PL1", uris: ["spotify:track:a"])
        #expect(transport.requests[1].jsonBody?["position"] == nil)
    }
}

import Foundation
import Testing
@testable import SongSortCore

private func song(_ id: String, artist: String, year: Int = 2018) -> Track {
    Track(id: id, name: id, artists: [artist], album: "Album", releaseYear: year, durationMs: 200_000)
}

private let liked = [song("liked1", artist: "Known", year: 2018), song("liked2", artist: "Known", year: 2019)]

/// One familiar indie artist with three albums, and search results for "indie".
private func catalog(searchResults: [Track]? = nil, genres: [String] = ["indie rock"]) -> InMemorySpotifyAPI.DiscoverCatalog {
    .init(
        topArtists: [Artist(id: "k", name: "Known", genres: genres)],
        albums: ["k": [Album(id: "old", name: "Old", releaseYear: 2010), Album(id: "new", name: "New", releaseYear: 2024), Album(id: "mid", name: "Mid", releaseYear: 2018)]],
        albumTracks: [
            "new": [song("liked1", artist: "Known"), song("n1", artist: "Known"), song("n2", artist: "Known")],
            "mid": [song("m1", artist: "Known")],
            "old": [song("o1", artist: "Known")],
        ],
        genreTracks: ["indie": searchResults ?? [
            song("s1", artist: "Stranger"),
            song("ancient", artist: "Stranger", year: 1955),
            song("known-in-search", artist: "Known"),
            song("liked2", artist: "Stranger"),
            song("s2", artist: "Other"),
        ]]
    )
}

@Suite("Discover")
@MainActor
struct DiscoverTests {
    private func api(_ catalog: InMemorySpotifyAPI.DiscoverCatalog) async -> InMemorySpotifyAPI {
        let api = InMemorySpotifyAPI(liked: liked)
        await api.setDiscoverCatalog(catalog)
        return api
    }

    @Test func mixesFamiliarArtistsWithNewOnesAndSkipsWhatYouHave() async throws {
        let engine = DiscoverEngine(api: await api(catalog()), genres: ["indie"], excluding: [])
        let batch = try await engine.next()
        // One song per album, newest album first, never one you already saved.
        #expect(batch.filter { $0.reason == "From an artist you like" }.map(\.track.id) == ["n1", "m1", "o1"])
        // From search: nothing decades off your usual years, nothing by artists you know, nothing saved.
        #expect(batch.filter { $0.reason == "New in indie" }.map(\.track.id) == ["s1", "s2"])
    }

    @Test func neverOffersAnExcludedSong() async throws {
        let engine = DiscoverEngine(api: await api(catalog()), genres: ["indie"], excluding: ["n1", "s1"])
        let ids = try await engine.next().map(\.track.id)
        #expect(!ids.contains("n1") && !ids.contains("s1"))
        #expect(ids.contains("n2"))
    }

    @Test func saysWhenAGenreRunsOutInsteadOfLoweringTheBar() async throws {
        let engine = DiscoverEngine(api: await api(catalog()), genres: ["indie"], excluding: [])
        _ = try await engine.next()
        #expect(try await engine.next().isEmpty)
        #expect(engine.exhaustedGenres == ["indie"])
        #expect(engine.isExhausted)
    }

    @Test func withoutArtistGenresItUsesSearchOnly() async throws {
        let engine = DiscoverEngine(api: await api(catalog(genres: [])), genres: ["indie"], excluding: [])
        let batch = try await engine.next()
        #expect(batch.map(\.reason).allSatisfy { $0 == "New in indie" })
        #expect(!batch.isEmpty)
    }

    private func session(_ api: InMemorySpotifyAPI, _ store: StateStore) async -> SortSession {
        store.update { $0.discoverGenres = ["indie"] }
        let session = SortSession(source: .discover, api: api, store: store, sync: nil, hold: 0)
        await session.load()
        return session
    }

    @Test func keepSavesToLikedSongsAndRejectOnlyRemembers() async {
        let api = await api(catalog())
        let store = StateStore(persistence: InMemoryStatePersistence())
        let sync = SyncEngine(store: store, api: api)
        let session = await session(api, store)
        let first = session.current!
        #expect(session.counterText == "Song 1")
        #expect(session.reasons[first.id] != nil)
        session.keep()
        let second = session.current!
        session.reject()
        await sync.runOnce()
        #expect(await api.isLiked(first.uri))
        #expect(await !api.isLiked(second.uri))
        #expect(await api.playlists.isEmpty, "Discover never creates a Rejected playlist")
    }

    @Test func keepCanGoToAPlaylistAndUndoTakesItOutAgain() async {
        let api = await api(catalog())
        let target = await api.addPlaylist(name: "Found")
        let store = StateStore(persistence: InMemoryStatePersistence())
        store.update { $0.discoverPlaylistID = target }
        let sync = SyncEngine(store: store, api: api)
        let session = await session(api, store)
        let first = session.current!
        session.keep()
        await sync.runOnce()
        #expect(await api.playlist(id: target)?.uris == [first.uri])
        session.undo()
        await sync.runOnce()
        #expect(await api.playlist(id: target)?.uris == [])
        #expect(session.current?.id == first.id)
    }

    @Test func rejectedSongsNeverComeBackAndItEndsCleanly() async {
        let api = await api(catalog())
        let store = StateStore(persistence: InMemoryStatePersistence())
        let session = await session(api, store)
        var seen: [String] = []
        for _ in 0..<20 {
            await session.waitForRefill()
            guard let track = session.current else { break }
            seen.append(track.id)
            session.reject()
        }
        await session.waitForRefill()
        #expect(Set(seen).count == seen.count)
        #expect(session.phase == .finished)
        let again = await self.session(api, store)
        #expect(again.queue.allSatisfy { !seen.contains($0.id) })
    }

    @Test func keepsLookingPastManyAlbumsYouAlreadyHave() async throws {
        let albums = (0..<60).map { Album(id: "a\($0)", name: "A", releaseYear: 2060 - $0) }
        let saved = (0..<59).map { song("have\($0)", artist: "Known") }
        let api = InMemorySpotifyAPI(liked: saved)
        var tracks = Dictionary(uniqueKeysWithValues: (0..<59).map { ("a\($0)", [saved[$0]]) })
        tracks["a59"] = [song("unheard", artist: "Known")]
        await api.setDiscoverCatalog(.init(topArtists: [Artist(id: "k", name: "Known", genres: ["indie"])], albums: ["k": albums], albumTracks: tracks))
        let engine = DiscoverEngine(api: api, genres: ["indie"], excluding: [])
        #expect(try await engine.next().map(\.track.id) == ["unheard"])
    }

    @Test func aFailedSearchLosesNothingAlreadyFound() async throws {
        let api = await api(catalog())
        await api.failNext(.search, with: .offline)
        let engine = DiscoverEngine(api: api, genres: ["indie"], excluding: [])
        await #expect(throws: SpotifyError.offline) { try await engine.next() }
        let ids = try await engine.next().map(\.track.id)
        #expect(["n1", "m1", "o1"].allSatisfy(ids.contains))
    }

    @Test func offersYourGenresFirst() {
        let options = GenreList.options(from: [
            Artist(id: "1", name: "A", genres: ["shoegaze", "dream pop"]),
            Artist(id: "2", name: "B", genres: ["shoegaze"]),
        ])
        #expect(options.prefix(2) == ["shoegaze", "dream pop"])
        #expect(options.contains("rock"))
        #expect(Set(options).count == options.count)
    }

    @Test func requestsUseTheCatalogEndpoints() async throws {
        let transport = StubTransport { request, _ in
            switch request.url!.path {
            case "/v1/search": .init(json: #"{"tracks":{"items":[null,{"id":"x","name":"X","type":"track","duration_ms":1000}],"total":2,"offset":0}}"#)
            case "/v1/me/top/artists": .init(json: #"{"items":[{"id":"a","name":"A"}],"total":1}"#)
            case "/v1/artists/a/albums": .init(json: #"{"items":[{"id":"al","name":"Al","release_date":"2021-03-01"}],"total":1}"#)
            default: .init(json: #"{"items":[{"id":"t","name":"T","type":"track","duration_ms":1000}],"total":1}"#)
            }
        }
        let client = SpotifyClient(transport: transport, tokens: FixedTokens())
        let found = try await client.searchTracks(genre: "hip hop", offset: 0)
        #expect(found.items.map(\.id) == ["x"])
        #expect(transport.requests[0].queryItems["q"] == "genre:\"hip hop\"")
        #expect(transport.requests[0].queryItems["limit"] == "10")
        #expect(try await client.topArtists() == [Artist(id: "a", name: "A", genres: [])])
        let album = try #require(await client.albums(artistID: "a").first)
        #expect(album.releaseYear == 2021)
        let track = try #require(await client.albumTracks(album).first)
        #expect(track.album == "Al" && track.releaseYear == 2021)
        #expect(transport.requests.last?.url?.path == "/v1/albums/al/tracks")
    }
}

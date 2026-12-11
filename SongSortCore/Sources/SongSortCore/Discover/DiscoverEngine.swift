import Foundation

public struct Artist: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// Deprecated by Spotify, so often empty.
    public let genres: [String]

    public init(id: String, name: String, genres: [String]) {
        self.id = id
        self.name = name
        self.genres = genres
    }
}

public struct Album: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let releaseYear: Int?
    public let artworkURL: URL?

    public init(id: String, name: String, releaseYear: Int?, artworkURL: URL? = nil) {
        self.id = id
        self.name = name
        self.releaseYear = releaseYear
        self.artworkURL = artworkURL
    }
}

/// A song Discover offers, and why.
public struct Suggestion: Sendable, Equatable {
    public let track: Track
    public let reason: String
}

/// Offers songs you haven't saved, about 60 % from artists you already listen to (one per album,
/// newest first) and 40 % found by searching your genres, near the release years you usually like.
///
/// Spotify gives new apps no recommendations, so this is built from top artists and search.
@MainActor
public final class DiscoverEngine {
    /// Search results further than this from your usual release year don't count as a match.
    static let yearWindow = 20
    static let familiarPerRound = 6
    static let newPerRound = 4
    /// Search pages without a single match before a genre counts as used up.
    static let missesBeforeGivingUp = 3

    public let genres: [String]
    /// Genres with no good matches left.
    public private(set) var exhaustedGenres: [String] = []

    private let api: SpotifyAPI
    private var excluded: Set<String>
    private var prepared = false
    private var usualYear: Int?
    private var knownArtists: Set<String> = []
    private var artists: [Artist] = []
    private var albums: [String: [Album]] = [:]
    private var liveGenres: [String]
    private var offsets: [String: Int] = [:]
    private var misses: [String: Int] = [:]
    /// Matches found but not handed out yet, so a failed request later in a round loses none.
    private var familiar: [Suggestion] = []
    private var spare: [Suggestion] = []

    public init(api: SpotifyAPI, genres: [String], excluding trackIDs: Set<String>) {
        self.api = api
        self.genres = genres
        self.liveGenres = genres
        self.excluded = trackIDs
    }

    public var isExhausted: Bool { prepared && artists.isEmpty && liveGenres.isEmpty && familiar.isEmpty && spare.isEmpty }

    /// The next few songs. Empty means there's nothing good left.
    public func next() async throws -> [Suggestion] {
        try await prepare()
        // A round can come up empty (everything already saved) without being out of songs,
        // so try plenty of them. The limit protects Spotify's request quota.
        for _ in 0..<10 where !isExhausted {
            try await findFamiliar()
            let new = try await fromSearch()
            let mixed = Self.mix(familiar, new)
            familiar = []
            if !mixed.isEmpty { return mixed }
        }
        return []
    }

    private func prepare() async throws {
        guard !prepared else { return }
        let top = try await api.topArtists()
        let recent = try await api.savedTracks(offset: 0, limit: SpotifyLimits.savedTracksPage)
        let years = recent.items.compactMap(\.releaseYear).sorted()
        usualYear = years.isEmpty ? nil : years[years.count / 2]
        knownArtists = Set(top.map { $0.name.lowercased() })
        // Without genre data no artist matches, and Discover runs on search alone.
        artists = top.filter { Self.matches($0.genres, genres) }
        prepared = true
    }

    static func matches(_ artistGenres: [String], _ wanted: [String]) -> Bool {
        artistGenres.contains { genre in
            wanted.contains { genre.localizedCaseInsensitiveContains($0) }
        }
    }

    private func findFamiliar() async throws {
        var requests = 0
        while familiar.count < Self.familiarPerRound, requests < 12, let artist = artists.first {
            if albums[artist.id] == nil {
                requests += 1
                let page = try await api.albums(artistID: artist.id)
                albums[artist.id] = page.sorted { ($0.releaseYear ?? 0) > ($1.releaseYear ?? 0) }
            }
            guard let album = albums[artist.id]?.first else {
                artists.removeFirst()
                continue
            }
            requests += 1
            let tracks = try await api.albumTracks(album)
            if let pick = try await unheard(tracks).first {
                excluded.insert(pick.id)
                familiar.append(Suggestion(track: pick, reason: "From an artist you like"))
            }
            albums[artist.id]?.removeFirst()
            // Next artist's turn.
            artists.removeFirst()
            artists.append(artist)
        }
    }

    private func fromSearch() async throws -> [Suggestion] {
        var requests = 0
        while spare.count < Self.newPerRound, requests < 4, let genre = liveGenres.first {
            requests += 1
            let offset = offsets[genre, default: 0]
            let page = try await api.searchTracks(genre: genre, offset: offset)
            offsets[genre] = offset + page.rawCount
            let fitting = page.items.filter { track in
                fitsEra(track) && !track.artists.contains { knownArtists.contains($0.lowercased()) }
            }
            let matches = try await unheard(fitting)
            for track in matches {
                excluded.insert(track.id)
                spare.append(Suggestion(track: track, reason: "New in \(genre)"))
            }
            misses[genre] = matches.isEmpty ? misses[genre, default: 0] + 1 : 0
            liveGenres.removeFirst()
            // Spotify's search stops at offset 1000.
            if !page.hasMore || offset + page.rawCount >= 1000 || misses[genre, default: 0] >= Self.missesBeforeGivingUp {
                exhaustedGenres.append(genre)
            } else {
                liveGenres.append(genre)
            }
        }
        let batch = Array(spare.prefix(Self.newPerRound))
        spare.removeFirst(batch.count)
        return batch
    }

    private func fitsEra(_ track: Track) -> Bool {
        guard let usualYear, let year = track.releaseYear else { return true }
        return abs(year - usualYear) <= Self.yearWindow
    }

    /// Drops songs already offered, sorted, or in Liked Songs.
    private func unheard(_ tracks: [Track]) async throws -> [Track] {
        let fresh = Array(LibraryLoader.dedupe(tracks.filter { !excluded.contains($0.id) }).prefix(SpotifyLimits.libraryContains))
        guard !fresh.isEmpty else { return [] }
        let saved = try await api.libraryContains(uris: fresh.map(\.uri))
        return zip(fresh, saved).filter { !$0.1 }.map(\.0)
    }

    /// Three familiar, then two new, until both run out.
    static func mix(_ familiar: [Suggestion], _ new: [Suggestion]) -> [Suggestion] {
        var familiar = familiar[...]
        var new = new[...]
        var result: [Suggestion] = []
        while !familiar.isEmpty || !new.isEmpty {
            result += familiar.prefix(3)
            familiar = familiar.dropFirst(3)
            result += new.prefix(2)
            new = new.dropFirst(2)
        }
        return result
    }
}

/// The genres offered in Discover.
public enum GenreList {
    /// Spotify no longer lists genres, so these are common names its search understands.
    static let common = [
        "pop", "rock", "hip hop", "indie", "electronic", "dance", "r&b", "soul", "funk", "jazz",
        "classical", "metal", "punk", "folk", "country", "blues", "reggae", "latin", "house",
        "techno", "ambient", "k-pop", "indie pop", "indie rock",
    ]

    /// Your top artists' genres (most frequent first), then the common ones.
    public static func options(from artists: [Artist]) -> [String] {
        let counts = artists.flatMap(\.genres).reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let yours = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(12).map(\.key)
        return yours + common.filter { !yours.contains($0) }
    }
}

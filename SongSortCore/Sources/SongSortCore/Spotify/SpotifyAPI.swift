import Foundation

/// The parts of Spotify's Web API that SongSort uses (endpoints as of the Feb 2026 changes).
/// `SpotifyClient` talks to Spotify; `InMemorySpotifyAPI` is a faithful fake for tests and the demo mode.
public protocol SpotifyAPI: Sendable {
    /// GET /me
    func currentUser() async throws -> SpotifyUser
    /// GET /me/tracks (newest first, max 50 per page)
    func savedTracks(offset: Int, limit: Int) async throws -> Page<Track>
    /// GET /me/playlists (max 50 per page)
    func myPlaylists(offset: Int, limit: Int) async throws -> Page<PlaylistSummary>
    /// GET /playlists/{id}/items (max 50 per page). One entry per item, so offsets are playlist positions.
    func playlistItems(playlistID: String, offset: Int, limit: Int) async throws -> Page<PlaylistEntry>
    /// POST /me/playlists
    func createPlaylist(name: String, description: String, isPublic: Bool) async throws -> PlaylistSummary
    /// POST /playlists/{id}/items (max 100). Appends, or inserts at `position`.
    func addToPlaylist(playlistID: String, uris: [String], position: Int?) async throws
    /// DELETE /playlists/{id}/items (max 100; removes every copy of each URI)
    func removeFromPlaylist(playlistID: String, uris: [String]) async throws
    /// PUT /me/library (max 40)
    func saveToLibrary(uris: [String]) async throws
    /// DELETE /me/library (max 40)
    func removeFromLibrary(uris: [String]) async throws
    /// GET /me/library/contains (max 40)
    func libraryContains(uris: [String]) async throws -> [Bool]
    /// GET /me/top/artists
    func topArtists() async throws -> [Artist]
    /// GET /search?type=track&q=genre:"…" (max 10 per page)
    func searchTracks(genre: String, offset: Int) async throws -> Page<Track>
    /// GET /artists/{id}/albums: albums and singles
    func albums(artistID: String) async throws -> [Album]
    /// GET /albums/{id}/tracks
    func albumTracks(_ album: Album) async throws -> [Track]
}

/// One item of a playlist. `track` is nil for local files, episodes and removed songs.
public struct PlaylistEntry: Sendable, Equatable {
    public let uri: String?
    public let track: Track?

    public init(uri: String?, track: Track?) {
        self.uri = uri
        self.track = track
    }
}

extension SpotifyAPI {
    public func addToPlaylist(playlistID: String, uris: [String]) async throws {
        try await addToPlaylist(playlistID: playlistID, uris: uris, position: nil)
    }

    /// Playlists you can sort: yours or collaborative, without SongSort's own Rejected playlists.
    public func sortablePlaylists(userID: String, rejectedIDs: Set<String>) async throws -> [PlaylistSummary] {
        var result: [PlaylistSummary] = []
        var offset = 0
        while true {
            let page = try await myPlaylists(offset: offset, limit: SpotifyLimits.playlistsPage)
            result += page.items.filter {
                ($0.ownerID == userID || $0.isCollaborative)
                    && !rejectedIDs.contains($0.id)
                    && !RejectedPlaylistNaming.isRejectedPlaylistName($0.name)
            }
            guard page.hasMore else { return result }
            offset += page.rawCount
        }
    }
}

public enum SpotifyLimits {
    public static let savedTracksPage = 50
    public static let playlistsPage = 50
    public static let playlistItemsPage = 50
    public static let playlistWrite = 100
    public static let libraryWrite = 40
    public static let libraryContains = 40
    public static let searchPage = 10
    public static let artistAlbumsPage = 10
    public static let albumTracksPage = 50
    public static let topArtists = 50
}

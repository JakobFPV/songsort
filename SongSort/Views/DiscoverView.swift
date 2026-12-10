import SongSortCore
import SwiftUI

/// Pick genres and where kept songs go, then swipe through songs you haven't saved.
struct DiscoverView: View {
    @Environment(AppModel.self) private var app
    @State private var artists: [Artist] = []
    @State private var playlists: [PlaylistSummary] = []
    @State private var isLoading = true
    @State private var error: SpotifyError?
    @State private var sorter: SorterRoute?

    private var selected: [String] { app.env.store.state.discoverGenres }

    var body: some View {
        Form {
            if let error {
                Section {
                    Text("\(error.title). \(error.message)")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    Button("Try again") { Task { await load() } }
                }
            }

            Section {
                Picker("Save kept songs to", selection: targetBinding) {
                    Text("Liked Songs").tag(String?.none)
                    ForEach(playlists) { playlist in
                        Text(playlist.name).tag(String?.some(playlist.id))
                    }
                }
            } footer: {
                Text("Songs you reject are only remembered on this phone, so they aren't suggested again.")
            }

            Section {
                if isLoading {
                    ProgressView("Looking at your top artists…")
                } else {
                    ForEach(options, id: \.self) { genre in
                        Button { toggle(genre) } label: {
                            HStack {
                                Text(genre.capitalized)
                                    .foregroundStyle(Color.primary)
                                Spacer()
                                if selected.contains(genre) {
                                    Image(systemName: "checkmark")
                                        .fontWeight(.semibold)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(selected.contains(genre) ? .isSelected : [])
                    }
                }
            } header: {
                Text("Genres")
            } footer: {
                if !isLoading, !artists.isEmpty { Text(coverage) }
            }
        }
        .navigationTitle("Discover")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Button {
                sorter = SorterRoute(session: app.makeSession(for: .discover))
            } label: {
                Text(selected.isEmpty ? "Pick a genre" : "Start discovering")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 54)
            }
            .buttonStyle(.borderedProminent)
            .disabled(selected.isEmpty)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.bar)
        }
        .task { await load() }
        .fullScreenCover(item: $sorter) { route in
            SorterView(session: route.session, player: app.env.player, sync: app.env.sync, highlights: app.env.highlights)
        }
    }

    /// Anything already picked stays listed, even if it's no longer among your top genres.
    private var options: [String] {
        let list = GenreList.options(from: artists)
        return selected.filter { !list.contains($0) } + list
    }

    private var coverage: String {
        let known = artists.count { !$0.genres.isEmpty }
        if known == 0 {
            return "Spotify lists no genres for your top artists, so Discover searches by genre only."
        }
        return "Spotify lists genres for \(known) of your \(artists.count) top artists."
    }

    private func toggle(_ genre: String) {
        app.env.store.update { state in
            if let index = state.discoverGenres.firstIndex(of: genre) {
                state.discoverGenres.remove(at: index)
            } else {
                state.discoverGenres.append(genre)
            }
        }
    }

    private var targetBinding: Binding<String?> {
        Binding(
            get: { app.env.store.state.discoverPlaylistID },
            set: { id in app.env.store.update { $0.discoverPlaylistID = id } }
        )
    }

    private func load() async {
        error = nil
        defer { isLoading = false }
        do {
            artists = try await app.env.api.topArtists()
            let userID: String
            if let known = app.user?.id {
                userID = known
            } else {
                userID = try await app.env.api.currentUser().id
            }
            playlists = try await app.env.api.sortablePlaylists(
                userID: userID,
                rejectedIDs: Set(app.env.store.state.rejectedPlaylistIDs.values)
            )
            // The chosen playlist was deleted: fall back to Liked Songs.
            if let target = app.env.store.state.discoverPlaylistID, !playlists.contains(where: { $0.id == target }) {
                app.env.store.update { $0.discoverPlaylistID = nil }
            }
        } catch let failure as SpotifyError {
            error = failure
        } catch {
            self.error = .invalidResponse(error.localizedDescription)
        }
    }
}

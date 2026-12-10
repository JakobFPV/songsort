import SongSortCore
import SwiftUI

/// Your own and collaborative playlists; tap one to sort it.
struct PlaylistPickerView: View {
    @Environment(AppModel.self) private var app
    @State private var playlists: [PlaylistSummary]?
    @State private var error: SpotifyError?
    @State private var sorter: SorterRoute?

    var body: some View {
        List {
            if let playlists, !playlists.isEmpty {
                Section {
                    ForEach(playlists) { playlist in
                        Button { open(playlist) } label: { row(playlist) }
                            .buttonStyle(.plain)
                    }
                } footer: {
                    Text("Rejected songs move to a private “Rejected – …” playlist for that playlist. Nothing is deleted.")
                }
            }
        }
        .overlay {
            if let error {
                ContentUnavailableView {
                    Label(error.title, systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error.message)
                } actions: {
                    Button("Try again") { Task { await load() } }
                        .buttonStyle(.borderedProminent)
                }
            } else if playlists == nil {
                ProgressView("Loading playlists…")
            } else if playlists?.isEmpty == true {
                ContentUnavailableView("No playlists to sort", systemImage: "music.note.list", description: Text("Playlists you own or collaborate on show up here."))
            }
        }
        .navigationTitle("Sort a playlist")
        .navigationBarTitleDisplayMode(.inline)
        .task { if playlists == nil { await load() } }
        .refreshable { await load() }
        .fullScreenCover(item: $sorter) { route in
            SorterView(session: route.session, player: app.env.player, sync: app.env.sync, highlights: app.env.highlights)
        }
    }

    private func row(_ playlist: PlaylistSummary) -> some View {
        let ledger = app.env.store.state.ledgers[SortSource.playlist(id: playlist.id, name: playlist.name).key]
        let sorted = ledger?.sortedCount ?? 0
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.name)
                Text(sorted > 0 ? "\(sorted) of \(ledger?.lastKnownTotal ?? playlist.trackCount) sorted" : "\(playlist.trackCount) songs")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the sorter")
    }

    private func open(_ playlist: PlaylistSummary) {
        sorter = SorterRoute(session: app.makeSession(for: .playlist(id: playlist.id, name: playlist.name)))
    }

    private func load() async {
        error = nil
        do {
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
        } catch let failure as SpotifyError {
            error = failure
        } catch {
            self.error = .invalidResponse(error.localizedDescription)
        }
    }
}

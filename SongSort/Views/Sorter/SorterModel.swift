import Foundation
import Observation
import SongSortCore
import SwiftUI

/// Glue between the sort session (queue, decisions, undo) and playback for the sorter screen.
@Observable
final class SorterModel {
    struct FlyingCard: Identifiable {
        let id = UUID()
        let track: Track
        let decision: Decision
        let startOffset: CGSize
    }

    struct Toast: Equatable {
        let id = UUID()
        let text: String
    }

    let session: SortSession
    let player: any MusicPlayer
    let sync: SyncEngine
    let highlights: Highlights

    /// How far the top card is dragged.
    var dragOffset: CGSize = .zero
    /// Cards animating off screen after a decision (the queue has already moved on).
    private(set) var flyingCards: [FlyingCard] = []
    private(set) var toast: Toast?
    /// The card brought back by undo slides in from the side it left.
    private(set) var restoredTrackID: String?
    private(set) var restoredFromEdge: Edge = .leading
    /// Changes on every keep/reject (drives haptics).
    private(set) var decisionCount = 0
    private(set) var undoCount = 0

    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// Waiting for a song's best part to be looked up before playing it.
    @ObservationIgnored private var playTask: Task<Void, Never>?

    init(session: SortSession, player: any MusicPlayer, sync: SyncEngine, highlights: Highlights) {
        self.session = session
        self.player = player
        self.sync = sync
        self.highlights = highlights
    }

    // MARK: - Lifecycle

    func appear() async {
        player.activate()
        if case .idle = session.phase {
            await session.load()
        }
        playCurrent()
    }

    func disappear() {
        playTask?.cancel()
        player.deactivate()
        sync.flushNow()
    }

    func reload() async {
        await session.load()
        playCurrent()
    }

    // MARK: - Decisions

    func decide(_ decision: Decision, from offset: CGSize = .zero) {
        guard let track = session.current else { return }
        let record = decision == .keep ? session.keep() : session.reject()
        guard record != nil else { return }
        flyingCards.append(FlyingCard(track: track, decision: decision, startOffset: offset))
        dragOffset = .zero
        restoredTrackID = nil
        decisionCount += 1
        playCurrent()
    }

    func flyingCardFinished(_ id: UUID) {
        flyingCards.removeAll { $0.id == id }
    }

    func undo() {
        guard let record = session.undo() else { return }
        restoredFromEdge = record.decision == .keep ? .trailing : .leading
        restoredTrackID = record.trackID
        undoCount += 1
        let name = record.track?.name ?? "the song"
        let staysPut = record.decision == .reject && session.source != .discover
        showToast(staysPut ? "Undone: “\(name)” stays in \(session.source.displayName)" : "Undone: “\(name)”")
        playCurrent()
    }

    func startOver() async {
        await session.startOver()
        playCurrent()
    }

    func setOrder(_ order: QueueOrder) {
        session.setOrder(order)
        playCurrent()
    }

    // MARK: - Playback

    func playCurrent() {
        ArtworkCache.shared.prefetch(session.queue.prefix(4).compactMap(\.artworkURL))
        // Look ahead, so the next cards start without waiting.
        for track in session.queue.prefix(4) { highlights.resolve(track) }
        guard let track = session.current else {
            playTask?.cancel()
            player.pause()
            return
        }
        // Don't let the previous song play on under this card while looking up.
        if !highlights.isResolved(track) { player.pause() }
        atBestPart(of: track) { self.player.play(track, from: $0) }
    }

    /// Runs `action` with the position of the song's best part, unless something else is played first.
    private func atBestPart(of track: Track, _ action: @escaping (Int) -> Void) {
        playTask?.cancel()
        if highlights.isResolved(track) {
            action(highlights.startMs(for: track))
            return
        }
        playTask = Task {
            await highlights.resolve(track).value
            guard !Task.isCancelled, session.current?.id == track.id else { return }
            action(highlights.startMs(for: track))
        }
    }

    func startSpotify() {
        let track = session.current
        player.startSpotify(playing: track, from: track.map(highlights.startMs) ?? 0)
    }

    func togglePause() {
        guard let track = session.current else { return }
        if player.state?.trackURI == track.uri {
            player.togglePause()
        } else {
            atBestPart(of: track) { self.player.play(track, from: $0) }
        }
    }

    func playBestPart() {
        guard let track = session.current else { return }
        atBestPart(of: track) { position in
            if self.player.state?.trackURI == track.uri {
                self.player.seek(to: position)
            } else {
                self.player.play(track, from: position)
            }
        }
    }

    func skipAhead(seconds: Int = 15) {
        guard let track = session.current, let state = player.state, state.trackURI == track.uri else { return }
        playTask?.cancel()
        let target = min(state.position(at: Date()) + seconds * 1000, max(0, track.durationMs - 1_000))
        player.seek(to: target)
    }

    func seek(fraction: Double) {
        guard let track = session.current else { return }
        playTask?.cancel()
        let position = Int(Double(track.durationMs) * min(max(fraction, 0), 1))
        if player.state?.trackURI == track.uri {
            player.seek(to: position)
        } else {
            player.play(track, from: position)
        }
    }

    // MARK: - Toast

    func showToast(_ text: String) {
        toast = Toast(text: text)
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            toast = nil
        }
    }
}

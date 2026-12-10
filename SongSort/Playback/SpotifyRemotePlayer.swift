import Foundation
import Observation
import SongSortCore
import SpotifyiOS
import UIKit

/// Plays songs in the Spotify app on this iPhone through the iOS SDK's App Remote (Premium: on-demand).
///
/// App Remote has no "play from position", so a card's song is played and then sought to its best part.
/// The seek is only sent once Spotify reports the new song (a seek sent earlier can land on the previous
/// song or get lost), and Spotify's player state is checked until the song is confirmed at the target.
/// The progress bar shows the target while that happens, then always what Spotify reports.
@Observable
final class SpotifyRemotePlayer: MusicPlayer {
    private(set) var connection: PlayerConnection = .idle
    private(set) var state: PlaybackState?
    private(set) var problem: String?

    @ObservationIgnored private let appRemote: SPTAppRemote
    @ObservationIgnored private let callbacks = RemoteCallbacks()
    @ObservationIgnored private let accessToken: () async throws -> String
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var wanted: (track: Track, positionMs: Int)?
    @ObservationIgnored private var playGeneration = 0
    @ObservationIgnored private var lastPlayRequest = Date.distantPast
    /// Where the current song has to be; cleared once Spotify reports it there.
    @ObservationIgnored private var startTarget: PlaybackStartTarget?
    @ObservationIgnored private var startCheck: Task<Void, Never>?
    @ObservationIgnored private var stateRefresh: Task<Void, Never>?
    /// The latest player state Spotify actually reported.
    @ObservationIgnored private var confirmed: RemoteSnapshot?
    @ObservationIgnored private var userPaused = false
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var awaitingSpotifyCallback = false

    init(configuration: AuthConfiguration, accessToken: @escaping () async throws -> String) {
        let redirect = URL(string: configuration.redirectURI) ?? URL(string: AuthConfiguration.defaultRedirectURI)!
        let sdkConfiguration = SPTConfiguration(clientID: configuration.clientID, redirectURL: redirect)
        appRemote = SPTAppRemote(configuration: sdkConfiguration, logLevel: .error)
        self.accessToken = accessToken
        appRemote.delegate = callbacks
        callbacks.onConnect = { [weak self] in self?.didConnect() }
        callbacks.onConnectionFailure = { [weak self] message in self?.didFailToConnect(message) }
        callbacks.onDisconnect = { [weak self] message in self?.didDisconnect(message) }
        callbacks.onPlayerState = { [weak self] snapshot in self?.apply(snapshot) }
    }

    private var isSpotifyInstalled: Bool {
        UIApplication.shared.canOpenURL(URL(string: "spotify:")!)
    }

    // MARK: - Connection

    func activate() {
        isActive = true
        guard isSpotifyInstalled else {
            connection = .notInstalled
            return
        }
        if appRemote.isConnected {
            connection = .connected
            startStateRefresh()
        } else {
            connect()
        }
    }

    func deactivate() {
        isActive = false
        pause()
        wanted = nil
        problem = nil
        clearStartTarget()
        watchdog?.cancel()
        stateRefresh?.cancel()
    }

    private func connect() {
        guard connection != .connecting, !appRemote.isConnected else { return }
        connection = .connecting
        Task {
            do {
                appRemote.connectionParameters.accessToken = try await accessToken()
            } catch SpotifyError.loginRequired {
                connection = .failed("Log in to Spotify again to play songs.")
                return
            } catch {
                // Offline: try with the token we already have.
            }
            appRemote.connect()
        }
    }

    func startSpotify(playing track: Track?, from positionMs: Int) {
        guard isSpotifyInstalled else {
            connection = .notInstalled
            return
        }
        if let track { wanted = (track, positionMs) }
        connection = .connecting
        awaitingSpotifyCallback = true
        appRemote.authorizeAndPlayURI(track?.uri ?? "", asRadio: false, additionalScopes: nil) { @Sendable [weak self] success in
            guard !success else { return }
            Task { @MainActor in
                self?.awaitingSpotifyCallback = false
                self?.connection = .notInstalled
            }
        }
    }

    func handle(url: URL) -> Bool {
        guard let parameters = appRemote.authorizationParameters(from: url) else { return false }
        awaitingSpotifyCallback = false
        if let token = parameters[SPTAppRemoteAccessTokenKey] {
            appRemote.connectionParameters.accessToken = token
            connection = .connecting
            appRemote.connect()
        } else if let message = parameters[SPTAppRemoteErrorDescriptionKey] {
            connection = .failed("Spotify didn't connect: \(message)")
        } else {
            connection = .needsStart
        }
        return true
    }

    func appDidBecomeActive() {
        guard isActive, isSpotifyInstalled, !appRemote.isConnected else { return }
        if awaitingSpotifyCallback {
            // Normally the redirect from Spotify connects us; fall back if it never comes.
            Task {
                try? await Task.sleep(for: .seconds(2))
                guard awaitingSpotifyCallback, !appRemote.isConnected else { return }
                awaitingSpotifyCallback = false
                connection = .idle
                connect()
            }
        } else {
            connection = .idle
            connect()
        }
    }

    func appDidEnterBackground() {
        // Spotify recommends dropping the connection while in the background; music keeps playing.
        stateRefresh?.cancel()
        if appRemote.isConnected {
            appRemote.disconnect()
        }
    }

    private func didConnect() {
        connection = .connected
        appRemote.playerAPI?.delegate = callbacks
        appRemote.playerAPI?.subscribe(toPlayerState: { @Sendable _, _ in })
        startStateRefresh()
        if isActive, let wanted {
            play(wanted.track, from: wanted.positionMs)
        }
    }

    private func didFailToConnect(_ message: String?) {
        guard !appRemote.isConnected else { return }
        connection = isSpotifyInstalled ? .needsStart : .notInstalled
    }

    private func didDisconnect(_ message: String?) {
        stateRefresh?.cancel()
        clearStartTarget()
        // A nil message means we disconnected on purpose (app went to the background).
        connection = message == nil ? .idle : (isActive ? .needsStart : .idle)
    }

    // MARK: - Playback

    func play(_ track: Track, from positionMs: Int) {
        wanted = (track, positionMs)
        problem = nil
        userPaused = false
        guard isActive else { return }
        guard appRemote.isConnected, let player = appRemote.playerAPI else {
            if connection == .idle { connect() }
            return
        }
        playGeneration += 1
        let generation = playGeneration
        let now = Date()
        lastPlayRequest = now
        beginStartTarget(PlaybackStartTarget(uri: track.uri, positionMs: positionMs, requestedAt: now), isPaused: false)
        player.play(track.uri, callback: { @Sendable [weak self] _, error in
            let message = error?.localizedDescription
            Task { @MainActor in self?.didRequestPlay(generation: generation, error: message) }
        })
        startWatchdog(trackURI: track.uri, generation: generation)
    }

    private func didRequestPlay(generation: Int, error: String?) {
        guard generation == playGeneration else { return }
        if let error {
            clearStartTarget()
            problem = "Spotify couldn't play this song (\(error))."
            return
        }
        // Don't seek blindly: ask what Spotify is playing now; the seek follows once it reports the new song.
        requestPlayerState()
    }

    func pause() {
        guard appRemote.isConnected, let state, !state.isPaused else { return }
        appRemote.playerAPI?.pause(nil)
        self.state = PlaybackState(trackURI: state.trackURI, durationMs: state.durationMs, positionMs: state.position(at: Date()), isPaused: true, updatedAt: Date())
    }

    func togglePause() {
        guard appRemote.isConnected, let player = appRemote.playerAPI, let wanted else {
            if connection == .idle { connect() }
            return
        }
        if startTarget == nil, confirmed?.uri != wanted.track.uri {
            // Spotify is playing something else (e.g. the song ended): start the card's song again.
            play(wanted.track, from: wanted.positionMs)
            return
        }
        guard let state else { return }
        let now = Date()
        if state.isPaused {
            player.resume(nil)
            userPaused = false
            problem = nil
        } else {
            player.pause(nil)
            userPaused = true
        }
        self.state = PlaybackState(trackURI: state.trackURI, durationMs: state.durationMs, positionMs: state.position(at: now), isPaused: !state.isPaused, updatedAt: now)
        refreshSoon()
    }

    func seek(to positionMs: Int) {
        guard let wanted else { return }
        guard appRemote.isConnected, appRemote.playerAPI != nil else { return }
        guard confirmed?.uri == wanted.track.uri else {
            // The card's song isn't loaded in Spotify (yet): start it at the chosen position instead.
            play(wanted.track, from: positionMs)
            return
        }
        self.wanted = (wanted.track, positionMs)
        beginStartTarget(PlaybackStartTarget(uri: wanted.track.uri, positionMs: positionMs, requestedAt: Date()), isPaused: state?.isPaused ?? false)
        seekToStartTarget()
    }

    // MARK: - Reaching the start position

    /// Shows the target position until Spotify confirms it, and keeps checking Spotify meanwhile.
    private func beginStartTarget(_ target: PlaybackStartTarget, isPaused: Bool) {
        startTarget = target
        state = PlaybackState(
            trackURI: target.uri,
            durationMs: wanted?.track.durationMs ?? state?.durationMs ?? 0,
            positionMs: target.positionMs,
            isPaused: isPaused,
            updatedAt: target.requestedAt
        )
        let id = target.id
        startCheck?.cancel()
        startCheck = Task { [weak self] in
            // Spotify reports changes as they happen; these checks catch a report that never comes.
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled, self.startTarget?.id == id else { return }
                self.requestPlayerState()
            }
            // About five seconds without confirmation: stop correcting and show what Spotify reports.
            guard let self, self.startTarget?.id == id else { return }
            self.startTarget = nil
            if let confirmed = self.confirmed {
                self.state = self.playbackState(from: confirmed)
            }
        }
    }

    private func seekToStartTarget() {
        guard var target = startTarget else { return }
        target.recordSeek(at: Date())
        startTarget = target
        appRemote.playerAPI?.seek(toPosition: target.positionMs, callback: nil)
    }

    private func clearStartTarget() {
        startTarget = nil
        startCheck?.cancel()
    }

    private func requestPlayerState() {
        guard appRemote.isConnected else { return }
        appRemote.playerAPI?.getPlayerState { @Sendable [weak self] result, _ in
            guard let playerState = result as? any SPTAppRemotePlayerState else { return }
            let snapshot = RemoteSnapshot(playerState)
            Task { @MainActor in self?.apply(snapshot) }
        }
    }

    private func refreshSoon() {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            self?.requestPlayerState()
        }
    }

    /// While sorting, re-reads Spotify's position every few seconds so the bar can't drift.
    private func startStateRefresh() {
        stateRefresh?.cancel()
        stateRefresh = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                if self.isActive { self.requestPlayerState() }
            }
        }
    }

    private func apply(_ snapshot: RemoteSnapshot) {
        let now = Date()
        confirmed = snapshot

        if let target = startTarget {
            switch target.verdict(reportedURI: snapshot.uri, reportedPositionMs: snapshot.positionMs, at: now) {
            case .onTarget, .giveUp:
                clearStartTarget()
                state = playbackState(from: snapshot)
            case .needsSeek:
                seekToStartTarget()
            case .waitForSeek, .otherTrack:
                break
            }
        } else {
            state = playbackState(from: snapshot)
        }

        guard isActive, let wanted else { return }
        if snapshot.uri == wanted.track.uri {
            if !snapshot.isPaused { problem = nil }
        } else if !snapshot.isPaused, startTarget == nil, now.timeIntervalSince(lastPlayRequest) > 3 {
            // The song ended and Spotify moved on to something else: stop instead of playing a stranger.
            appRemote.playerAPI?.pause(nil)
            problem = "The song ended. Tap ↺ to hear it again."
        }
    }

    private func playbackState(from snapshot: RemoteSnapshot) -> PlaybackState {
        PlaybackState(
            trackURI: snapshot.uri,
            durationMs: snapshot.durationMs,
            positionMs: snapshot.positionMs,
            isPaused: snapshot.isPaused,
            updatedAt: snapshot.receivedAt
        )
    }

    private func startWatchdog(trackURI: String, generation: Int) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, generation == self.playGeneration, !self.userPaused else { return }
            if self.confirmed?.uri != trackURI || self.confirmed?.isPaused == true {
                self.problem = "Spotify didn't start this song. Tap ▶ to try again."
            }
        }
    }
}

/// Values copied out of SPTAppRemotePlayerState so they can cross to the main actor.
nonisolated struct RemoteSnapshot: Sendable {
    let uri: String
    let durationMs: Int
    let positionMs: Int
    let isPaused: Bool
    let receivedAt: Date

    init(_ playerState: any SPTAppRemotePlayerState) {
        uri = playerState.track.uri
        durationMs = Int(playerState.track.duration)
        positionMs = playerState.playbackPosition
        isPaused = playerState.isPaused
        receivedAt = Date()
    }
}

/// Receives the SDK's delegate calls (on any thread) and forwards them to the main actor.
final class RemoteCallbacks: NSObject, SPTAppRemoteDelegate, SPTAppRemotePlayerStateDelegate {
    var onConnect: (() -> Void)?
    var onConnectionFailure: ((String?) -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onPlayerState: ((RemoteSnapshot) -> Void)?

    nonisolated func appRemoteDidEstablishConnection(_ appRemote: SPTAppRemote) {
        Task { @MainActor in self.onConnect?() }
    }

    nonisolated func appRemote(_ appRemote: SPTAppRemote, didFailConnectionAttemptWithError error: (any Error)?) {
        let message = error?.localizedDescription ?? "Couldn't connect to Spotify."
        Task { @MainActor in self.onConnectionFailure?(message) }
    }

    nonisolated func appRemote(_ appRemote: SPTAppRemote, didDisconnectWithError error: (any Error)?) {
        let message = error?.localizedDescription
        Task { @MainActor in self.onDisconnect?(message) }
    }

    nonisolated func playerStateDidChange(_ playerState: any SPTAppRemotePlayerState) {
        let snapshot = RemoteSnapshot(playerState)
        Task { @MainActor in self.onPlayerState?(snapshot) }
    }
}

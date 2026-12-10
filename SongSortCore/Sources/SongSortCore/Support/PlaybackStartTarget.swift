import Foundation

/// Makes sure a song really plays from where we asked.
///
/// Spotify's App Remote has no "play from position": the app plays the song, then seeks. A seek sent
/// before Spotify has loaded the new song can land on the previous song or get lost, so the player
/// only seeks once Spotify reports the new song, and keeps checking until Spotify reports it at the
/// target (re-seeking a few times if needed).
public struct PlaybackStartTarget: Sendable, Equatable, Identifiable {
    public enum Verdict: Equatable, Sendable {
        /// Spotify is still reporting a different song.
        case otherTrack
        /// At the target, or just past it by the time that has passed since.
        case onTarget
        /// Not at the target and no seek is in flight: seek (again).
        case needsSeek
        /// A seek was just sent; give it a moment before judging.
        case waitForSeek
        /// Tried enough times: stop correcting and show what Spotify reports.
        case giveUp
    }

    /// How far before the target still counts as "there" (Spotify reports positions coarsely).
    public static let toleranceMs = 2_500
    public static let maxSeekAttempts = 4
    /// How long a seek usually takes to show up in Spotify's reports.
    public static let seekSettleTime: TimeInterval = 0.45

    public let id: UUID
    public let uri: String
    public let positionMs: Int
    public let requestedAt: Date
    public private(set) var seekAttempts = 0
    public private(set) var lastSeekAt: Date?

    public init(uri: String, positionMs: Int, requestedAt: Date, id: UUID = UUID()) {
        self.id = id
        self.uri = uri
        self.positionMs = positionMs
        self.requestedAt = requestedAt
    }

    public mutating func recordSeek(at date: Date) {
        seekAttempts += 1
        lastSeekAt = date
    }

    /// Judges a position Spotify reported.
    public func verdict(reportedURI: String, reportedPositionMs: Int, at now: Date) -> Verdict {
        guard reportedURI == uri else { return .otherTrack }
        let elapsedMs = Int(max(0, now.timeIntervalSince(requestedAt)) * 1000)
        // Since the request, the song may have played on past the target, but never more than the time
        // that has passed.
        let earliest = positionMs - Self.toleranceMs
        let latest = positionMs + elapsedMs + Self.toleranceMs
        if reportedPositionMs >= earliest, reportedPositionMs <= latest {
            return .onTarget
        }
        if let lastSeekAt, now.timeIntervalSince(lastSeekAt) < Self.seekSettleTime {
            return .waitForSeek
        }
        if seekAttempts >= Self.maxSeekAttempts {
            return .giveUp
        }
        return .needsSeek
    }
}

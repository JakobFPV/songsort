import Foundation
import Observation

/// Knows where a song's best part starts. The app has none built in and uses an estimate.
public protocol HighlightSource: Sendable {
    /// nil: doesn't know this song. Throws: couldn't find out right now, so ask again later.
    func highlightMs(for track: Track) async throws -> Int?
}

/// Where each song starts playing: its best part according to `source`, or the estimate.
@MainActor
@Observable
public final class Highlights {
    private var found: [String: Int] = [:]
    @ObservationIgnored private var lookups: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let source: (any HighlightSource)?

    public init(source: (any HighlightSource)? = nil) {
        self.source = source
    }

    public func startMs(for track: Track) -> Int {
        found[track.id] ?? track.estimatedHighlightMs
    }

    public func isResolved(_ track: Track) -> Bool {
        source == nil || found[track.id] != nil
    }

    /// Looks the song up once. Await the task before reading `startMs`.
    @discardableResult
    public func resolve(_ track: Track) -> Task<Void, Never> {
        if let lookup = lookups[track.id] { return lookup }
        let lookup = Task {
            guard let source else { return }
            do {
                found[track.id] = try await source.highlightMs(for: track) ?? track.estimatedHighlightMs
            } catch {
                lookups[track.id] = nil
            }
        }
        lookups[track.id] = lookup
        return lookup
    }
}

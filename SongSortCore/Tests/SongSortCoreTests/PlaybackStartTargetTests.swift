import Foundation
import Testing
@testable import SongSortCore

@Suite("Starting a song at the right position")
struct PlaybackStartTargetTests {
    let start = Date(timeIntervalSince1970: 1_000)
    let uri = "spotify:track:new"

    func target() -> PlaybackStartTarget {
        PlaybackStartTarget(uri: uri, positionMs: 100_000, requestedAt: start)
    }

    @Test func ignoresReportsAboutThePreviousSong() {
        #expect(target().verdict(reportedURI: "spotify:track:old", reportedPositionMs: 100_000, at: start) == .otherTrack)
    }

    @Test func songThatStartedFromTheBeginningNeedsASeek() {
        #expect(target().verdict(reportedURI: uri, reportedPositionMs: 300, at: start.addingTimeInterval(0.2)) == .needsSeek)
    }

    @Test func positionNearTheTargetIsOnTarget() {
        #expect(target().verdict(reportedURI: uri, reportedPositionMs: 98_500, at: start.addingTimeInterval(0.3)) == .onTarget)
        #expect(target().verdict(reportedURI: uri, reportedPositionMs: 101_000, at: start.addingTimeInterval(0.3)) == .onTarget)
    }

    @Test func playingOnPastTheTargetIsStillOnTarget() {
        // Four seconds after the request the song has moved on by about four seconds.
        #expect(target().verdict(reportedURI: uri, reportedPositionMs: 104_000, at: start.addingTimeInterval(4)) == .onTarget)
    }

    @Test func farPastTheTargetNeedsASeek() {
        #expect(target().verdict(reportedURI: uri, reportedPositionMs: 180_000, at: start.addingTimeInterval(1)) == .needsSeek)
    }

    @Test func waitsWhileASeekIsInFlight() {
        var target = target()
        target.recordSeek(at: start.addingTimeInterval(0.2))
        #expect(target.verdict(reportedURI: uri, reportedPositionMs: 400, at: start.addingTimeInterval(0.4)) == .waitForSeek)
        // The seek got lost: try again.
        #expect(target.verdict(reportedURI: uri, reportedPositionMs: 900, at: start.addingTimeInterval(0.8)) == .needsSeek)
    }

    @Test func givesUpAfterRepeatedLostSeeks() {
        var target = target()
        for attempt in 0..<PlaybackStartTarget.maxSeekAttempts {
            target.recordSeek(at: start.addingTimeInterval(Double(attempt)))
        }
        #expect(target.seekAttempts == PlaybackStartTarget.maxSeekAttempts)
        #expect(target.verdict(reportedURI: uri, reportedPositionMs: 500, at: start.addingTimeInterval(10)) == .giveUp)
    }

    @Test func targetNearTheStartAcceptsZero() {
        let early = PlaybackStartTarget(uri: uri, positionMs: 1_000, requestedAt: start)
        #expect(early.verdict(reportedURI: uri, reportedPositionMs: 0, at: start) == .onTarget)
    }
}

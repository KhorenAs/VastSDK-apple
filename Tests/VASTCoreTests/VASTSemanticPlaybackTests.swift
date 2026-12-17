import XCTest
import VASTCore

final class VASTSemanticPlaybackTests: XCTestCase {
    private func makeEngine(trackers: Int = 0) -> VASTTrackingEngine {
        let urls = (0..<trackers).map { URL(string: "https://example.test/\($0)")! }
        let events: [VASTAd.TrackingEvent] = [.loaded, .start, .firstQuartile, .midpoint,
                                             .thirdQuartile, .complete, .pause, .resume, .skip]
        let ad = VASTAd(id: "x", linear: .init(
            duration: 20, trackingEvents: Dictionary(uniqueKeysWithValues: events.map { ($0, urls) })
        ), impressions: urls, errors: urls)
        return VASTTrackingEngine(ad: ad)
    }

    private func tick(_ time: Double, frame: Bool = true, buffering: Bool = false,
                      volume: Float = 1, muted: Bool = false) -> VASTTick {
        .init(adTime: time, duration: 20, rate: 1, wallClock: time, isMuted: muted,
              hasRenderedFrame: frame, isBuffering: buffering, volume: volume)
    }

    func testSameMilestonesWithZeroOrThreeTrackers() {
        for count in [0, 3] {
            var engine = makeEngine(trackers: count)
            var urls = engine.creativeDidLoad()
            var events = engine.playbackEvents
            for second in [0.0, 5, 10, 15, 19.4, 20, 20] {
                urls += engine.advance(to: tick(second))
                events += engine.playbackEvents
            }
            XCTAssertEqual(events, [.loaded, .impression, .start(duration: 20, volume: 1),
                                    .firstQuartile, .midpoint, .thirdQuartile, .complete])
            XCTAssertEqual(urls.count, count * events.count)
        }
    }

    func testNoImpressionForPositiveRateWithoutPresentation() {
        var engine = makeEngine(trackers: 1)
        XCTAssertTrue(engine.advance(to: .init(adTime: 0, duration: 20, rate: 1, wallClock: 0)).isEmpty)
        XCTAssertTrue(engine.advance(to: tick(0.1, frame: false)).isEmpty)
        XCTAssertTrue(engine.advance(to: tick(0.2, buffering: true)).isEmpty)
        XCTAssertTrue(engine.playbackEvents.isEmpty)
        _ = engine.advance(to: tick(0.3, volume: 2))
        XCTAssertEqual(engine.playbackEvents, [.impression, .start(duration: 20, volume: 1)])
    }

    func testBufferTransitionsVolumeAndPauseAreIndependent() {
        var engine = makeEngine()
        _ = engine.advance(to: tick(0, muted: true))
        XCTAssertEqual(engine.playbackEvents.last, .start(duration: 20, volume: 0))
        _ = engine.advance(to: tick(1, buffering: true, volume: -1))
        XCTAssertEqual(engine.playbackEvents, [.bufferStart])
        engine.bufferingChanged(true)
        XCTAssertTrue(engine.playbackEvents.isEmpty)
        _ = engine.advance(to: tick(2, volume: 0.25))
        XCTAssertEqual(engine.playbackEvents, [.bufferFinish, .volumeChange(0.25)])
        _ = engine.report(.pause)
        XCTAssertEqual(engine.playbackEvents, [.pause])
        _ = engine.report(.resume)
        XCTAssertEqual(engine.playbackEvents, [.resume])
        engine.volumeChanged(.nan)
        XCTAssertTrue(engine.playbackEvents.isEmpty)
    }

    func testSkipAtNinetySevenPercentAndErrorWithoutURLs() {
        var engine = makeEngine()
        _ = engine.advance(to: tick(0))
        _ = engine.advance(to: tick(19.4))
        XCTAssertFalse(engine.isFinished)
        _ = engine.userDidSkip()
        XCTAssertEqual(engine.playbackEvents, [.skip])
        XCTAssertFalse(engine.didComplete)
        _ = engine.playbackDidReachEnd()
        XCTAssertTrue(engine.playbackEvents.isEmpty)
        var failed = makeEngine()
        XCTAssertTrue(failed.fail(.mediaFileDisplayProblem).isEmpty)
        XCTAssertEqual(failed.playbackEvents, [.error(.mediaFileDisplayProblem)])
    }

    func testFinalSeekCannotTurnNinetySevenPercentIntoCompletion() {
        var engine = makeEngine()
        _ = engine.advance(to: tick(0))
        _ = engine.advance(to: tick(19.4))
        _ = engine.advance(to: .init(adTime: 20, duration: 20, rate: 1,
                                     wallClock: 19.41, hasRenderedFrame: true))
        XCTAssertFalse(engine.didComplete)
        _ = engine.playbackDidReachEnd()
        XCTAssertFalse(engine.didComplete)
        XCTAssertFalse(engine.playbackEvents.contains(.complete))
    }

    func testEndSignalBridgesOnlyTheLastPeriodicSample() {
        var engine = makeEngine()
        _ = engine.advance(to: tick(0))
        _ = engine.advance(to: tick(19.9))
        XCTAssertFalse(engine.didComplete)
        _ = engine.playbackDidReachEnd()
        XCTAssertEqual(engine.playbackEvents, [.complete])
        XCTAssertTrue(engine.didComplete)
    }
}

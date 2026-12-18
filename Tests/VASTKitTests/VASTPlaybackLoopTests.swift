//
//  VASTPlaybackLoopTests.swift
//  VASTKitTests
//

import XCTest
import AVFoundation
@testable import VASTCore
@testable import VASTKit

/// The loop inside `playOne` — the thing that decides which beacons a real
/// session sends — had no test of its own. Every other suite either drives the
/// engine directly, with no session around it, or stops at the media stage
/// because the creative URL is unreachable.
///
/// These run the whole session: parse, select, load a creative that really
/// decodes, then drive the tick loop from a scripted clock rather than from a
/// player's timing. Nothing here waits on real time.
@MainActor
final class VASTPlaybackLoopTests: XCTestCase {

    private var creative: URL!

    // No `super` calls: this case is `@MainActor`, and awaiting
    // `XCTestCase.setUp()` from it sends a non-Sendable `self` across isolation.
    // Under a stricter toolchain than the one this was written on that is an
    // error, not a warning — which is how CI caught it and a local `swift test`
    // did not. `XCTestCase`'s own implementations do nothing worth calling.
    override func setUp() async throws {
        creative = try Self.playableFile()
    }

    override func tearDown() async throws {
        if let creative { try? FileManager.default.removeItem(at: creative) }
        creative = nil
    }

    // MARK: - The full sequence

    /// Impression, `creativeView`, `start`, three quartiles and `complete`, from
    /// one pass at 1×. Also the proof that `configuration.clock` is honoured at
    /// all: with the player's own clock this ad would need twenty real seconds.
    func testAScriptedBreakFiresEveryBeaconTheAdAskedForAndCompletes() async throws {
        let transport = RecordingTransport()
        let clock = ScriptedClock(script: [
            Self.tick(at: 0, wall: 0),
            Self.tick(at: 5, wall: 5),
            Self.tick(at: 10, wall: 10),
            Self.tick(at: 15, wall: 15),
            Self.tick(at: 20, wall: 20),
        ])
        let session = makeSession(clock: clock, transport: transport)

        try await session.load(tag: Self.tag)
        let outcome = await session.play()

        XCTAssertEqual(outcome, .completed)
        XCTAssertTrue(
            clock.didProduceTicks,
            "configuration.clock was ignored — the built-in player clock ran instead"
        )

        let fired = await recorded(from: transport, atLeast: 7).map(Self.label)
        // Membership, not order: each batch goes out on its own detached task, so
        // arrival order across ticks is deliberately not guaranteed by the SDK.
        XCTAssertEqual(Set(fired), [
            "impression", "creativeView", "start",
            "firstQuartile", "midpoint", "thirdQuartile", "complete",
        ])
        XCTAssertEqual(
            fired.filter { $0 == "impression" }.count, 1,
            "an impression is owed once per ad, whatever the tick rate"
        )
    }

    /// §3.14.1 gives the quartiles to continuous playback. A jump the elapsed
    /// wall clock cannot account for is a seek, and a seek earns nothing — which
    /// the engine enforces, and this checks still holds with a session, a real
    /// creative and the real loop around it.
    func testAForwardSeekDoesNotEarnTheQuartilesItSkipped() async throws {
        let transport = RecordingTransport()
        let clock = ScriptedClock(script: [
            Self.tick(at: 0, wall: 0),
            Self.tick(at: 1, wall: 1),
            // One second later the playhead is at 16s. Only a seek does that.
            Self.tick(at: 16, wall: 2),
            Self.tick(at: 17, wall: 3),
        ])
        let session = makeSession(clock: clock, transport: transport)

        try await session.load(tag: Self.tag)
        let outcome = await session.play()

        let fired = await recorded(from: transport, atLeast: 3).map(Self.label)
        XCTAssertTrue(fired.contains("impression"))
        XCTAssertTrue(fired.contains("start"))
        for skipped in ["firstQuartile", "midpoint", "thirdQuartile", "complete"] {
            XCTAssertFalse(fired.contains(skipped), "\(skipped) was earned by seeking")
        }
        XCTAssertEqual(outcome, .failed(.mediaFileTimeout), "an unwatched creative is not a completion")
    }

    // MARK: - Giving the content back

    /// The break borrows the host's player and has to give it back where it found
    /// it. What a viewer notices when that goes wrong is the show restarting from
    /// the beginning after every ad — or never coming back at all — so both are
    /// checked rather than assumed.
    ///
    /// Measured, not assumed, about its own reach: removing the
    /// `replaceCurrentItem` from `restore()` fails this test, while removing the
    /// `seek` does not. The position survives on its own, because the same
    /// `AVPlayerItem` instance goes back and an item carries its own playhead.
    /// So what this pins is the contract — same item, same position, still
    /// playing — and the seek is what keeps that contract true the day the item
    /// is rebuilt from its URL instead of retained.
    func testContentResumesFromWhereTheAdInterruptedIt() async throws {
        let content = try Self.playableFile(seconds: 30)
        defer { try? FileManager.default.removeItem(at: content) }

        let player = AVPlayer(url: content)
        let show = try XCTUnwrap(player.currentItem)
        try await Self.waitUntilReady(show)

        // Four seconds into the show, and playing — both halves matter, because
        // the controller restores the item, the position *and* whether it was
        // running.
        await Self.seek(player, to: 4)
        player.play()
        let interrupted = player.currentTime().seconds
        XCTAssertGreaterThan(interrupted, 3.5, "the show has to actually be somewhere")

        let session = makeSession(
            player: player,
            clock: ScriptedClock(script: Self.wholeCreative),
            transport: RecordingTransport(),
            restoresPlayerItem: true
        )

        try await session.load(tag: Self.tag)
        let outcome = await session.play()
        XCTAssertEqual(outcome, .completed, "the break has to finish for the restore to be the thing under test")

        // `restore()` seeks, and a seek finishes on its own turn rather than by
        // the time `play()` returns.
        let cameBack = await Self.waitUntil { player.currentItem === show }
        XCTAssertTrue(cameBack, "the show never came back — the player is still on the creative")

        let resumed = player.currentTime().seconds
        XCTAssertGreaterThan(resumed, 3.0, "the show restarted instead of resuming")
        // Generous on purpose: the creative takes real time to become playable,
        // and the show is still running during it, so the snapshot is taken a
        // fraction later than this test could measure.
        XCTAssertEqual(resumed, interrupted, accuracy: 2.0, "the show did not resume where it stopped")

        let playing = await Self.waitUntil { player.rate > 0 }
        XCTAssertTrue(playing, "the show was playing when the ad took over, and is not now")
    }

    // MARK: - Pause

    /// The regression this suite exists for.
    ///
    /// `resumeIfNeeded()` runs on every tick, so before `pause()` existed a host
    /// pause was undone inside one tick and the viewer could not pause an ad at
    /// all. The paused stretch here also spans eighteen scripted seconds — well
    /// past `stallTimeout` — because the second half of the same bug was the
    /// watchdog writing a paused ad off as unplayable.
    func testAHostPauseHoldsAndIsReported() async throws {
        let transport = RecordingTransport()
        let player = AVPlayer()

        // The clock is built before the session it drives, so the session — and
        // what the closure sees — travel through this. `beforeTick` runs on the
        // main actor after the session has finished acting on every earlier tick,
        // because the stream produces on demand; that is what makes the
        // interleaving deterministic rather than hopeful.
        let probe = PauseProbe()
        let clock = ScriptedClock(script: [
            Self.tick(at: 0, wall: 0),
            Self.tick(at: 2, wall: 2),
            // Paused: the playhead stands still while the wall clock runs on.
            Self.tick(at: 2, wall: 3, rate: 0),
            Self.tick(at: 2, wall: 12, rate: 0),
            Self.tick(at: 2, wall: 20, rate: 0),
            // Resumed, and the rest of the creative plays out.
            Self.tick(at: 3, wall: 21),
            Self.tick(at: 10, wall: 28),
            Self.tick(at: 20, wall: 38),
        ]) { index in
            guard let session = probe.session else { return }
            switch index {
            case 2:
                session.pause()
                probe.stateWhilePaused = session.state
            case 3:
                // Read one tick later, not at the moment of pausing: the watchdog
                // runs while a tick is being handled, so the resume it used to
                // issue only shows up once the session has processed tick 2.
                probe.rateWhilePaused = player.rate
            case 5:
                session.resume()
                probe.rateAfterResume = player.rate
            default:
                break
            }
        }

        let session = makeSession(player: player, clock: clock, transport: transport)
        probe.session = session

        try await session.load(tag: Self.tag)
        let outcome = await session.play()

        XCTAssertEqual(
            probe.rateWhilePaused, 0,
            "the resume watchdog handed playback back a tick after the host paused"
        )
        XCTAssertEqual(probe.stateWhilePaused, .paused)
        XCTAssertEqual(probe.rateAfterResume, 1, "resume() did not hand playback back")

        let fired = await recorded(from: transport, atLeast: 9).map(Self.label)
        XCTAssertTrue(fired.contains("pause"), "the ad server was not told about the pause")
        XCTAssertTrue(fired.contains("resume"))
        XCTAssertFalse(
            fired.contains("error402"),
            "eighteen paused seconds were mistaken for a dead stream"
        )
        XCTAssertEqual(outcome, .completed, "the break did not survive being paused")
    }

    /// Nothing is owed to anyone for a pause with no ad on screen, so it is a
    /// no-op rather than an error — unlike `skip()`, which §2.3 makes a promise
    /// about and which therefore throws.
    func testPauseAndResumeDoNothingWithNoAdOnScreen() {
        let session = VASTAdSession(player: AVPlayer())

        session.pause()
        XCTAssertEqual(session.state, .idle)

        session.resume()
        XCTAssertEqual(session.state, .idle)
    }

    /// A system pause is not the host's to lift: it clears itself when the app
    /// comes back, and `resume()` must not claim otherwise.
    func testResumeDoesNotOverrideAPauseTheSystemImposed() {
        let session = VASTAdSession(player: AVPlayer())
        session.state = .playing

        session.resume()
        XCTAssertEqual(session.state, .playing, "resume() moved a state it does not own")
    }
}

// MARK: - Session under test

private extension VASTPlaybackLoopTests {

    static let tag = URL(string: "https://ads.test/tag")!

    /// A 20s non-skippable ad with the full tracking set, pointing at a creative
    /// that really exists.
    func response() -> String {
        """
        <VAST version="4.3"><Ad id="a"><InLine>
          <AdSystem>test</AdSystem>
          <Error><![CDATA[https://ads.test/error?code=[ERRORCODE]]]></Error>
          <Impression><![CDATA[https://ads.test/impression]]></Impression>
          <Creatives><Creative><Linear>
            <Duration>00:00:20</Duration>
            <TrackingEvents>
              <Tracking event="creativeView"><![CDATA[https://ads.test/creativeView]]></Tracking>
              <Tracking event="start"><![CDATA[https://ads.test/start]]></Tracking>
              <Tracking event="firstQuartile"><![CDATA[https://ads.test/q1]]></Tracking>
              <Tracking event="midpoint"><![CDATA[https://ads.test/q2]]></Tracking>
              <Tracking event="thirdQuartile"><![CDATA[https://ads.test/q3]]></Tracking>
              <Tracking event="complete"><![CDATA[https://ads.test/complete]]></Tracking>
              <Tracking event="pause"><![CDATA[https://ads.test/pause]]></Tracking>
              <Tracking event="resume"><![CDATA[https://ads.test/resume]]></Tracking>
            </TrackingEvents>
            <MediaFiles>
              <!-- The declared type is what selection reads; AVFoundation decodes
                   whatever the URL really holds. What is under test is the loop
                   above the player, not the decoder. -->
              <MediaFile delivery="progressive" type="video/mp4"><![CDATA[\(creative.absoluteString)]]></MediaFile>
            </MediaFiles>
          </Linear></Creative></Creatives>
        </InLine></Ad></VAST>
        """
    }

    func makeSession(
        player: AVPlayer = AVPlayer(),
        clock: any iVASTClock,
        transport: RecordingTransport,
        restoresPlayerItem: Bool = false
    ) -> VASTAdSession {
        VASTAdSession(
            player: player,
            configuration: VASTAdSession.Configuration(
                restoresPlayerItem: restoresPlayerItem,
                clock: clock,
                transport: transport,
                loader: StubLoader(xml: response())
            )
        )
    }

    /// One pass over the 20s creative at 1×, ending within a tick of its end.
    static var wholeCreative: [VASTTick] {
        [
            tick(at: 0, wall: 0),
            tick(at: 5, wall: 5),
            tick(at: 10, wall: 10),
            tick(at: 15, wall: 15),
            tick(at: 20, wall: 20),
        ]
    }

    /// Polls a condition rather than sleeping a guessed interval.
    static func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await MainActor.run(body: condition) { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await MainActor.run(body: condition)
    }

    static func waitUntilReady(_ item: AVPlayerItem) async throws {
        let ready = await waitUntil { item.status == .readyToPlay }
        XCTAssertTrue(ready, "the content never became playable")
    }

    static func seek(_ player: AVPlayer, to seconds: TimeInterval) async {
        await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    static func tick(at time: TimeInterval, wall: TimeInterval, rate: Float = 1) -> VASTTick {
        VASTTick(adTime: time, duration: 20, rate: rate, wallClock: wall, hasRenderedFrame: true)
    }

    static func label(_ beacon: VASTBeacon) -> String {
        switch beacon.kind {
        case .impression: "impression"
        case .tracking(let event): event.rawValue
        case .progress(let offset): "progress@\(Int(offset))"
        case .clickTracking: "click"
        case .error(let error): "error\(error.rawValue)"
        case .verificationNotExecuted: "notExecuted"
        case .viewable: "viewable"
        case .notViewable: "notViewable"
        case .viewUndetermined: "viewUndetermined"
        case .customClick: "customClick"
        }
    }

    /// Beacons leave on detached tasks, so they can still be in flight when
    /// `play()` returns. Waits for the count the test expects rather than for a
    /// fixed delay.
    func recorded(from transport: RecordingTransport, atLeast count: Int) async -> [VASTBeacon] {
        for _ in 0..<200 {
            let beacons = await transport.recorded()
            if beacons.count >= count { return beacons }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await transport.recorded()
    }

    /// A file `AVPlayerItem` will report `.readyToPlay` for.
    ///
    /// The break does not start until the creative is playable, which is why the
    /// other session suites all stop at the media stage. Ten seconds of silent
    /// PCM is the cheapest thing AVFoundation plays with no encoder involved, and
    /// it is long enough that its own end never arrives during a scripted run.
    static func playableFile(seconds: Int = 10) throws -> URL {
        let sampleRate = 8_000, channels = 1, bits = 16
        let blockAlign = channels * bits / 8
        let byteRate = sampleRate * blockAlign
        let dataSize = byteRate * seconds

        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func u32(_ value: Int) {
            var little = UInt32(value).littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func u16(_ value: Int) {
            var little = UInt16(value).littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }

        ascii("RIFF"); u32(36 + dataSize); ascii("WAVE")
        ascii("fmt "); u32(16); u16(1); u16(channels)
        u32(sampleRate); u32(byteRate); u16(blockAlign); u16(bits)
        ascii("data"); u32(dataSize)
        data.append(Data(count: dataSize))

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vast-loop-\(UUID().uuidString).wav")
        try data.write(to: url)
        return url
    }
}

// MARK: - Doubles

/// A tick source with no player and no real time.
///
/// Produces on demand rather than up front, so `beforeTick` for tick *n* runs
/// only after the session has finished acting on tick *n-1*. That is what lets a
/// test call `pause()` at an exact point in the loop instead of hoping.
private final class ScriptedClock: iVASTClock, @unchecked Sendable {

    private let script: [VASTTick]
    private let beforeTick: (@MainActor (Int) -> Void)?
    private var index = 0
    private var stopped = false

    /// Whether the session actually consumed this clock, as opposed to building
    /// its own and leaving `configuration.clock` unread.
    private(set) var didProduceTicks = false

    init(script: [VASTTick], beforeTick: (@MainActor (Int) -> Void)? = nil) {
        self.script = script
        self.beforeTick = beforeTick
    }

    func ticks() -> AsyncStream<VASTTick> {
        AsyncStream(unfolding: { [weak self] in
            await MainActor.run { self?.next() }
        })
    }

    func stop() {
        MainActor.assumeIsolated { stopped = true }
    }

    @MainActor
    private func next() -> VASTTick? {
        guard !stopped, index < script.count else { return nil }
        didProduceTicks = true
        let tick = script[index]
        beforeTick?(index)
        index += 1
        return tick
    }
}

/// What the pause test hands to its clock, and reads back afterwards.
///
/// A class rather than captured locals: the clock's hook is `@Sendable`, and a
/// local `var` assigned after being captured by one is a warning — correctly, it
/// is a mutation racing the capture. Main-actor isolation makes this safe.
@MainActor
private final class PauseProbe {
    var session: VASTAdSession?
    var rateWhilePaused: Float?
    var stateWhilePaused: VASTAdSession.State?
    var rateAfterResume: Float?
}

/// Answers from memory, so a session runs with no network.
private struct StubLoader: iVASTResourceLoader {
    let xml: String
    func loadVAST(from url: URL, timeout: TimeInterval) async throws -> String { xml }
}

/// Records what was fired instead of sending it.
private actor RecordingTransport: iVASTBeaconTransport {
    private var beacons: [VASTBeacon] = []
    func fire(_ beacons: [VASTBeacon]) async { self.beacons += beacons }
    func recorded() -> [VASTBeacon] { beacons }
}

@MainActor
private final class CancellationRecorder: iVASTAdSessionDelegate {
    var failures: [VASTError] = []
    var reported: [VASTBeacon.Kind] = []
    func session(_ session: VASTAdSession, didFail error: VASTError, for ad: VASTAd?) { failures.append(error) }
    func session(_ session: VASTAdSession, didReport event: VASTBeacon.Kind, for ad: VASTAd?) { reported.append(event) }
}

extension VASTPlaybackLoopTests {
    func testAdapterGetsCompletePlaybackWithoutXMLTrackers() async throws {
        let adapter = MeasurementObserver()
        let session = makeSession(clock: ScriptedClock(script: Self.wholeCreative), transport: RecordingTransport())
        session.measurement = adapter
        let xml = response().replacingOccurrences(of: "<TrackingEvents>[\\s\\S]*?</TrackingEvents>",
                                                  with: "", options: .regularExpression)
        try await session.load(xml: xml)
        let outcome = await session.play()
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(adapter.endings, [[.loaded, .impression, .start(duration: 20, volume: 1),
                                          .firstQuartile, .midpoint, .thirdQuartile, .complete]])
        XCTAssertNil(session.measurementPlaybackID)
    }

    func testPreparationCannotResumeUntilTheSessionArmsPlayback() async throws {
        let player = AVPlayer()
        let controller = VASTPlaybackController(player: player)
        defer { controller.abort(); controller.invalidate() }
        _ = try await controller.begin(mediaFile: .init(url: creative, mimeType: "video/mp4"))
        controller.resumeIfNeeded() // App reactivation before measurement and end observers.
        XCTAssertFalse(controller.wantsPlayback)
        XCTAssertEqual(player.rate, 0)
        controller.startPlayback()
        XCTAssertTrue(controller.wantsPlayback)
        XCTAssertEqual(player.rate, 1)
    }

    func testStallWatchdogCanFinishWithoutTicksAndIgnoresUserPause() async throws {
        // An empty player has a stationary playhead and no periodic ticks.
        let controller = VASTPlaybackController(player: AVPlayer())
        defer { controller.invalidate() }
        controller.startPlayback()
        controller.pauseByUser()
        var count = 0
        let monitor = controller.watchForStall(timeout: 0.05) { count += 1 }
        defer { monitor.cancel() }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(count, 0)
        controller.resumeByUser()
        let timedOut = await Self.waitUntil(timeout: 2) { count == 1 }
        XCTAssertTrue(timedOut)
        XCTAssertEqual(count, 1)
    }

    func testAbortingPlaybackStopsTheStallWatchdog() async throws {
        let controller = VASTPlaybackController(player: AVPlayer())
        defer { controller.invalidate() }
        controller.startPlayback()
        let monitor = controller.watchForStall(timeout: 0.05) { XCTFail("Timeout after abort") }
        controller.abort()
        await monitor.value
    }

    func testExternalPauseInLastHalfSecondCanResume() async throws {
        let player = AVPlayer(url: creative)
        let item = try XCTUnwrap(player.currentItem)
        try await Self.waitUntilReady(item)
        await Self.seek(player, to: item.duration.seconds - 0.3)
        let session = makeSession(player: player, clock: ScriptedClock(script: []), transport: RecordingTransport())
        let controller = VASTPlaybackController(player: player)
        defer { controller.abort(); controller.invalidate() }
        let ad = VASTAd(id: "late", linear: .init(duration: item.duration.seconds))
        session.currentAd = ad
        session.activeEngine = VASTTrackingEngine(ad: ad)
        session.activePlayback = controller
        session.remainingTime = 0.3
        session.state = .playing
        controller.startPlayback()
        player.pause()
        session.noteExternalPlayback(isPlaying: false)
        XCTAssertEqual(session.state, .paused)
        session.resume()
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(player.rate, 1)
    }

    func testCancellationAtBeginFinishesOnceAndDoesNotEmitAnImpression() async throws {
        let observer = MeasurementObserver()
        let session = makeSession(clock: ScriptedClock(script: Self.wholeCreative), transport: RecordingTransport())
        session.measurement = observer
        let recorder = CancellationRecorder()
        session.delegate = recorder
        let started = AsyncStream.makeStream(of: Void.self)
        observer.onBegin = { _ in started.continuation.yield(()) }
        try await session.load(xml: response())
        let playback = Task { await session.play() }
        for await _ in started.stream { break }
        playback.cancel()
        _ = await playback.value
        XCTAssertEqual(observer.contexts.count, 1)
        XCTAssertEqual(observer.endings.count, 1)
        XCTAssertFalse(observer.events.contains(.impression))
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertTrue(recorder.reported.isEmpty)
        XCTAssertNil(session.measurementPlaybackID)
    }

    func testStopDuringPlaybackFinishesOnceWithoutLaterEvents() async throws {
        let probe = PauseProbe()
        let adapter = MeasurementObserver()
        let clock = ScriptedClock(script: Self.wholeCreative) { index in
            if index == 1 { probe.session?.stop() }
        }
        let session = makeSession(clock: clock, transport: RecordingTransport())
        probe.session = session
        session.measurement = adapter
        try await session.load(xml: response())
        _ = await session.play()
        session.stop()
        XCTAssertEqual(adapter.endings, [[.loaded, .impression, .start(duration: 20, volume: 1)]])
        XCTAssertEqual(adapter.events, adapter.endings.first)
        XCTAssertNil(session.measurementPlaybackID)
        XCTAssertEqual(session.state, .idle)
    }

    func testSkippedCreativeBeforeEndOnlyReportsSkip() async throws {
        let probe = PauseProbe()
        let adapter = MeasurementObserver()
        let ticks = Array(Self.wholeCreative.prefix(4)) + [Self.tick(at: 19.4, wall: 19.4), Self.tick(at: 20, wall: 20)]
        let clock = ScriptedClock(script: ticks) { index in
            if index == 5 { try? probe.session?.skip() }
        }
        let session = makeSession(clock: clock, transport: RecordingTransport())
        probe.session = session
        session.measurement = adapter
        try await session.load(xml: response().replacingOccurrences(of: "<Linear>", with: "<Linear skipoffset=\"00:00:01\">"))
        let outcome = await session.play()
        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(adapter.endings.count, 1)
        XCTAssertEqual(adapter.endings.first?.last, .skip)
        XCTAssertFalse(adapter.events.contains(.complete))
    }
}

// MARK: - Media selection and readiness

extension VASTPlaybackLoopTests {
    /// Build a tiny H.264 file in the temporary directory. Two frames ten
    /// seconds apart keep the item alive for scripted playback on every host.
    private func writeVideo(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)

        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        memset(CVPixelBufferGetBaseAddress(frame), 0x7f, CVPixelBufferGetDataSize(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])
        for seconds in [0, 10] {
            let ready = await Self.waitUntil { input.isReadyForMoreMediaData }
            guard ready, adaptor.append(frame, withPresentationTime: CMTime(seconds: Double(seconds), preferredTimescale: 30))
            else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        }
        input.markAsFinished()
        await withCheckedContinuation { continuation in writer.finishWriting { continuation.resume() } }
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    @available(iOS 16, tvOS 16, *)
    nonisolated private static func decodedWidth(at url: URL) async throws -> Int {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        let frame = try await generator.image(at: .zero)
        return frame.image.width
    }

    /// Missing local URLs exercise AVPlayerItem.status without a network dependency.
    private func responseWithBrokenAlternatives() -> String {
        let missing = creative.appendingPathExtension("missing").absoluteString
        return response().replacingOccurrences(of: "<MediaFiles>", with: """
            <MediaFiles>
              <MediaFile type="application/x-mpegURL" delivery="streaming">\(missing).m3u8</MediaFile>
              <MediaFile type="video/mp4">\(missing).mp4</MediaFile>
            """)
    }

    func testBrokenHLSAndFirstMP4FallThroughWithOneMeasurementRun() async throws {
        try FileManager.default.removeItem(at: creative)
        creative = creative.deletingPathExtension().appendingPathExtension("mp4")
        try await writeVideo(to: creative)
        let adapter = MeasurementObserver()
        let transport = RecordingTransport()
        let recorder = CancellationRecorder()
        let player = AVPlayer()
        let session = makeSession(player: player, clock: ScriptedClock(script: Self.wholeCreative), transport: transport)
        session.measurement = adapter
        session.delegate = recorder
        try await session.load(xml: responseWithBrokenAlternatives())
        let outcome = await session.play()
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url, creative)
        let asset = try XCTUnwrap(player.currentItem?.asset)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        if #available(iOS 16, tvOS 16, *) {
            let width = try await Self.decodedWidth(at: creative)
            XCTAssertEqual(width, 64)
        }
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertEqual(adapter.contexts.count, 1)
        XCTAssertEqual(adapter.endings, [[.loaded, .impression, .start(duration: 20, volume: 1),
                                          .firstQuartile, .midpoint, .thirdQuartile, .complete]])
        let fired = await recorded(from: transport, atLeast: 7).map(Self.label)
        XCTAssertEqual(fired.count, 7)
        XCTAssertEqual(Set(fired), ["impression", "creativeView", "start", "firstQuartile",
                                    "midpoint", "thirdQuartile", "complete"])
    }

    func testDisabledAndExhaustedFallbackReportOnlyTheFinalFailure() async throws {
        for enabled in [false, true] {
            let adapter = MeasurementObserver()
            let transport = RecordingTransport()
            let recorder = CancellationRecorder()
            let player = AVPlayer()
            let session = VASTAdSession(player: player, configuration: VASTAdSession.Configuration(
                restoresPlayerItem: false, clock: ScriptedClock(script: Self.wholeCreative), transport: transport
            ).withMediaSelectionPolicy(.init(enableFallback: enabled, maximumFallbackAttempts: 1)))
            session.measurement = adapter
            session.delegate = recorder
            try await session.load(xml: responseWithBrokenAlternatives())
            let outcome = await session.play()
            guard case .failed(let failure) = outcome else { return XCTFail("Unexpected successful playback") }
            XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url.pathExtension, enabled ? "mp4" : "m3u8")
            XCTAssertEqual(adapter.contexts.count, 1)
            XCTAssertEqual(adapter.endings.count, 1)
            XCTAssertFalse(adapter.events.contains(.impression))
            XCTAssertEqual(recorder.failures, [failure])
            let fired = await recorded(from: transport, atLeast: 1).map(\.kind)
            XCTAssertEqual(fired, [.error(failure)])
        }
    }

    func testReadyItemIsNeverRetriedAfterPlaybackStarts() async throws {
        let transport = RecordingTransport()
        let player = AVPlayer()
        let session = makeSession(player: player, clock: ScriptedClock(script: []), transport: transport)
        let xml = response().replacingOccurrences(of: "</MediaFiles>", with: """
            <MediaFile type="video/mp4">\(creative.deletingPathExtension().absoluteString).mp4</MediaFile>
            </MediaFiles>
            """)
        try await session.load(xml: xml)
        let outcome = await session.play()
        XCTAssertEqual(outcome, .failed(.mediaFileTimeout))
        XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url, creative)
    }

    func testSharedStartupTimeIsCarriedForwardInsteadOfReset() {
        var budget = VASTPlaybackController.ReadinessBudget()
        budget.beginAttempt(attemptsLeft: 3)
        XCTAssertEqual(budget.allowance, 8.0 / 3, accuracy: 0.001)
        budget.spend(0.5)
        budget.beginAttempt(attemptsLeft: 2)
        XCTAssertEqual(budget.allowance, 3.75)
        budget.spend(3.75)
        budget.beginAttempt(attemptsLeft: 1)
        XCTAssertEqual(budget.allowance, 3.75)
        budget.spend(4)
        XCTAssertEqual(budget.remaining, 0)
        XCTAssertEqual(budget.allowance, 0)
    }

    func testHLSPeakLimitsUseBpsAndPhysicalPortraitPixels() {
        let item = AVPlayerItem(url: creative)
        var capabilities = VASTMediaFileSelector.Capabilities(width: 1080, height: 1920)
        capabilities.isConstrained = true
        VASTPlaybackController.applyStreamingLimits(
            to: item,
            policy: .init(maximumBitrate: 1_200, maximumResolution: .init(width: 1080, height: 1920)),
            capabilities: capabilities
        )
        XCTAssertEqual(item.preferredPeakBitRate, 1_200_000)
        XCTAssertEqual(item.preferredMaximumResolution, CGSize(width: 480, height: 854))
        XCTAssertNil(VASTPlaybackController.observedKbps(.nan))
        XCTAssertNil(VASTPlaybackController.observedKbps(.infinity))
        XCTAssertNil(VASTPlaybackController.observedKbps(-1))
        XCTAssertEqual(VASTPlaybackController.observedKbps(2_405_987), 2_405)
    }

    func testActualPlayerLayerBeatsViewAndIsReadAfterResizing() {
        let session = makeSession(clock: ScriptedClock(script: []), transport: RecordingTransport())
        let view = PlatformView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        let layer = AVPlayerLayer()
        session.setMeasurementView(view, playerLayer: layer)
        let viewSize = session.surfacePixelSize
        XCTAssertNotNil(viewSize)
        layer.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        XCTAssertEqual(session.surfacePixelSize?.width, viewSize.map { $0.width / 2 })
        layer.bounds = CGRect(x: 0, y: 0, width: 160, height: 90)
        XCTAssertEqual(session.surfacePixelSize?.height, viewSize.map { $0.height / 4 })
        session.setMeasurementView(nil)
        XCTAssertNil(session.surfacePixelSize)
    }
}

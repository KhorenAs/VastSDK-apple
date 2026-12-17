import AVFoundation
import XCTest
import VASTCore
@testable import VASTKit

@MainActor
final class MeasurementObserver: iVASTAdMeasurement {
    var isReady = true
    var omidPartner: String? = "Demo/1.0"
    var supportedVerificationVendors = [" one ", "two,a", "one"]
    var contexts: [VASTMeasurementContext] = []
    var surfaces: [VASTMeasurementSurface] = []
    var events: [VASTPlaybackEvent] = []
    var endings: [[VASTPlaybackEvent]] = []
    var onBegin: ((VASTMeasurementContext) -> Void)?
    func begin(_ context: VASTMeasurementContext) {
        contexts.append(context)
        onBegin?(context)
    }
    func recordPlayback(_ event: VASTPlaybackEvent) { events.append(event) }
    func updateSurface(_ surface: VASTMeasurementSurface) { surfaces.append(surface) }
    func finish() { endings.append(events) }
}

private actor MeasurementTransport: iVASTBeaconTransport {
    var fired: [VASTBeacon] = []
    func fire(_ beacons: [VASTBeacon]) async { fired += beacons }
    func wait(for count: Int) async throws -> [VASTBeacon] {
        for _ in 0..<100 where fired.count < count {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return fired
    }
}

private actor MeasurementLoader: iVASTResourceLoader {
    private(set) var urls: [String] = []
    func loadVAST(from url: URL, timeout: TimeInterval) async throws -> String {
        urls.append(url.absoluteString)
        if url.path == "/outer" {
            return """
            <VAST version="4.3"><Ad><Wrapper><AdSystem>test</AdSystem>
            <VASTAdTagURI><![CDATA[https://test.example/inner?m=[OMIDPARTNER]&a=[APIFRAMEWORKS]&v=[VERIFICATIONVENDORS]]]></VASTAdTagURI>
            </Wrapper></Ad></VAST>
            """
        }
        return """
        <VAST version="4.3"><Ad><InLine><AdSystem>test</AdSystem>
        <Impression>https://test.example/i</Impression>
        <Creatives><Creative><Linear><Duration>00:00:20</Duration>
        <MediaFiles><MediaFile type="video/mp4" delivery="progressive">https://test.example/v.mp4</MediaFile></MediaFiles>
        </Linear></Creative></Creatives></InLine></Ad></VAST>
        """
    }
}

@MainActor
final class VASTMeasurementRunTests: XCTestCase {
    private func url(_ path: String) -> URL { URL(string: "https://test.example/" + path)! }

    private func ad() -> VASTAd {
        let vendors: [VASTAd.Verification] = (0...3).map { i in
            let tracker = url("v\(i)?r=%5BREASON%5D")
            return VASTAd.Verification(vendor: "one", resources: [
                .init(kind: .javaScript, url: url("script\(i)"), apiFramework: i == 2 ? "other" : "omid")
            ], parameters: "opaque-\(i)", notExecutedTrackers: [tracker, tracker])
        }
        return VASTAd(id: "repeated", linear: .init(duration: 20, clickThrough: url("click")),
                      adVerifications: vendors,
                      viewableImpression: .init(viewable: [url("yes"), url("yes")],
                                                 notViewable: [url("no")], viewUndetermined: [url("unknown")]))
    }

    private func begin(_ session: VASTAdSession, ad: VASTAd) -> VASTMeasurementRun {
        let run = VASTMeasurementRun(session: session, ad: ad)
        session.currentAd = ad
        session.measurementRun = run
        run.begin(surface: session.measurementSurface)
        return run
    }

    func testPerVerifierDecisionsAreIndependentAndBoundToThePlayback() async throws {
        let transport = MeasurementTransport()
        let session = VASTAdSession(player: AVPlayer(), configuration: VASTAdSession.Configuration(transport: transport))
        let adapter = MeasurementObserver()
        session.measurement = adapter
        let run = begin(session, ad: ad())
        let context = try XCTUnwrap(adapter.contexts.first)
        XCTAssertEqual(context.selectedResources.keys.sorted(), [0, 1, 3])
        XCTAssertEqual(context.verifications[0].parameters, "opaque-0")
        context.reportVerification(at: 0, result: .executed)
        context.reportVerification(at: 0, result: .failed(.resourceLoadError))
        context.reportVerification(at: 1, result: .failed(.rejected))
        context.reportVerification(at: 1, result: .failed(.resourceLoadError))
        context.reportVerification(at: 2, result: .executed)
        let beforeFrame = await transport.fired
        XCTAssertTrue(beforeFrame.isEmpty)
        run.record(.impression)
        context.reportVerification(at: 3, result: .failed(.resourceLoadError))
        context.reportVerification(at: 3, result: .failed(.resourceLoadError))
        context.reportViewability(.viewable)
        context.reportViewability(.notViewable)
        let fired = try await transport.wait(for: 4)
        XCTAssertEqual(fired.map { $0.url.absoluteString }.sorted(), ["v1?r=1", "v2?r=2", "v3?r=3", "yes"].map { url($0).absoluteString })
        session.finishMeasurement(run)
        session.finishMeasurement(run)

        let next = begin(session, ad: ad())
        let nextContext = try XCTUnwrap(adapter.contexts.last)
        XCTAssertNotEqual(nextContext.playbackID, context.playbackID)
        context.reportVerification(at: 3, result: .failed(.resourceLoadError))
        session.reportViewability(.viewable, playbackID: context.playbackID)
        nextContext.reportViewability(.viewable) // no frame yet
        session.reportVerificationNotExecuted(context.verifications[1]) // legacy callback from the prior ad
        next.record(.impression)
        nextContext.reportViewability(.notViewable)
        let beforeFinish = await transport.fired
        XCTAssertFalse(beforeFinish.contains { $0.kind == .notViewable })
        session.finishMeasurement(next)
        nextContext.reportVerification(at: 1, result: .failed(.resourceLoadError))
        let all = try await transport.wait(for: 6)
        XCTAssertEqual(all.count, 6)
        XCTAssertEqual(all.filter { $0.kind == .notViewable }.count, 1)
        XCTAssertEqual(all.filter { $0.kind == .viewable }.count, 1)
        XCTAssertEqual(adapter.endings.count, 2)
    }

    func testWithdrawalBeforeBeginDoesNotFinishAnUnopenedObserver() {
        let session = VASTAdSession(player: AVPlayer())
        let adapter = MeasurementObserver()
        session.measurement = adapter
        let run = VASTMeasurementRun(session: session, ad: ad())
        adapter.isReady = false
        run.begin(surface: session.measurementSurface)
        run.finish()
        XCTAssertTrue(adapter.contexts.isEmpty)
        XCTAssertTrue(adapter.endings.isEmpty)
    }

    func testPolicyChangeClosesTheRunWithoutSendingAFallbackAndDoesNotReopenIt() async throws {
        let transport = MeasurementTransport()
        let session = VASTAdSession(player: AVPlayer(), configuration: VASTAdSession.Configuration(transport: transport))
        let adapter = MeasurementObserver()
        session.measurement = adapter
        session.measurementReportingEnabled = false
        let blocked = begin(session, ad: ad())
        blocked.record(.impression)
        XCTAssertNil(session.measurementPlaybackID)
        XCTAssertNil(session.measurementCapabilities.partner)
        session.finishMeasurement(blocked)
        XCTAssertTrue(adapter.contexts.isEmpty)

        session.measurementReportingEnabled = true
        let run = begin(session, ad: ad())
        let context = try XCTUnwrap(adapter.contexts.first)
        run.record(.loaded)
        session.measurementReportingEnabled = false
        session.measurementReportingEnabled = true
        XCTAssertNil(session.measurementPlaybackID)
        run.record(.impression)
        context.reportVerification(at: 0, result: .failed(.resourceLoadError))
        context.reportViewability(.viewable)
        session.finishMeasurement(run)
        XCTAssertEqual(adapter.endings, [[.loaded]])
        let sent = try await transport.wait(for: 1)
        XCTAssertTrue(sent.isEmpty)
    }

    func testReadinessWithdrawalEndsOnlyTheObserver() async throws {
        let transport = MeasurementTransport()
        let session = VASTAdSession(player: AVPlayer(), configuration: VASTAdSession.Configuration(transport: transport))
        let adapter = MeasurementObserver()
        session.measurement = adapter
        let run = begin(session, ad: ad())
        run.record(.loaded)
        run.record(.impression)
        adapter.isReady = false
        run.record(.firstQuartile)
        adapter.isReady = true
        run.record(.midpoint)
        adapter.contexts.first?.reportVerification(at: 0, result: .failed(.resourceLoadError))
        adapter.contexts.first?.reportViewability(.viewable)
        session.finishMeasurement(run)
        XCTAssertEqual(adapter.endings, [[.loaded, .impression]])
        XCTAssertEqual(adapter.events, adapter.endings.first)
        let beacons = try await transport.wait(for: 2)
        XCTAssertEqual(beacons.count, 2)
        XCTAssertTrue(beacons.contains { $0.kind == .viewUndetermined })
    }

    func testClickThroughWithoutClickTrackingURLs() {
        let session = VASTAdSession(player: AVPlayer())
        let adapter = MeasurementObserver()
        session.measurement = adapter
        let creative = ad()
        let run = begin(session, ad: creative)
        session.activeEngine = VASTTrackingEngine(ad: creative)
        session.reportCustomClick()
        XCTAssertTrue(adapter.events.isEmpty)
        XCTAssertEqual(session.click(), url("click"))
        session.finishMeasurement(run)
        XCTAssertEqual(adapter.endings, [[.clickThrough]])
    }

    func testUnsupportedVendorAndEmptyAllowlist() async throws {
        let transport = MeasurementTransport()
        let session = VASTAdSession(player: AVPlayer(), configuration: VASTAdSession.Configuration(transport: transport))
        let adapter = MeasurementObserver()
        session.measurement = adapter
        adapter.supportedVerificationVendors = ["someone-else"]
        let unsupported = begin(session, ad: ad())
        XCTAssertTrue(unsupported.resources.isEmpty)
        unsupported.record(.impression)
        session.finishMeasurement(unsupported)
        let beacons = try await transport.wait(for: 5)
        XCTAssertEqual(beacons.filter { $0.kind == .verificationNotExecuted(.resourceNotSupported) }.count, 4)

        adapter.supportedVerificationVendors = []
        let unrestricted = begin(session, ad: ad())
        XCTAssertEqual(unrestricted.resources.keys.sorted(), [0, 1, 3])
        session.finishMeasurement(unrestricted)
    }

    func testUnreadyAdapterNeverBeginsOrClaimsMeasurement() async throws {
        let transport = MeasurementTransport()
        let session = VASTAdSession(player: AVPlayer(), configuration: VASTAdSession.Configuration(transport: transport))
        let adapter = MeasurementObserver()
        adapter.isReady = false
        session.measurement = adapter
        let run = begin(session, ad: ad())
        run.record(.impression)
        session.finishMeasurement(run)
        let fired = try await transport.wait(for: 5)
        XCTAssertEqual(fired.filter { $0.kind == .verificationNotExecuted(.resourceNotSupported) }.count, 4)
        XCTAssertEqual(fired.filter { $0.kind == .viewUndetermined }.count, 1)
        XCTAssertTrue(adapter.contexts.isEmpty && adapter.endings.isEmpty && adapter.events.isEmpty)
    }

    func testSurfaceReplacementPiPAndStopDoNotRetainViewsOrCreateAnImpression() async throws {
        let transport = MeasurementTransport()
        let session = VASTAdSession(player: AVPlayer(), configuration: VASTAdSession.Configuration(transport: transport))
        let adapter = MeasurementObserver()
        session.measurement = adapter
        var view: PlatformView? = PlatformView()
        let button = PlatformView()
        let overlayParent = PlatformView()
        let overlay = session.attach(to: overlayParent)
        session.setMeasurementView(view, obstructions: [.init(view: button, purpose: .videoControls)])
        let run = begin(session, ad: ad())
        let context = try XCTUnwrap(adapter.contexts.first)
        XCTAssertTrue(context.adView === view && context.surface.controlsOverlay === overlay)
        XCTAssertTrue(context.surface.obstructions.first?.view === button)
        let replacement = PlatformView()
        session.setMeasurementView(replacement)
        view = nil
        XCTAssertNil(context.adView)
        session.clearMeasurementView(overlayParent)
        XCTAssertTrue(session.measurementSurface.videoView === replacement)
        XCTAssertTrue(adapter.surfaces.last?.videoView === replacement)
        session.notePictureInPicture(isActive: true)
        XCTAssertNil(adapter.surfaces.last?.videoView)
        XCTAssertTrue(adapter.surfaces.last?.obstructions.isEmpty == true)
        session.notePictureInPicture(isActive: false)
        XCTAssertTrue(adapter.surfaces.last?.videoView === replacement)
        session.stop()
        session.finishMeasurement(run)
        XCTAssertEqual(adapter.endings, [[.playerStateChange(.pictureInPicture), .playerStateChange(.normal)]])
        let beacons = await transport.fired
        XCTAssertTrue(beacons.isEmpty)
    }

    func testReadyCapabilitiesOnInitialTagWrapperAndTrackingButNeverInferredFromAd() async throws {
        for ready in [true, false] {
            let transport = MeasurementTransport()
            let loader = MeasurementLoader()
            let session = VASTAdSession(player: AVPlayer(), configuration: VASTAdSession.Configuration(transport: transport, loader: loader))
            let adapter = MeasurementObserver()
            adapter.isReady = ready
            session.measurement = adapter
            let query = "?m=%5BOMIDPARTNER%5D&a=%5BAPIFRAMEWORKS%5D&v=%5BVERIFICATIONVENDORS%5D"
            let signed = "&sig=Ab%2fCd%2B8%3D&tag=%5bVENDOR%5d&k=1&k=2"
            try await session.load(tag: url("outer" + query + signed))
            let suffix = ready ? "?m=Demo%2F1.0&a=7&v=one,two%2Ca" : "?m=-1&a=-1&v=-1"
            let requests = await loader.urls
            XCTAssertEqual(requests, [url("outer" + suffix + signed).absoluteString, url("inner" + suffix).absoluteString])
            session.currentAd = ad()
            session.send([.init(kind: .impression, url: url("track" + query), adID: "x")])
            let fired = try await transport.wait(for: 1)
            XCTAssertEqual(fired.first?.url.absoluteString, url("track" + suffix).absoluteString)
        }
    }
}

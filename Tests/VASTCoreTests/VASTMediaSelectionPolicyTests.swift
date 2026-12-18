import XCTest
import VASTCore

final class VASTMediaSelectionPolicyTests: XCTestCase {
    private let selector = VASTMediaFileSelector()
    private let screen = VASTMediaFileSelector.Capabilities(width: 1920, height: 1080)

    private func file(
        _ name: String,
        _ width: Int = 1920, _ height: Int = 1080,
        bitrate: Int? = nil,
        type: String = "video/mp4",
        codec: String? = nil
    ) -> VASTAd.MediaFile {
        .init(url: URL(string: "https://example.test/\(name)")!, mimeType: type,
              width: width, height: height, bitrate: bitrate, codec: codec)
    }

    private func order(
        _ files: [VASTAd.MediaFile],
        _ capabilities: VASTMediaFileSelector.Capabilities? = nil,
        policy: VASTMediaSelectionPolicy = .init()
    ) -> [String] {
        selector.candidates(from: files, capabilities: capabilities ?? screen, policy: policy)
            .map { $0.url.lastPathComponent }
    }

    func testVersionTwoSelectorFunctionReferences() throws {
        // Untyped references also catch new overloads that would make inference ambiguous.
        let makeCapabilities = VASTMediaFileSelector.Capabilities.init
        let namedInitializer = VASTMediaFileSelector.Capabilities.init(
            supportedMIMETypes:width:height:preferredBitrate:supportsStreaming:
        )
        let capabilities = makeCapabilities(["video/mp4"], 640, 360, nil, true)
        let offline = namedInitializer(["video/mp4"], 640, 360, nil, false)
        XCTAssertNil(capabilities.observedBandwidth)
        XCTAssertFalse(capabilities.isConstrained)
        XCTAssertEqual(capabilities.supportedCodecs, VASTMediaFileSelector.Capabilities.standardCodecs)
        XCTAssertFalse(offline.supportsStreaming)

        let select = selector.select
        let files = [file("small", 640, 360), file("large")]
        XCTAssertEqual(try select(files, capabilities).url, files[0].url)
        XCTAssertThrowsError(try select([], capabilities)) {
            XCTAssertEqual($0 as? VASTError, .noSupportedMediaFile)
        }
    }

    func testDefaultsAndStableDistinctFallbacks() {
        let defaults = VASTMediaSelectionPolicy()
        XCTAssertTrue(defaults.automaticBandwidthDetection)
        XCTAssertTrue(defaults.preferAdaptiveStreaming)
        XCTAssertTrue(defaults.enableFallback)
        XCTAssertNil(defaults.maximumBitrate)
        XCTAssertNil(defaults.maximumResolution)
        XCTAssertEqual(defaults.dataSaver, .auto)
        XCTAssertEqual(defaults.maximumFallbackAttempts, 2)
        let files = [file("one"), file("one"), file("two"), file("three"), file("four")]
        XCTAssertEqual(order(files), ["one", "two", "three"])
        XCTAssertEqual(order(files, policy: .init(enableFallback: false)), ["one"])
        XCTAssertEqual(order(files, policy: .init(maximumFallbackAttempts: -2)), ["one"])
        XCTAssertEqual(order(files, policy: .init(maximumFallbackAttempts: 1)), ["one", "two"])
        XCTAssertEqual(order(files, policy: .init(maximumFallbackAttempts: .max)), ["one", "two", "three", "four"])
    }

    func testHLSFirstAndFilePreferenceDoesNotDisableStreamingFallback() {
        let files = [
            file("movie.mov", type: "video/quicktime"), file("movie.mp4"),
            file("master.m3u8", type: "APPLICATION/vnd.apple.mpegurl"),
        ]
        XCTAssertEqual(order(files), ["master.m3u8", "movie.mp4", "movie.mov"])
        XCTAssertEqual(order(files, policy: .init(preferAdaptiveStreaming: false)),
                       ["movie.mp4", "movie.mov", "master.m3u8"])
        var offline = screen
        offline.supportsStreaming = false
        XCTAssertEqual(order(files, offline), ["movie.mp4", "movie.mov"])
    }

    func testMultipleMastersReserveTheFirstFallbackForTheBestDistinctMP4() {
        let files = [
            file("first", type: "application/x-mpegurl"),
            file("second", type: "application/vnd.apple.mpegurl"),
            file("first"), file("smaller", 640, 360), file("best"),
        ]
        XCTAssertEqual(order(files, policy: .init(maximumFallbackAttempts: 1)), ["first", "best"])
        XCTAssertEqual(order(files), ["first", "best", "second"])
        XCTAssertEqual(order(files, policy: .init(enableFallback: false)), ["first"])
    }

    func testDeclaredUnsupportedCodecsAndContainersAreSkipped() {
        let files = [
            file("dash", type: "application/dash+xml"),
            file("vp9", codec: "vp09.00.10.08"),
            file("foo", type: #"video/mp4; codecs="foo,mp4a.40.2""#),
            file("avc", type: #"video/mp4; codecs="avc1.4d401f, mp4a.40.2""#),
            file("hevc", codec: "hev1.1.6.L120.90"),
            file("alias", codec: "H.264"),
        ]
        XCTAssertEqual(order(files), ["avc", "alias"])
        var hevc = screen
        hevc.supportedCodecs.insert("hev1")
        XCTAssertEqual(order(files, hevc), ["avc", "hevc", "alias"])
    }

    func testExplicitLimitsLeaveUnknownMetadataAndAdaptiveManifestsEligible() {
        let files = [
            file("tooLarge"), file("tooHeavy", 640, 360, bitrate: 2_001),
            .init(url: URL(string: "https://example.test/range")!, mimeType: "video/mp4",
                  minBitrate: 600, maxBitrate: 2_001),
            file("fits", 1280, 720, bitrate: 2_000),
            file("playlist", 3840, 2160, bitrate: 9_000, type: "application/x-mpegurl"),
            .init(url: URL(string: "https://example.test/unknown")!, mimeType: "video/mp4"),
        ]
        let policy = VASTMediaSelectionPolicy(maximumBitrate: 2_000, maximumResolution: .init(width: 1280, height: 720))
        XCTAssertEqual(order(files, policy: policy), ["playlist", "fits", "unknown"])
        XCTAssertTrue(order(Array(files.prefix(3)), policy: policy).isEmpty)
    }

    func testObservedThroughputUsesHeadroomAndCanBeDisabled() {
        let files = [file("high", bitrate: 3_000), file("medium", 1600, 900, bitrate: 2_200)]
        var network = screen
        network.observedBandwidth = 3_000
        XCTAssertEqual(order(files, network).first, "medium")
        XCTAssertEqual(order(files, network, policy: .init(automaticBandwidthDetection: false)).first, "high")
        XCTAssertEqual(order(files).first, "high")
        network.observedBandwidth = 1
        XCTAssertEqual(order([files[0]], network), ["high"])
        network.preferredBitrate = 2_200
        XCTAssertEqual(order(files, network, policy: .init(automaticBandwidthDetection: false)).first, "medium")
    }

    func testConstrainedPathAndSaverAreSoftAndRespectOverrides() {
        var constrained = screen
        constrained.isConstrained = true
        let files = [file("hd", bitrate: 4_000), file("sd", 854, 480, bitrate: 1_500)]
        XCTAssertEqual(order(files, constrained), ["sd", "hd"])
        XCTAssertEqual(order(files, constrained, policy: .init(dataSaver: .off)), ["hd", "sd"])
        XCTAssertEqual(order(files, policy: .init(dataSaver: .on)), ["sd", "hd"])
        XCTAssertEqual(order([files[0]], constrained), ["hd"])
    }

    func testAspectFitAndPortraitSaver() {
        let phone = VASTMediaFileSelector.Capabilities(width: 1080, height: 1920)
        let files = [file("square", 1080, 1080), file("portrait", 1080, 1920), file("small", 480, 854)]
        XCTAssertEqual(order(files, phone).first, "portrait")
        XCTAssertEqual(order(files, phone, policy: .init(dataSaver: .on)).first, "small")
        XCTAssertEqual(order([file("square", 1080, 1080), file("wide", 1920, 1080)]).first, "wide")
    }
}

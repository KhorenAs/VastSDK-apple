import XCTest
import VASTKit

final class VASTConfigurationTests: XCTestCase {
    func testVersionTwoConfigurationInitializerReferences() {
        let makeConfiguration = VASTAdSession.Configuration.init
        let namedInitializer = VASTAdSession.Configuration.init(
            maxWrapperDepth:wrapperTimeout:resolutionTimeout:restoresPlayerItem:
            skipPresentation:clickPresentation:pictureInPicture:nowPlaying:
            clock:transport:loader:macroValues:
        )
        let original = makeConfiguration(6, 4, 12, true, .host, .host, .allowed, .untouched, nil, nil, nil, .init())
        let other = namedInitializer(5, 5, 10, false, .sdk, .surface, .allowed, .locksControls, nil, nil, nil, .init())
        XCTAssertEqual(other.mediaSelectionPolicy, .init())

        let policy = VASTMediaSelectionPolicy(maximumBitrate: 2_000, enableFallback: false)
        let updated = original.withMediaSelectionPolicy(policy)
        XCTAssertEqual(original.mediaSelectionPolicy, .init())
        XCTAssertEqual(updated.mediaSelectionPolicy, policy)
        XCTAssertEqual(updated.maxWrapperDepth, 6)
        XCTAssertEqual(updated.resolutionTimeout, 12)
    }
}

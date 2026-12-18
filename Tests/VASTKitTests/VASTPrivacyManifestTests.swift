import XCTest
@testable import VASTKit

final class VASTPrivacyManifestTests: XCTestCase {
    func testPackagedManifestDeclaresElapsedTimeMeasurement() throws {
        let url = try XCTUnwrap(VASTStrings.bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let manifest = try XCTUnwrap(plist as? [String: Any])
        let types = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let bootTime = try XCTUnwrap(types.first {
            $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategorySystemBootTime"
        })
        let reasons = try XCTUnwrap(bootTime["NSPrivacyAccessedAPITypeReasons"] as? [String])
        XCTAssertTrue(reasons.contains("35F9.1"))
    }
}

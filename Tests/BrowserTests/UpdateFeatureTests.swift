import XCTest
@testable import Browser

final class UpdateFeatureTests: XCTestCase {
    /// 32 bytes shaped like an Ed25519 public key. Not a real key.
    private let wellFormedKey = Data(repeating: 7, count: 32).base64EncodedString()
    private let feed = "https://github.com/athasdev/browser/releases/latest/download/appcast.xml"

    func testUpdatesNeedAnHTTPSFeedAndARealPublicKey() {
        XCTAssertTrue(UpdateFeature.isEnabled(info: ["SUFeedURL": feed, "SUPublicEDKey": wellFormedKey]))

        XCTAssertFalse(UpdateFeature.isEnabled(info: ["SUFeedURL": feed,
                                                      "SUPublicEDKey": UpdateFeature.publicKeyPlaceholder]))
        XCTAssertFalse(UpdateFeature.isEnabled(info: ["SUFeedURL": feed, "SUPublicEDKey": ""]))
        XCTAssertFalse(UpdateFeature.isEnabled(info: ["SUFeedURL": feed, "SUPublicEDKey": "c2hvcnQ="]))
        XCTAssertFalse(UpdateFeature.isEnabled(info: ["SUFeedURL": "http://example.com/appcast.xml",
                                                      "SUPublicEDKey": wellFormedKey]))
        XCTAssertFalse(UpdateFeature.isEnabled(info: ["SUPublicEDKey": wellFormedKey]))
        XCTAssertFalse(UpdateFeature.isEnabled(info: nil))
    }

    func testTheDirectBuildDeclaresSparklesFeedAndInstaller() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual((info["SUFeedURL"] as? String).flatMap(URL.init(string:))?.scheme, "https")
        XCTAssertEqual(info["SUEnableInstallerLauncherService"] as? Bool, true)
        XCTAssertNotNil(info["SUPublicEDKey"] as? String)
    }

    @MainActor
    func testUpdatesStayOffWhileTesting() {
        XCTAssertFalse(AppUpdater().isAvailable)
    }
}

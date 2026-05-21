import XCTest
@testable import Airlock

final class AirlockTests: XCTestCase {
    func testExtensionVersion() {
        XCTAssertEqual(Airlock.extensionVersion, "0.2.4")
    }
}

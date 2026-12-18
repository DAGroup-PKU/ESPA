// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import XCTest
@testable import AppRuntime

final class ModelHubSourceTests: XCTestCase {
    func testSourcesAreHTTPSHostAllowlist() {
        XCTAssertEqual(Set(ModelHubSource.allCases.map(\.rawValue)), ["hf-mirror.com", "huggingface.co"])
        XCTAssertNil(ModelHubSource(rawValue: "example.com"))
        XCTAssertNil(ModelHubSource(rawValue: "http://huggingface.co"))
    }
    func testDefaultAndSourceSwitchPreserveArtifactIdentity() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: ModelHubSource.preferenceKey)
        defer {
            if let previous { defaults.set(previous, forKey: ModelHubSource.preferenceKey) }
            else { defaults.removeObject(forKey: ModelHubSource.preferenceKey) }
        }
        defaults.removeObject(forKey: ModelHubSource.preferenceKey)
        XCTAssertEqual(ModelHubSource.selected, .mirror)
        defaults.set(ModelHubSource.official.rawValue, forKey: ModelHubSource.preferenceKey)
        XCTAssertEqual(ModelHubSource.selected, .official)
        defaults.set("https://unexpected.example", forKey: ModelHubSource.preferenceKey)
        XCTAssertEqual(ModelHubSource.selected, .mirror)
    }
}

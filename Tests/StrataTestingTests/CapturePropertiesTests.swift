import XCTest
import Observation
import StrataTesting

@Observable
private final class SampleViewModel {
    var postCount = 3
    var isLoading = false
    var title: String? = "Hello"
}

private final class PlainObject {
    var name = "plain"
    private var _hidden = "backing"
}

final class CapturePropertiesTests: XCTestCase {

    /// `@Observable` stores each property as `_name`; those must be reported
    /// under the property's own name, and macro bookkeeping left out.
    func test_captures_observable_properties_by_their_public_names() {
        let props = captureProperties(of: SampleViewModel())
        XCTAssertEqual(props["postCount"], "3")
        XCTAssertEqual(props["isLoading"], "false")
        XCTAssertEqual(props["title"], String(describing: Optional("Hello")))
        XCTAssertFalse(props.keys.contains { $0.hasPrefix("$") || $0.hasPrefix("_") },
                       "Unexpected keys: \(props.keys.sorted())")
    }

    func test_assertObservableState_passes_for_matching_observable() {
        let vm = SampleViewModel()
        vm.postCount = 7
        assertObservableState(of: vm, matches: ["postCount": "7", "isLoading": "false"])
    }

    func test_plain_stored_properties_are_captured() {
        let props = captureProperties(of: PlainObject())
        XCTAssertEqual(props["name"], "plain")
    }
}

import Foundation
internal import XCTest

/// A type that can produce a value-type snapshot of its current observable
/// state, suitable for before/after assertions in migration tests.
///
/// Adopt this protocol on any `@Observable` view model whose state you
/// want to verify across a migration boundary.
///
/// ```swift
/// @Observable
/// final class PostListViewModel: CapturableObservable {
///     struct Snapshot: Sendable {
///         var postCount: Int
///         var titles: [String]
///     }
///
///     var posts: [Post] = []
///
///     func capture() -> Snapshot {
///         Snapshot(postCount: posts.count, titles: posts.map(\.title))
///     }
/// }
///
/// // In a migration test:
/// let vm = PostListViewModel(context: ModelContext(container))
/// let before = vm.capture()
/// let migratedContainer = try await migrate(store: store, to: SchemaV2.self, plan: plan)
/// vm.refresh(with: ModelContext(migratedContainer))
/// let after = vm.capture()
/// XCTAssertEqual(after.postCount, before.postCount)
/// XCTAssertEqual(after.titles, before.titles)
/// ```
public protocol CapturableObservable {
    /// A `Sendable` value type that holds a snapshot of the observable's
    /// current state. Declare this as a nested struct.
    associatedtype Snapshot: Sendable

    /// Produce a snapshot of the current state.
    func capture() -> Snapshot
}

// MARK: - Mirror-based helpers

/// Capture the stored, non-relationship properties of any object as a
/// `[String: String]` dictionary, keyed by property name.
///
/// Uses Swift's `Mirror` API, which sees stored properties only. The
/// `@Observable` macro turns each `var title` into a computed property
/// backed by stored `_title`, so a single leading underscore is removed
/// from the key (`_title` is reported as `title`). Macro bookkeeping such as
/// `_$observationRegistrar`, and class-type values (SwiftData relationships
/// or other reference types), are excluded. Computed properties you declare
/// yourself are not stored, so they are not captured.
///
/// This is a lightweight alternative to declaring a full
/// ``CapturableObservable`` conformance — useful for quick assertions or
/// debugging without boilerplate.
///
/// ```swift
/// let props = captureProperties(of: viewModel)
/// XCTAssertEqual(props["postCount"], "3")
/// XCTAssertEqual(props["isLoading"], "false")
/// ```
public func captureProperties(of object: some AnyObject) -> [String: String] {
    var result: [String: String] = [:]
    var fromBackingStorage: Set<String> = []
    for child in Mirror(reflecting: object).children {
        guard let rawLabel = child.label, !rawLabel.hasPrefix("_$") else { continue }
        let isBacking = rawLabel.hasPrefix("_")
        let label = isBacking ? String(rawLabel.dropFirst()) : rawLabel
        guard !label.isEmpty else { continue }
        if Mirror(reflecting: child.value).displayStyle == .class { continue }
        // A plain stored property wins over an underscored one of the same name.
        if isBacking, result[label] != nil, !fromBackingStorage.contains(label) { continue }
        result[label] = String(describing: child.value)
        if isBacking { fromBackingStorage.insert(label) } else { fromBackingStorage.remove(label) }
    }
    return result
}

/// Assert that specific properties of an observable object match expected
/// string values.
///
/// Captures the object's state via `captureProperties(of:)` and checks each
/// key in `expected`. Extra properties on the object that are not in
/// `expected` are ignored.
///
/// ```swift
/// assertObservableState(of: viewModel, matches: [
///     "postCount": "3",
///     "isLoading": "false",
/// ])
/// ```
///
/// This reports through `XCTFail`. In a Swift Testing suite use
/// `expectObservableState(of:matches:sourceLocation:)`.
public func assertObservableState(
    of object: some AnyObject,
    matches expected: [String: String],
    file: StaticString = #filePath,
    line: UInt = #line
) {
    for failure in observableStateFailures(of: object, matches: expected) {
        XCTFail(failure, file: file, line: line)
    }
}

/// The comparison behind both ``assertObservableState(of:matches:file:line:)``
/// (XCTest) and its Swift Testing counterpart: one message per mismatch.
func observableStateFailures(
    of object: some AnyObject,
    matches expected: [String: String]
) -> [String] {
    let actual = captureProperties(of: object)
    var failures: [String] = []
    for (key, expectedValue) in expected.sorted(by: { $0.key < $1.key }) {
        guard let actualValue = actual[key] else {
            failures.append(
                "Property '\(key)' not found in captured state. Available: \(actual.keys.sorted().joined(separator: ", "))"
            )
            continue
        }
        if actualValue != expectedValue {
            failures.append(
                "Observable state mismatch for '\(key)': expected \"\(expectedValue)\", got \"\(actualValue)\""
            )
        }
    }
    return failures
}

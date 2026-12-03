import Foundation

/// Returns a human-readable property name for a key path, for logs and
/// error messages only (never used to read or write data).
///
/// Used by ``Rename``, ``Backfill``, and the assertion primitives.
/// `_kvcKeyPathString` only resolves `@objc` properties, which SwiftData
/// `@Model` properties are not, so the fallback reads the key path's
/// description. Swift 6 runtimes (macOS 15, iOS 18 and later) describe a
/// key path as `\Root.property`; older runtimes, or binaries whose symbols
/// were stripped, may not, and then `"<unknown>"` is returned.
///
/// - Returns: The property name (e.g. `"title"`, or `"author.name"` for a
///   nested path) or `"<unknown>"`.
public func _strataPropertyName<Root, Value>(_ keyPath: KeyPath<Root, Value>) -> String {
    if let kvc = keyPath._kvcKeyPathString { return kvc }

    let text = String(describing: keyPath)
    guard text.hasPrefix("\\") else { return "<unknown>" }
    // Strip `\Root.` — the root may be printed qualified or not.
    let rootNames = [
        _typeName(Root.self, qualified: true),
        _typeName(Root.self, qualified: false),
        String(describing: Root.self),
    ]
    var path: Substring?
    for root in rootNames where text.hasPrefix("\\\(root).") {
        path = text.dropFirst(root.count + 2)
        break
    }
    if path == nil, let dot = text.lastIndex(of: ".") {
        path = text[text.index(after: dot)...]
    }
    guard let path, !path.isEmpty, !path.contains("<"), !path.contains(" ") else {
        return "<unknown>"
    }
    return String(path)
}

/// Convenience for emitting a stash key that disambiguates by source and
/// destination property pairs.
public func _strataStashKey<From, To, Value>(
    operation: String,
    fromType: From.Type,
    fromKey: KeyPath<From, Value>,
    toType: To.Type,
    toKey: AnyKeyPath
) -> String {
    "\(operation)|\(String(reflecting: fromType)).\(_strataPropertyName(fromKey))" +
    "->\(String(reflecting: toType)).\(toKey._kvcKeyPathString ?? "<unknown>")"
}

import Foundation

/// The folder where SwiftData keeps `.externalStorage` values: for
/// `app.store`, `.app_SUPPORT` beside it. Each value is a file with its own
/// generated name, referenced from the store.
///
/// The `.store` file alone is not the whole store, so anything that copies one
/// has to bring these along.
enum ExternalStorage {

    static func directory(for store: URL) -> URL {
        store.deletingLastPathComponent().appending(
            path: ".\(store.deletingPathExtension().lastPathComponent)_SUPPORT",
            directoryHint: .isDirectory
        )
    }

    /// Copy the whole folder of `source` to where `destination` expects it.
    /// Does nothing when the store has none.
    static func copy(from source: URL, to destination: URL) throws {
        let folder = directory(for: source)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.copyItem(at: folder, to: directory(for: destination))
    }

    /// Put back the files of `backup` that `store` no longer has.
    ///
    /// Nothing is deleted or overwritten: stores whose names differ only in
    /// extension share one folder, and a file the restored store doesn't
    /// reference does no harm. Each file arrives by rename, so an interrupted
    /// restore leaves no partial file behind under a real name.
    static func restoreMissing(from backup: URL, to store: URL) throws {
        let fm = FileManager.default
        let source = directory(for: backup)
        guard fm.fileExists(atPath: source.path) else { return }
        let target = directory(for: store)

        for relative in try fm.subpathsOfDirectory(atPath: source.path) {
            let from = source.appending(path: relative)
            let to = target.appending(path: relative)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: from.path, isDirectory: &isDirectory) else { continue }

            if isDirectory.boolValue {
                try fm.createDirectory(at: to, withIntermediateDirectories: true)
            } else if !fm.fileExists(atPath: to.path) {
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                let staged = to.deletingLastPathComponent()
                    .appending(path: ".strata-restore-\(to.lastPathComponent)")
                if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
                try fm.copyItem(at: from, to: staged)
                try fm.moveItem(at: staged, to: to)
            }
        }
    }
}

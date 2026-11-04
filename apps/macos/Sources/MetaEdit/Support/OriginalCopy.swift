import Foundation

/// The copy of a file kept next to it before its content first changes.
/// See "Keeping the original" in docs/metadata-schema.md.
enum OriginalCopy {
    private static let suffix = "-original"

    static func url(for file: URL) -> URL {
        let copy = file.deletingLastPathComponent()
            .appendingPathComponent(file.deletingPathExtension().lastPathComponent + suffix)
        return file.pathExtension.isEmpty ? copy : copy.appendingPathExtension(file.pathExtension)
    }

    static func isOriginalCopy(_ file: URL) -> Bool {
        file.deletingPathExtension().lastPathComponent.hasSuffix(suffix)
    }

    /// Moves the copy along when its file gets a new name, unless a copy of that name exists.
    static func follow(from old: URL, to new: URL) {
        let source = url(for: old), destination = url(for: new)
        guard source.path != destination.path, !FileManager.default.fileExists(atPath: destination.path) else { return }
        try? FileManager.default.moveItem(at: source, to: destination)
    }

    /// Sends a file to the system Trash.
    static let moveToTrash: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    /// Puts the copy back in place of the file. The current version goes to the Trash first, as a copy of its own, so
    /// the file exists at every moment and no step can lose it. Where there is no Trash, that copy stays next to the file.
    /// The last step is a rename, atomic, which brings back the attributes and dates of the original as they are.
    static func restore(_ file: URL, trash: @Sendable (URL) throws -> Void = moveToTrash) throws {
        let failure = MetadataError(tr("Could not restore the original of %@", file.lastPathComponent))
        let copy = url(for: file)
        guard FileManager.default.fileExists(atPath: copy.path) else { throw failure }
        let current = currentVersionURL(for: file)
        do {
            try FileManager.default.copyItem(at: file, to: current)
        } catch {
            throw failure
        }
        try? trash(current)
        guard Foundation.rename(copy.path, file.path) == 0 else { throw failure }
    }

    private static func currentVersionURL(for file: URL) -> URL {
        let folder = file.deletingLastPathComponent()
        let stem = file.deletingPathExtension().lastPathComponent + "-before-restore"
        func candidate(_ name: String) -> URL {
            let url = folder.appendingPathComponent(name)
            return file.pathExtension.isEmpty ? url : url.appendingPathExtension(file.pathExtension)
        }
        var result = candidate(stem)
        var number = 2
        while FileManager.default.fileExists(atPath: result.path) {
            result = candidate("\(stem) \(number)")
            number += 1
        }
        return result
    }

    /// Copies the file, with its attributes and dates, unless a copy exists: that one is older, so it stays.
    /// Returns the copy made now. A copy rather than a rename, so aliases and other apps keep finding the file.
    /// On APFS it is a clone that takes no space until the file changes.
    /// Throws when it cannot be made, and then nothing may be written to the file.
    static func keep(of file: URL) throws -> URL? {
        let copy = url(for: file)
        guard !FileManager.default.fileExists(atPath: copy.path) else { return nil }
        do {
            try FileManager.default.copyItem(at: file, to: copy)
        } catch {
            throw MetadataError(tr("Could not keep a copy of the original of %@. The file was not changed.", file.lastPathComponent))
        }
        return copy
    }
}

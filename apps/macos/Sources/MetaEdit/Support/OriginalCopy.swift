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

    /// Puts the copy back in place of the file, atomically: the file is either the old or the new version, never
    /// a mix. Being a rename, it brings back the attributes and dates of the copy as they are.
    static func restore(_ file: URL) throws {
        let copy = url(for: file)
        guard FileManager.default.fileExists(atPath: copy.path), Foundation.rename(copy.path, file.path) == 0 else {
            throw MetadataError(tr("Could not restore the original of %@", file.lastPathComponent))
        }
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

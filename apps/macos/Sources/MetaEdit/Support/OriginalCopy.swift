import CoreGraphics
import Foundation
import ImageIO

/// The copy of a file kept next to it before its data first changes.
/// See "Keeping the original" in docs/metadata-schema.md.
enum OriginalCopy {
    private static let suffix = "-original"
    /// Tells the app's copies from files that merely have such a name, which must never be restored over a file.
    private static let marker = "io.github.j-tap.MetaEdit.original"

    /// `photo-original.jpg`, `photo-original 2.jpg`, and so on.
    private static func candidate(for file: URL, number: Int) -> URL {
        let name = file.deletingPathExtension().lastPathComponent + suffix + (number == 1 ? "" : " \(number)")
        let copy = file.deletingLastPathComponent().appendingPathComponent(name)
        return file.pathExtension.isEmpty ? copy : copy.appendingPathExtension(file.pathExtension)
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// The copy the app made of this file, if any.
    static func find(for file: URL) -> URL? {
        var number = 1
        while exists(candidate(for: file, number: number)) {
            let copy = candidate(for: file, number: number)
            if isOriginalCopy(copy) { return copy }
            number += 1
        }
        return nil
    }

    static func isOriginalCopy(_ file: URL) -> Bool { Xattr.get(file, marker) != nil }

    /// Copies the file, with its attributes and dates, unless the app has a copy: that one is older, so it stays.
    /// Returns the copy made now. A copy rather than a rename, so aliases and other apps keep finding the file.
    /// On APFS it is a clone that takes no space until the file changes.
    /// Throws when it cannot be made, and then nothing may be written to the file.
    static func keep(of file: URL) throws -> URL? {
        guard find(for: file) == nil else { return nil }
        var number = 1
        while exists(candidate(for: file, number: number)) { number += 1 }
        let copy = candidate(for: file, number: number)
        let failure = MetadataError(tr("Could not keep a copy of the original of %@. The file was not changed.", file.lastPathComponent))
        do {
            try FileManager.default.copyItem(at: file, to: copy)
            guard FileManager.default.contentsEqual(atPath: file.path, andPath: copy.path) else { throw failure }
            try Xattr.set(copy, marker, Data([1]))
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw failure
        }
        return copy
    }

    /// Moves the copy along when its file gets a new name.
    static func follow(from old: URL, to new: URL) {
        guard let source = find(for: old), find(for: new) == nil else { return }
        var number = 1
        while exists(candidate(for: new, number: number)) { number += 1 }
        try? FileManager.default.moveItem(at: source, to: candidate(for: new, number: number))
    }

    /// Sends a file to the system Trash.
    static let moveToTrash: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    /// Puts the copy back in place of the file. The current version goes to the Trash first, as a copy of its own, so
    /// the file exists at every moment and no step can lose it. Where there is no Trash, that copy stays next to the file.
    /// The last step is a rename, atomic, which brings back the attributes and dates of the original as they are.
    static func restore(_ file: URL, trash: @Sendable (URL) throws -> Void = moveToTrash) throws {
        let failure = MetadataError(tr("Could not restore the original of %@", file.lastPathComponent))
        guard let copy = find(for: file) else { throw failure }
        let current = currentVersionURL(for: file)
        do {
            try FileManager.default.copyItem(at: file, to: current)
        } catch {
            throw failure
        }
        try? trash(current)
        guard Foundation.rename(copy.path, file.path) == 0 else { throw failure }
        try? Xattr.set(file, marker, nil)
    }

    /// Sends the copy of the file to the Trash.
    static func remove(for file: URL, trash: @Sendable (URL) throws -> Void = moveToTrash) throws {
        guard let copy = find(for: file) else { return }
        try trash(copy)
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
        while exists(result) {
            result = candidate("\(stem) \(number)")
            number += 1
        }
        return result
    }
}

/// What a save must not change, and the file as it was, to put back if it did.
/// See "Keeping the original" in docs/metadata-schema.md.
struct SaveGuard {
    /// Facts about a file that editing metadata leaves alone.
    private static let unchangedFields: [FieldKey] = [
        ImageField.dimensions.key, TagLibField.duration.key, TagLibField.sampleRate.key, TagLibField.channels.key,
    ]

    private let safetyCopy: URL
    private let facts: [FieldKey: FieldValue]
    private let hadReadError: Bool
    private let pixels: Data?

    /// Throws when the safety copy cannot be made, and then nothing may be written to the file.
    init(file: URL, values: [FieldKey: FieldValue], hadReadError: Bool, isImage: Bool) throws {
        safetyCopy = file.deletingLastPathComponent()
            .appendingPathComponent(".metaedit-safety-\(UUID().uuidString.prefix(8))-\(file.lastPathComponent)")
        do {
            try FileManager.default.copyItem(at: file, to: safetyCopy)
        } catch {
            throw MetadataError(tr("Could not keep a copy of the original of %@. The file was not changed.", file.lastPathComponent))
        }
        facts = values.filter { Self.unchangedFields.contains($0.key) }
        self.hadReadError = hadReadError
        pixels = isImage ? Self.pixels(of: file) : nil
    }

    func discard() {
        try? FileManager.default.removeItem(at: safetyCopy)
    }

    /// Puts the file back as it was. Being a rename, it brings back its attributes and dates too.
    func putBack(at file: URL) {
        _ = Foundation.rename(safetyCopy.path, file.path)
    }

    /// Throws if the write damaged the file.
    func check(_ file: URL) throws {
        let snapshot = FileItem.read(file)
        let isIntact = (hadReadError || snapshot.error == nil)
            && facts.allSatisfy { snapshot.values[$0.key] == $0.value }
            && (pixels == nil || Self.pixels(of: file) == pixels)
        guard isIntact else {
            throw MetadataError(tr("Saving %@ did not pass the check, so the file was put back as it was.", file.lastPathComponent))
        }
    }

    /// A small decoded copy of the picture. The decoder reads the whole image to make it, so damage anywhere shows.
    private static func pixels(of file: URL) -> Data? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 128]
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return Data() }
        return image.dataProvider?.data as Data?
    }
}

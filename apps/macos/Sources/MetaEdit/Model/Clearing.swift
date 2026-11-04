import Foundation

/// What to remove. See "Clearing metadata" in docs/metadata-schema.md.
enum ClearPreset: CaseIterable, Identifiable, Hashable {
    case everything, location, exceptAuthorship, signature

    var id: Self { self }

    var title: String {
        switch self {
        case .everything: tr("Everything")
        case .location: tr("Location only")
        case .exceptAuthorship: tr("Everything except author")
        case .signature: tr("Signature only")
        }
    }

    var detail: String {
        switch self {
        case .everything: tr("Location, camera, author, dates inside the file, comments, AI and signature records.")
        case .location: tr("Where the photo or video was taken. Other metadata stays.")
        case .exceptAuthorship: tr("Like Everything, but the author and the copyright stay.")
        case .signature: tr("The signed origin record (C2PA). Other metadata stays.")
        }
    }

    /// Fields written back after a clear.
    fileprivate var keptKeys: [FieldKey] {
        self == .exceptAuthorship ? [GeneralField.artist.key, GeneralField.copyright.key, DocumentField.author.key] : []
    }
}

extension FileItem {
    /// Whether the preset would change anything in this file.
    func hasSomethingToClear(_ preset: ClearPreset) -> Bool {
        switch preset {
        case .everything, .exceptAuthorship: isWritable
        case .location: isWritable && supports(.embeddedLocation)
        case .signature: isWritable && hasContentCredentials
        }
    }

    /// Whether the preset removes all it promises from this file.
    func clearsCompletely(_ preset: ClearPreset) -> Bool {
        switch preset {
        case .everything, .exceptAuthorship: canClearEmbeddedMetadata
        case .location: !holdsLocation || supports(.embeddedLocation)
        case .signature: true
        }
    }

    /// Stages what the preset removes and saves, then writes back what it keeps.
    func clear(_ preset: ClearPreset, preserveModificationDate: Bool, keepsOriginal: Bool = true) async throws {
        guard hasSomethingToClear(preset) else { return }
        let kept = preset.keptKeys.compactMap { key in values[key].map { (key, $0) } }
        switch preset {
        case .everything, .exceptAuthorship: stageClearAll()
        case .location: stage(nil, for: .embeddedLocation)
        case .signature: stageCredentialsRemoval()
        }
        try await save(preserveModificationDate: preserveModificationDate, onlyWhereEmpty: [], keepsOriginal: keepsOriginal)
        guard !kept.isEmpty else { return }
        for (key, value) in kept { stage(value, for: key) }
        try await save(preserveModificationDate: preserveModificationDate, onlyWhereEmpty: [], keepsOriginal: keepsOriginal)
    }
}

/// How a clear went.
struct ClearReport {
    var done: [URL] = []
    var failed: [(name: String, reason: String)] = []
}

enum CleanCopy {
    /// Where the copy of `original` goes: its own name in another folder, a marked name next to the original,
    /// and a number if that is taken. Nothing is ever overwritten.
    static func destination(for original: URL, in folder: URL) -> URL {
        let sameFolder = folder.standardizedFileURL.path == original.deletingLastPathComponent().standardizedFileURL.path
        let stem = original.deletingPathExtension().lastPathComponent
        let name = sameFolder ? tr("%@ (clean)", stem) : stem
        func url(_ base: String) -> URL {
            let file = folder.appendingPathComponent(base)
            return original.pathExtension.isEmpty ? file : file.appendingPathExtension(original.pathExtension)
        }
        var candidate = url(name)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url("\(name) \(number)")
            number += 1
        }
        return candidate
    }

    /// Copies `original` to `folder` and clears the copy. A copy that could not be cleared is deleted:
    /// someone sending it must not get a file that looks clean and is not.
    @MainActor
    static func make(of original: URL, in folder: URL, preset: ClearPreset) async throws -> URL {
        let copy = destination(for: original, in: folder)
        try FileManager.default.copyItem(at: original, to: copy)
        do {
            let snapshot = await Task.detached(priority: .userInitiated) { FileItem.read(copy) }.value
            let item = FileItem(url: copy)
            item.apply(snapshot)
            // The original of this copy is the file it was made from, which stays as it is.
            try await item.clear(preset, preserveModificationDate: true, keepsOriginal: false)
            return item.url
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
    }
}

/// A coordinate pair as the GPS field holds it.
struct Coordinates: Equatable {
    let latitude: Double
    let longitude: Double

    init?(_ text: String) {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]) else { return nil }
        self.latitude = latitude
        self.longitude = longitude
    }

    var mapsURL: URL? { URL(string: "https://maps.apple.com/?ll=\(latitude),\(longitude)&q=\(latitude),\(longitude)") }
}

/// What a file gives away, as marks in the list. See "Privacy marks" in docs/metadata-schema.md.
enum PrivacyMark: CaseIterable, Identifiable {
    case location, device, author, ai, signature

    var id: Self { self }

    var symbol: String {
        switch self {
        case .location: "location.fill"
        case .device: "camera.fill"
        case .author: "person.fill"
        case .ai: "sparkles"
        case .signature: "signature"
        }
    }

    var help: String {
        switch self {
        case .location: tr("Location data")
        case .device: tr("Camera or device")
        case .author: tr("Author")
        case .ai: tr("Marked as AI-generated")
        case .signature: tr("Signed origin record (C2PA)")
        }
    }
}

extension FileItem {
    private static let aiMarkers = ["trainedAlgorithmicMedia", "compositeWithTrainedAlgorithmicMedia"]
    private static let aiTextBlocks = ["PNG parameters", "PNG prompt", "PNG workflow"]

    var holdsLocation: Bool { values[ImageField.gps.key] != nil || supports(.embeddedLocation) }

    var coordinates: Coordinates? {
        values[ImageField.gps.key].flatMap { Coordinates($0.displayText) }
    }

    /// Computed from the values read from disk, so a mark goes away once the data is gone.
    var privacyMarks: [PrivacyMark] {
        var marks: [PrivacyMark] = []
        if holdsLocation { marks.append(.location) }
        if values[ImageField.camera.key] != nil || values[ImageField.lens.key] != nil { marks.append(.device) }
        var hasAuthor = values[DocumentField.author.key] != nil || values[DocumentField.lastModifiedBy.key] != nil
            || values[DocumentField.company.key] != nil
        // The artist of a song is its content; the author of a photo is a person.
        if owners[GeneralField.artist.key] == .imageIO, values[GeneralField.artist.key] != nil { hasAuthor = true }
        var isAI = false
        for (key, value) in values {
            switch key {
            case .c2pa(let label):
                if label.lowercased().contains("author") { hasAuthor = true }
                if Self.aiMarkers.contains(where: value.displayText.contains) { isAI = true }
            case .xmp:
                if Self.aiMarkers.contains(where: value.displayText.contains) { isAI = true }
            case .container(let name):
                if Self.aiTextBlocks.contains(name) { isAI = true }
            default:
                break
            }
        }
        if hasAuthor { marks.append(.author) }
        if isAI { marks.append(.ai) }
        if hasContentCredentials { marks.append(.signature) }
        return marks
    }
}

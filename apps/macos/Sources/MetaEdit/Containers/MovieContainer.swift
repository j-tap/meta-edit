import Foundation

/// Blanks metadata in the boxes of an MP4 or QuickTime file. TagLib reaches only the iTunes tags; the location of a
/// phone video lives next to them. Boxes keep their sizes, so no offset in the file changes and the media stays as it is.
enum MovieContainer {
    /// Boxes that hold only metadata, at the top level and inside the movie and its tracks.
    private static let metadataBoxes: Set<String> = ["udta", "meta", "uuid", "Xtra"]
    /// Boxes that start with version, flags and the creation and modification dates.
    private static let datedBoxes: Set<String> = ["mvhd", "tkhd", "mdhd"]
    private static let containerBoxes: Set<String> = ["moov", "trak", "mdia"]

    static func removeMetadata(from url: URL) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        var position: UInt64 = 0
        while position + 8 <= fileSize {
            guard let box = try header(in: handle, at: position, limit: fileSize) else { break }
            if box.type == "moov" {
                // The movie box is read whole; it is small next to the media and only its metadata changes.
                try handle.seek(toOffset: box.start)
                guard var movie = try handle.read(upToCount: Int(box.size)), movie.count == Int(box.size) else { break }
                blank(&movie, range: 0..<movie.count, isTopLevel: true)
                try handle.seek(toOffset: box.start)
                try handle.write(contentsOf: movie)
            } else if metadataBoxes.contains(box.type) {
                try blankInFile(handle, box)
            }
            position = box.start + box.size
        }
    }

    fileprivate struct Header {
        let start: UInt64
        let size: UInt64
        let type: String
    }

    fileprivate static func header(in handle: FileHandle, at position: UInt64, limit: UInt64) throws -> Header? {
        try handle.seek(toOffset: position)
        guard let bytes = try handle.read(upToCount: 16), bytes.count >= 8,
              let type = String(data: bytes[4..<8], encoding: .isoLatin1) else { return nil }
        var size = UInt64(BigEndian.uint32(bytes, at: 0))
        if size == 1 {
            guard bytes.count == 16 else { return nil }
            size = BigEndian.uint64(bytes, at: 8)
        } else if size == 0 {
            size = limit - position
        }
        guard size >= 8, size <= limit - position else { return nil }
        return Header(start: position, size: size, type: type)
    }

    /// Turns a box in the file into an empty `free` box of the same size.
    private static func blankInFile(_ handle: FileHandle, _ box: Header) throws {
        let chunk = Data(count: 1 << 20)
        try handle.seek(toOffset: box.start + 4)
        try handle.write(contentsOf: Data("free".utf8))
        var remaining = box.size - 8
        while remaining > 0 {
            let part = min(remaining, UInt64(chunk.count))
            try handle.write(contentsOf: chunk.prefix(Int(part)))
            remaining -= part
        }
    }

    /// Walks the boxes inside `range` of the movie box.
    private static func blank(_ data: inout Data, range: Range<Int>, isTopLevel: Bool) {
        var position = range.lowerBound
        while position + 8 <= range.upperBound {
            var size = Int(BigEndian.uint32(data, at: position))
            guard let type = String(data: data[(position + 4)..<(position + 8)], encoding: .isoLatin1) else { return }
            var headerLength = 8
            if size == 1 {
                guard position + 16 <= range.upperBound else { return }
                let large = BigEndian.uint64(data, at: position + 8)
                guard large <= UInt64(range.upperBound - position) else { return }
                size = Int(large)
                headerLength = 16
            } else if size == 0 {
                size = range.upperBound - position
            }
            guard size >= headerLength, position + size <= range.upperBound else { return }
            let body = (position + headerLength)..<(position + size)
            if containerBoxes.contains(type) {
                blank(&data, range: body, isTopLevel: false)
            } else if metadataBoxes.contains(type) {
                data.replaceSubrange((position + 4)..<(position + 8), with: Data("free".utf8))
                data.resetBytes(in: body)
            } else if datedBoxes.contains(type), let version = body.isEmpty ? nil : data[body.lowerBound] {
                // Version 1 holds 64-bit dates, version 0 holds 32-bit ones. Zero means "not set".
                let dates = version == 1 ? 16 : 8
                if body.count >= 4 + dates { data.resetBytes(in: (body.lowerBound + 4)..<(body.lowerBound + 4 + dates)) }
            }
            position += size
        }
    }
}

extension MovieContainer {
    struct Info: Sendable {
        var latitude: Double?
        var longitude: Double?
        var camera: String?

        var coordinates: String? {
            guard let latitude, let longitude else { return nil }
            return String(format: "%.5f, %.5f", latitude, longitude)
        }
    }

    private struct Child {
        let type: String
        let start: Int
        let body: Range<Int>
        var end: Int { body.upperBound }
    }

    private static func children(_ data: Data, _ range: Range<Int>) -> [Child] {
        var result: [Child] = []
        var position = range.lowerBound
        while position + 8 <= range.upperBound {
            let size = Int(BigEndian.uint32(data, at: position))
            guard size >= 8, position + size <= range.upperBound,
                  let type = String(data: data[(position + 4)..<(position + 8)], encoding: .isoLatin1) else { break }
            result.append(Child(type: type, start: position, body: (position + 8)..<(position + size)))
            position += size
        }
        return result
    }

    /// The movie box of the file, with where it starts.
    private static func movieBox(_ handle: FileHandle) throws -> (start: UInt64, data: Data)? {
        let fileSize = try handle.seekToEnd()
        var position: UInt64 = 0
        while position + 8 <= fileSize {
            guard let box = try header(in: handle, at: position, limit: fileSize) else { return nil }
            if box.type == "moov" {
                try handle.seek(toOffset: box.start)
                guard let data = try handle.read(upToCount: Int(box.size)), data.count == Int(box.size) else { return nil }
                return (box.start, data)
            }
            position = box.start + box.size
        }
        return nil
    }

    private static func movieChildren(_ data: Data) -> [Child] {
        children(data, 0..<data.count).first { $0.type == "moov" }.map { children(data, $0.body) } ?? []
    }

    /// QuickTime writes `meta` as a plain box, ISO files as one with four bytes of version and flags.
    private static func metaChildren(_ data: Data, _ meta: Child) -> [Child] {
        let plain = children(data, meta.body)
        if plain.contains(where: { $0.type == "ilst" || $0.type == "keys" || $0.type == "hdlr" }) { return plain }
        guard meta.body.count > 4 else { return [] }
        return children(data, (meta.body.lowerBound + 4)..<meta.body.upperBound)
    }

    /// Items of `meta/ilst` with the key names they use, for files with a `keys` box.
    private static func keyedItems(_ data: Data, _ meta: Child) -> [(name: String, item: Child)] {
        let parts = metaChildren(data, meta)
        guard let keys = parts.first(where: { $0.type == "keys" }), keys.body.count >= 8,
              let list = parts.first(where: { $0.type == "ilst" }) else { return [] }
        var names: [String] = []
        var position = keys.body.lowerBound + 8
        while position + 8 <= keys.body.upperBound {
            let size = Int(BigEndian.uint32(data, at: position))
            guard size >= 8, position + size <= keys.body.upperBound else { break }
            names.append(String(decoding: data[(position + 8)..<(position + size)], as: UTF8.self))
            position += size
        }
        return children(data, list.body).compactMap { item in
            guard item.start + 8 <= data.count else { return nil }
            let index = Int(BigEndian.uint32(data, at: item.start + 4))
            return index >= 1 && index <= names.count ? (names[index - 1], item) : nil
        }
    }

    private static func itemText(_ data: Data, _ item: Child) -> String? {
        guard let box = children(data, item.body).first(where: { $0.type == "data" }), box.body.count > 8 else { return nil }
        return String(data: data[(box.body.lowerBound + 8)..<box.body.upperBound], encoding: .utf8)
    }

    /// `udta` text: two bytes of length and two of language before the characters.
    private static func userText(_ data: Data, _ child: Child) -> String? {
        guard child.body.count > 4 else { return nil }
        return String(data: data[(child.body.lowerBound + 4)..<child.body.upperBound], encoding: .utf8)
    }

    /// Every box that holds the location, with its text. Devices and tools each use one of these places:
    /// `udta` text, an item of `meta/ilst` under `udta` or `moov`, or an item named through `meta/keys`.
    private static func locationBoxes(_ data: Data) -> [(box: Child, text: String?)] {
        var result: [(box: Child, text: String?)] = []
        func addMeta(_ meta: Child) {
            let parts = metaChildren(data, meta)
            for list in parts where list.type == "ilst" {
                for item in children(data, list.body) where item.type == "\u{A9}xyz" { result.append((item, itemText(data, item))) }
            }
            for (name, item) in keyedItems(data, meta) where name.lowercased().contains("location") {
                result.append((item, name.contains("ISO6709") ? itemText(data, item) : nil))
            }
        }
        for child in movieChildren(data) {
            if child.type == "udta" {
                for item in children(data, child.body) {
                    if item.type == "\u{A9}xyz" { result.append((item, userText(data, item))) }
                    if item.type == "loci" { result.append((item, nil)) }
                    if item.type == "meta" { addMeta(item) }
                }
            } else if child.type == "meta" {
                addMeta(child)
            }
        }
        return result
    }

    /// Reads ISO 6709 text such as `+55.7500+037.6100+150.000/`.
    static func parseLocation(_ text: String) -> (Double, Double)? {
        guard let match = text.firstMatch(of: /^([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)/),
              let latitude = Double(match.1), let longitude = Double(match.2),
              abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        return (latitude, longitude)
    }

    static func info(of url: URL) -> Info {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Info() }
        defer { try? handle.close() }
        guard let movie = try? movieBox(handle) else { return Info() }
        let data = movie.data
        var info = Info()
        var make: String?, model: String?
        for (_, text) in locationBoxes(data) where info.latitude == nil {
            if let text, let location = parseLocation(text) {
                info.latitude = location.0
                info.longitude = location.1
            }
        }
        for child in movieChildren(data) {
            if child.type == "udta" {
                for item in children(data, child.body) {
                    if item.type == "\u{A9}mak" { make = make ?? userText(data, item) }
                    if item.type == "\u{A9}mod" { model = model ?? userText(data, item) }
                }
            } else if child.type == "meta" {
                for (name, item) in keyedItems(data, child) {
                    if name.hasSuffix(".make") { make = make ?? itemText(data, item) }
                    if name.hasSuffix(".model") { model = model ?? itemText(data, item) }
                }
            }
        }
        let camera = [make, model].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        info.camera = camera.isEmpty ? nil : camera
        return info
    }

    /// Blanks only the location, in place.
    static func removeLocation(from url: URL) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        guard let movie = try movieBox(handle) else { return }
        var data = movie.data
        let targets = locationBoxes(data).map(\.box)
        guard !targets.isEmpty else { return }
        for target in targets {
            data.replaceSubrange((target.start + 4)..<(target.start + 8), with: Data("free".utf8))
            data.resetBytes(in: target.body)
        }
        try handle.seek(toOffset: movie.start)
        try handle.write(contentsOf: data)
    }

    /// Fields of the location and the camera, for any provider of movies.
    static func addFields(of url: URL, to data: inout ProviderData) {
        let info = info(of: url)
        if let camera = info.camera { data.add(ImageField.camera.spec(), .text(camera)) }
        if let coordinates = info.coordinates {
            data.add(ImageField.gps.spec(), .text(coordinates))
            data.add(.embeddedLocation, .text(FieldSpec.presentValue))
        }
    }
}

/// QuickTime movies have no tags TagLib can read, so all they offer is clearing.
struct QuickTimeProvider: MetadataProvider {
    let id = ProviderID.quickTime

    func supports(_ url: URL) -> Bool { ["mov", "qt"].contains(url.pathExtension.lowercased()) }

    func read(url: URL) throws -> ProviderData {
        var data = ProviderData()
        data.add(.embeddedMetadata, .text(FieldSpec.presentValue))
        MovieContainer.addFields(of: url, to: &data)
        return data
    }

    func write(url: URL, changes: [FieldKey: FieldValue?]) throws -> URL {
        if changes[.embeddedMetadata] != nil {
            try MovieContainer.removeMetadata(from: url)
        } else if changes[.embeddedLocation] != nil {
            try MovieContainer.removeLocation(from: url)
        }
        return url
    }
}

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

    private struct Header {
        let start: UInt64
        let size: UInt64
        let type: String
    }

    private static func header(in handle: FileHandle, at position: UInt64, limit: UInt64) throws -> Header? {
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

/// QuickTime movies have no tags TagLib can read, so all they offer is clearing.
struct QuickTimeProvider: MetadataProvider {
    let id = ProviderID.quickTime

    func supports(_ url: URL) -> Bool { ["mov", "qt"].contains(url.pathExtension.lowercased()) }

    func read(url: URL) throws -> ProviderData {
        var data = ProviderData()
        data.add(.embeddedMetadata, .text(FieldSpec.presentValue))
        return data
    }

    func write(url: URL, changes: [FieldKey: FieldValue?]) throws -> URL {
        if changes[.embeddedMetadata] != nil { try MovieContainer.removeMetadata(from: url) }
        return url
    }
}

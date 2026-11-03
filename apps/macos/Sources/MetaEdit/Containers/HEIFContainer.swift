import Foundation

/// Blanks metadata in a HEIC or HEIF file, where it lives in items next to the images. ImageIO keeps it when asked to
/// drop it. Every item is overwritten in place, so no offset changes and the image data stays as it is. The rotation
/// of the picture is a property of the image, not metadata, and stays too.
enum HEIFContainer {
    struct ParsingError: Error {}

    private static let metadataItemTypes: Set<String> = ["Exif", "mime", "uri "]

    private struct Box {
        let type: String
        let start: Int
        let body: Range<Int>
    }

    static func removingMetadata(from original: Data) throws -> Data {
        var data = Data(original)
        let top = try boxes(in: data, range: 0..<data.count)
        guard let meta = top.first(where: { $0.type == "meta" }), meta.body.count >= 4 else { throw ParsingError() }
        let children = try boxes(in: data, range: (meta.body.lowerBound + 4)..<meta.body.upperBound)

        var items: [UInt32: Int] = [:]
        if let info = children.first(where: { $0.type == "iinf" }) {
            items = try metadataItems(in: data, info)
        }
        if !items.isEmpty {
            guard let location = children.first(where: { $0.type == "iloc" }) else { throw ParsingError() }
            let storage = children.first { $0.type == "idat" }?.body.lowerBound
            for range in try extents(of: Set(items.keys), in: data, location, itemData: storage) {
                data.resetBytes(in: range)
            }
            // An unknown item type tells readers to skip the item, which now holds only zeros.
            for position in items.values { data.replaceSubrange(position..<(position + 4), with: Data("free".utf8)) }
        }
        // C2PA and XMP of other writers sit in top-level boxes.
        for box in top where box.type == "uuid" {
            data.replaceSubrange((box.start + 4)..<(box.start + 8), with: Data("free".utf8))
            data.resetBytes(in: box.body)
        }
        return data
    }

    private static func boxes(in data: Data, range: Range<Int>) throws -> [Box] {
        var result: [Box] = []
        var position = range.lowerBound
        while position + 8 <= range.upperBound {
            var size = UInt64(BigEndian.uint32(data, at: position))
            guard let type = String(data: data[(position + 4)..<(position + 8)], encoding: .isoLatin1) else { throw ParsingError() }
            var header = 8
            if size == 1 {
                guard position + 16 <= range.upperBound else { throw ParsingError() }
                size = BigEndian.uint64(data, at: position + 8)
                header = 16
            } else if size == 0 {
                size = UInt64(range.upperBound - position)
            }
            guard size >= UInt64(header), size <= UInt64(range.upperBound - position) else { throw ParsingError() }
            result.append(Box(type: type, start: position, body: (position + header)..<(position + Int(size))))
            position += Int(size)
        }
        return result
    }

    /// Metadata items by id, with the position of each one's type.
    private static func metadataItems(in data: Data, _ info: Box) throws -> [UInt32: Int] {
        guard info.body.count >= 6 else { throw ParsingError() }
        let headerLength = data[info.body.lowerBound] == 0 ? 6 : 8
        guard info.body.count >= headerLength else { throw ParsingError() }
        var result: [UInt32: Int] = [:]
        for entry in try boxes(in: data, range: (info.body.lowerBound + headerLength)..<info.body.upperBound) where entry.type == "infe" {
            guard entry.body.count >= 4 else { throw ParsingError() }
            let version = data[entry.body.lowerBound]
            // Versions before 2 have no item type and are not written for HEIF images.
            guard version == 2 || version == 3 else { continue }
            let idLength = version == 2 ? 2 : 4
            let typeAt = entry.body.lowerBound + 4 + idLength + 2
            guard typeAt + 4 <= entry.body.upperBound else { throw ParsingError() }
            let id = version == 2 ? UInt32(BigEndian.uint16(data, at: entry.body.lowerBound + 4)) : BigEndian.uint32(data, at: entry.body.lowerBound + 4)
            let type = String(data: data[typeAt..<(typeAt + 4)], encoding: .isoLatin1) ?? ""
            if metadataItemTypes.contains(type) { result[id] = typeAt }
        }
        return result
    }

    /// Where the given items are stored in the file, from the item location box.
    private static func extents(of ids: Set<UInt32>, in data: Data, _ location: Box, itemData: Int?) throws -> [Range<Int>] {
        var position = location.body.lowerBound
        let end = location.body.upperBound
        func number(_ size: Int) throws -> UInt64 {
            guard position + size <= end else { throw ParsingError() }
            defer { position += size }
            return (0..<size).reduce(UInt64(0)) { $0 << 8 | UInt64(data[position + $1]) }
        }
        let version = try number(1)
        _ = try number(3)
        let sizes = try number(1)
        let more = try number(1)
        let offsetSize = Int(sizes >> 4), lengthSize = Int(sizes & 0xF), baseSize = Int(more >> 4)
        let indexSize = version == 0 ? 0 : Int(more & 0xF)
        guard [0, 4, 8].contains(offsetSize), [0, 4, 8].contains(lengthSize), [0, 4, 8].contains(baseSize), [0, 4, 8].contains(indexSize) else {
            throw ParsingError()
        }
        let count = try number(version < 2 ? 2 : 4)
        var result: [Range<Int>] = []
        for _ in 0..<count {
            let id = UInt32(try number(version < 2 ? 2 : 4))
            let method = version == 0 ? 0 : try number(2) & 0xF
            _ = try number(2)
            let base = try number(baseSize)
            let extentCount = try number(2)
            for _ in 0..<extentCount {
                if indexSize > 0 { _ = try number(indexSize) }
                let offset = try number(offsetSize)
                let length = try number(lengthSize)
                guard ids.contains(id) else { continue }
                let origin: UInt64
                switch method {
                case 0: origin = base &+ offset
                case 1:
                    guard let itemData else { throw ParsingError() }
                    origin = UInt64(itemData) &+ base &+ offset
                default: throw ParsingError()
                }
                guard origin <= UInt64(data.count), length <= UInt64(data.count) - origin else { throw ParsingError() }
                result.append(Int(origin)..<(Int(origin) + Int(length)))
            }
        }
        return result
    }
}

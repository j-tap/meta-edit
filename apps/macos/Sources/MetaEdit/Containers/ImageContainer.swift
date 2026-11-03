import Foundation

/// The metadata blocks of a JPEG or PNG, read from the file itself. ImageIO shows Exif, IPTC and XMP but not
/// the rest: C2PA, comments, PNG text and unknown blocks. It also drops some of them when it writes.
struct ImageContainer: Sendable {
    enum Format: Sendable { case jpeg, png }

    /// A JPEG segment or a PNG chunk. A JUMBF box spread over several JPEG segments is one item.
    struct Item: Sendable {
        enum Role: Sendable {
            /// Needed to show the image correctly: tables, the colour profile, PNG header and data.
            case structural
            /// Text the user can edit: a JPEG comment or a PNG text chunk.
            case text(String)
            /// A record that can only be removed as a whole.
            case binary
            /// The XMP packet. ImageIO shows and writes its tags, so it has no field of its own.
            case xmpPacket
            /// A JUMBF box in a JPEG. `instance` tells boxes apart between segments.
            case jumbf(instance: UInt16)
        }

        /// JPEG marker or PNG chunk type.
        var kind: String
        var body: Data
        var role: Role
        /// Field name and key; nil for items without a field.
        var name: String?
    }

    /// Field name of the whole C2PA record.
    static let c2paName = "C2PA"

    /// Longest payload of one JPEG APP11 segment; the format allows up to 65517 bytes.
    private static let jumbfSegmentPayload = 65000
    private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    private static let jpegCommentName = "JPEG Comment"
    private static let xmpKeyword = "XML:com.adobe.xmp"
    /// PNG ancillary chunks that change how the image looks or animates; other ancillary chunks are metadata.
    private static let pngRenderingChunks: Set<String> = [
        "PLTE", "tRNS", "cHRM", "gAMA", "iCCP", "sBIT", "sRGB", "cICP", "mDCv", "cLLi", "bKGD", "hIST", "pHYs", "sPLT",
        "acTL", "fcTL", "fdAT", "iDOT",
    ]

    let format: Format
    private(set) var items: [Item]
    /// JPEG: everything from the first scan on. PNG: nothing.
    private(set) var tail: Data

    /// Nil when `data` is neither a JPEG nor a PNG, or is damaged.
    init?(_ data: Data) {
        let data = Data(data)
        if data.starts(with: [0xFF, 0xD8]) {
            guard let parsed = Self.parseJPEG(data) else { return nil }
            format = .jpeg
            items = parsed.items
            tail = parsed.tail
        } else if data.starts(with: Self.pngSignature) {
            guard let parsed = Self.parsePNG(data) else { return nil }
            format = .png
            items = parsed
            tail = Data()
        } else {
            return nil
        }
        assignNames()
    }

    // MARK: JPEG

    private static func parseJPEG(_ data: Data) -> (items: [Item], tail: Data)? {
        var items: [Item] = []
        /// Index in `items` of each JUMBF box that is still being put together.
        var boxes: [UInt16: Int] = [:]
        var position = 2
        while position + 1 < data.count {
            guard data[position] == 0xFF else { return nil }
            let marker = data[position + 1]
            if marker == 0xFF {
                position += 1
                continue
            }
            if marker == 0xDA { return (items, Data(data[position...])) }
            guard position + 4 <= data.count, marker != 0xD9 else { return nil }
            let length = Int(BigEndian.uint16(data, at: position + 2))
            guard length >= 2, position + 2 + length <= data.count else { return nil }
            let body = Data(data[(position + 4)..<(position + 2 + length)])
            position += 2 + length

            if marker == 0xEB, body.count >= 16, body.starts(with: [0x4A, 0x50]) {
                let instance = BigEndian.uint16(body, at: 2)
                let sequence = BigEndian.uint32(body, at: 4)
                let box = Data(body[8...])
                if sequence > 1, let index = boxes[instance] {
                    // Every further segment repeats the box header.
                    let header = BigEndian.uint32(box, at: 0) == 1 ? 16 : 8
                    guard box.count >= header else { return nil }
                    items[index].body.append(box[header...])
                } else {
                    boxes[instance] = items.count
                    items.append(Item(kind: hex(marker), body: box, role: .jumbf(instance: instance)))
                }
                continue
            }
            items.append(Item(kind: hex(marker), body: body, role: jpegRole(marker, body)))
        }
        return nil
    }

    private static func hex(_ marker: UInt8) -> String { String(format: "%02X", marker) }

    private static func jpegRole(_ marker: UInt8, _ body: Data) -> Item.Role {
        func has(_ prefix: String) -> Bool { body.starts(with: Data(prefix.utf8)) }
        switch marker {
        case 0xE0: return has("JFXX") ? .binary : .structural
        case 0xE1: return has("http://ns.adobe.com/xap/1.0/\0") ? .xmpPacket : .binary
        case 0xE2: return has("ICC_PROFILE\0") || has("MPF\0") ? .structural : .binary
        case 0xEE: return has("Adobe") ? .structural : .binary
        case 0xE3...0xED, 0xEF: return .binary
        case 0xFE: return .text(String(data: body, encoding: .utf8) ?? String(data: body, encoding: .isoLatin1) ?? "")
        default: return .structural
        }
    }

    private static func jpegBlockName(_ item: Item) -> String {
        if case .jumbf = item.role { return "JPEG JUMBF" }
        func has(_ prefix: String) -> Bool { item.body.starts(with: Data(prefix.utf8)) }
        switch item.kind {
        case "E0": return "JPEG JFXX thumbnail"
        case "E1":
            if has("Exif\0\0") { return "JPEG Exif" }
            if has("http://ns.adobe.com/xmp/extension/\0") { return "JPEG Extended XMP" }
            return "JPEG APP1"
        case "ED": return "JPEG Photoshop IPTC"
        default:
            let number = (UInt8(item.kind, radix: 16) ?? 0xE0) - 0xE0
            return "JPEG APP\(number)"
        }
    }

    // MARK: PNG

    private static func parsePNG(_ data: Data) -> [Item]? {
        var items: [Item] = []
        var position = pngSignature.count
        while position + 12 <= data.count {
            let length = Int(BigEndian.uint32(data, at: position))
            guard length <= data.count - position - 12,
                  let type = String(bytes: data[(position + 4)..<(position + 8)], encoding: .isoLatin1) else { return nil }
            let body = Data(data[(position + 8)..<(position + 8 + length)])
            items.append(Item(kind: type, body: body, role: pngRole(type, body)))
            position += 12 + length
            // Anything after the end chunk is not part of the image.
            if type == "IEND" { return items }
        }
        return nil
    }

    private static func pngRole(_ type: String, _ body: Data) -> Item.Role {
        switch type {
        case "tEXt", "zTXt", "iTXt":
            guard let text = pngText(type, body) else { return .binary }
            return text.keyword == xmpKeyword ? .xmpPacket : .text(text.value)
        case "caBX", "eXIf", "tIME":
            return .binary
        default:
            // The case of the first letter marks a chunk as critical.
            let isCritical = type.first?.isUppercase == true
            return isCritical || pngRenderingChunks.contains(type) ? .structural : .binary
        }
    }

    private static func pngText(_ type: String, _ body: Data) -> (keyword: String, value: String)? {
        guard let separator = body.firstIndex(of: 0),
              let keyword = String(data: body[..<separator], encoding: .isoLatin1) else { return nil }
        let rest = body[(separator + 1)...]
        switch type {
        case "tEXt":
            return String(data: rest, encoding: .isoLatin1).map { (keyword, $0) }
        case "zTXt":
            return inflate(rest.dropFirst()).flatMap { String(data: $0, encoding: .isoLatin1) }.map { (keyword, $0) }
        default:
            // Flag, method, language and translated keyword come before the text.
            guard rest.count >= 2 else { return nil }
            let isCompressed = rest[rest.startIndex] != 0
            var fields = rest.dropFirst(2)
            for _ in 0..<2 {
                guard let end = fields.firstIndex(of: 0) else { return nil }
                fields = fields[(end + 1)...]
            }
            let bytes = isCompressed ? inflate(fields) : Data(fields)
            return bytes.flatMap { String(data: $0, encoding: .utf8) }.map { (keyword, $0) }
        }
    }

    /// Unpacks zlib data: the two header bytes, then raw deflate, which is what Foundation expects.
    private static func inflate(_ data: Data) -> Data? {
        guard data.count > 2 else { return nil }
        return try? (Data(data.dropFirst(2)) as NSData).decompressed(using: .zlib) as Data
    }

    private static func pngKeyword(_ item: Item) -> String? {
        item.body.firstIndex(of: 0).flatMap { String(data: item.body[..<$0], encoding: .isoLatin1) }
    }

    // MARK: Fields

    /// Gives every item with a field its name; repeated names get a number, so each one has a key of its own.
    private mutating func assignNames() {
        var seen: [String: Int] = [:]
        for index in items.indices {
            guard let base = baseName(of: items[index]) else {
                items[index].name = nil
                continue
            }
            seen[base, default: 0] += 1
            items[index].name = seen[base] == 1 ? base : "\(base) \(seen[base]!)"
        }
    }

    private func baseName(of item: Item) -> String? {
        switch (format, item.role) {
        case (_, .structural), (_, .xmpPacket): return nil
        case (.jpeg, .text): return Self.jpegCommentName
        case (.jpeg, .jumbf), (.jpeg, .binary):
            if case .jumbf = item.role, C2PAStore(item.body) != nil { return Self.c2paName }
            return Self.jpegBlockName(item)
        case (.png, .text): return "PNG \(Self.pngKeyword(item) ?? item.kind)"
        case (.png, _):
            if item.kind == "caBX", C2PAStore(item.body) != nil { return Self.c2paName }
            return "PNG \(item.kind)"
        }
    }

    var c2paStore: C2PAStore? { items.first { $0.name == Self.c2paName }.flatMap { C2PAStore($0.body) } }

    // MARK: Changing

    /// Puts back blocks ImageIO dropped while writing this file. Exif, IPTC and XMP it writes itself.
    mutating func restoreBlocks(from original: ImageContainer) {
        let present = Set(items.compactMap(\.name))
        let lost = original.items.filter { item in
            guard let name = item.name, !present.contains(name) else { return false }
            return !["JPEG Exif", "JPEG Photoshop IPTC", "JPEG Extended XMP", "PNG eXIf"].contains(name)
        }
        insert(lost)
    }

    /// Adds items where metadata belongs: JPEG after the APP blocks, PNG right after the header.
    private mutating func insert(_ new: [Item]) {
        let index: Int
        switch format {
        case .jpeg:
            index = items.firstIndex { !$0.kind.hasPrefix("E") && $0.kind != "FE" } ?? items.count
        case .png:
            index = items.firstIndex { $0.kind == "IHDR" }.map { $0 + 1 } ?? 0
        }
        items.insert(contentsOf: new, at: index)
    }

    /// Replaces the text of the item called `name`, or removes the item when `value` is nil.
    mutating func apply(_ value: FieldValue?, toItemNamed name: String) {
        guard let index = items.firstIndex(where: { $0.name == name }) else { return }
        guard let value, !value.isEmpty else {
            items.remove(at: index)
            return
        }
        guard case .text = items[index].role else { return }
        let text = value.strings.joined(separator: FieldValue.separator)
        switch format {
        case .jpeg:
            items[index].body = Data(text.utf8)
        case .png:
            let keyword = Self.pngKeyword(items[index]) ?? ""
            var body = Data(keyword.utf8)
            if let latin1 = text.data(using: .isoLatin1) {
                items[index].kind = "tEXt"
                body.append(0)
                body.append(latin1)
            } else {
                items[index].kind = "iTXt"
                // Separator, no compression, method, empty language and empty translated keyword.
                body.append(contentsOf: [0, 0, 0, 0, 0])
                body.append(Data(text.utf8))
            }
            items[index].body = body
        }
        items[index].role = .text(text)
    }

    mutating func setC2PAStore(_ store: C2PAStore) {
        guard let index = items.firstIndex(where: { $0.name == Self.c2paName }) else { return }
        items[index].body = store.serialized
    }

    /// Removes the location from the Exif block, where ImageIO keeps it in a PNG even when asked to drop it.
    mutating func removeLocationFromExif() {
        for index in items.indices where items[index].name == "PNG eXIf" {
            if let cleaned = Self.removingGPS(fromTIFF: items[index].body) { items[index].body = cleaned }
        }
    }

    /// The TIFF block without its GPS directory: the values are zeroed and the entry pointing to them dropped.
    static func removingGPS(fromTIFF source: Data) -> Data? {
        var data = Data(source)
        guard data.count >= 8 else { return nil }
        let isLittle = data[0] == 0x49
        func read16(_ at: Int) -> Int {
            isLittle ? Int(data[at]) | Int(data[at + 1]) << 8 : Int(data[at]) << 8 | Int(data[at + 1])
        }
        func read32(_ at: Int) -> Int {
            isLittle ? (0..<4).reduce(0) { $0 | Int(data[at + $1]) << (8 * $1) } : (0..<4).reduce(0) { $0 << 8 | Int(data[at + $1]) }
        }
        let directory = read32(4)
        guard directory + 2 <= data.count else { return nil }
        let count = read16(directory)
        let entries = directory + 2
        let end = entries + count * 12
        guard end + 4 <= data.count else { return nil }
        guard let position = (0..<count).map({ entries + $0 * 12 }).first(where: { read16($0) == 0x8825 }) else { return data }

        let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8]
        let gps = read32(position + 8)
        if gps + 2 <= data.count {
            let gpsCount = read16(gps)
            let gpsEnd = gps + 2 + gpsCount * 12
            if gpsEnd + 4 <= data.count {
                for index in 0..<gpsCount {
                    let entry = gps + 2 + index * 12
                    let length = (sizes[read16(entry + 2)] ?? 1) * read32(entry + 4)
                    let offset = read32(entry + 8)
                    if length > 4, offset >= 0, length <= data.count, offset <= data.count - length {
                        data.resetBytes(in: offset..<(offset + length))
                    }
                }
                data.resetBytes(in: gps..<(gpsEnd + 4))
            }
        }
        // Later entries move up; the block keeps its size, so no other offset changes.
        let after = data[(position + 12)..<(end + 4)]
        data.replaceSubrange(position..<(end - 12 + 4), with: Data(after))
        data.resetBytes(in: (end - 12 + 4)..<(end + 4))
        if isLittle {
            data[directory] = UInt8((count - 1) & 0xFF)
            data[directory + 1] = UInt8((count - 1) >> 8)
        } else {
            data[directory] = UInt8((count - 1) >> 8)
            data[directory + 1] = UInt8((count - 1) & 0xFF)
        }
        return data
    }

    /// Everything but what the image needs to look the same. Keeps the orientation, or the picture would turn.
    mutating func removeAllMetadata(orientation: Int) {
        items.removeAll { item in
            if case .structural = item.role { return item.kind == "E2" && item.body.starts(with: Data("MPF\0".utf8)) }
            return true
        }
        for index in items.indices where items[index].kind == "E0" && items[index].body.count > 14 {
            // A JFIF thumbnail follows the 14 bytes of the header; it shows the original picture.
            var header = Data(items[index].body.prefix(14))
            header[12] = 0
            header[13] = 0
            items[index].body = header
        }
        if format == .jpeg { truncateAfterImageEnd() }
        guard orientation != 1 else { return }
        let tiff = Self.orientationTIFF(orientation)
        switch format {
        case .jpeg:
            insert([Item(kind: "E1", body: Data("Exif\0\0".utf8) + tiff, role: .binary)])
        case .png:
            insert([Item(kind: "eXIf", body: tiff, role: .binary)])
        }
    }

    /// Drops what follows the image, such as the other pictures of an MPF file, which carry metadata of their own.
    private mutating func truncateAfterImageEnd() {
        var position = tail.startIndex
        while position + 1 < tail.endIndex {
            if tail[position] == 0xFF, tail[position + 1] == 0xD9 {
                tail = Data(tail[...(position + 1)])
                return
            }
            position += 1
        }
    }

    /// A little-endian TIFF block with one tag: the orientation.
    private static func orientationTIFF(_ orientation: Int) -> Data {
        Data([0x49, 0x49, 0x2A, 0, 8, 0, 0, 0, 1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0, UInt8(clamping: orientation), 0, 0, 0, 0, 0, 0, 0])
    }

    // MARK: Writing

    var serialized: Data {
        var output = Data()
        switch format {
        case .jpeg:
            output.append(contentsOf: [0xFF, 0xD8])
            for item in items {
                if case .jumbf(let instance) = item.role {
                    appendJUMBF(item.body, instance: instance, to: &output)
                } else {
                    Self.appendSegment(UInt8(item.kind, radix: 16) ?? 0xFE, item.body, to: &output)
                }
            }
            output.append(tail)
        case .png:
            output.append(Self.pngSignature)
            for item in items {
                BigEndian.append(UInt32(item.body.count), to: &output)
                let typed = Data(item.kind.utf8) + item.body
                output.append(typed)
                BigEndian.append(Self.crc32(typed), to: &output)
            }
        }
        return output
    }

    private static func appendSegment(_ marker: UInt8, _ body: Data, to output: inout Data) {
        output.append(contentsOf: [0xFF, marker])
        BigEndian.append(UInt16(body.count + 2), to: &output)
        output.append(body)
    }

    private func appendJUMBF(_ box: Data, instance: UInt16, to output: inout Data) {
        let headerLength = box.count >= 8 && BigEndian.uint32(box, at: 0) == 1 ? 16 : 8
        guard box.count >= headerLength else { return }
        let header = box.prefix(headerLength)
        var payload = box.dropFirst(headerLength)
        var sequence: UInt32 = 1
        repeat {
            var body = Data([0x4A, 0x50])
            BigEndian.append(instance, to: &body)
            BigEndian.append(sequence, to: &body)
            body.append(header)
            body.append(payload.prefix(Self.jumbfSegmentPayload))
            Self.appendSegment(0xEB, body, to: &output)
            payload = payload.dropFirst(Self.jumbfSegmentPayload)
            sequence += 1
        } while !payload.isEmpty
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(0xFFFF_FFFF as UInt32) { crcTable[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
    }
}

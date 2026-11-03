import Foundation

/// A box of the JUMBF format (ISO/IEC 19566-5), the container of C2PA. A `jumb` superbox holds other boxes,
/// starting with its `jumd` description; any other box is opaque bytes.
struct JUMBFBox: Sendable {
    struct ParsingError: Error {}

    private static let maximumDepth = 32

    var type: String
    var payload: Data
    /// The boxes inside a superbox; nil for any other box.
    var children: [JUMBFBox]?

    static func parse(_ data: Data) throws -> [JUMBFBox] {
        try parse(Data(data), depth: 0)
    }

    private static func parse(_ data: Data, depth: Int) throws -> [JUMBFBox] {
        guard depth < maximumDepth else { throw ParsingError() }
        var boxes: [JUMBFBox] = []
        var position = data.startIndex
        while position < data.endIndex {
            guard data.endIndex - position >= 8 else { throw ParsingError() }
            var length = UInt64(BigEndian.uint32(data, at: position))
            guard let type = String(bytes: data[(position + 4)..<(position + 8)], encoding: .isoLatin1) else { throw ParsingError() }
            var headerLength = 8
            if length == 1 {
                guard data.endIndex - position >= 16 else { throw ParsingError() }
                length = BigEndian.uint64(data, at: position + 8)
                headerLength = 16
            } else if length == 0 {
                length = UInt64(data.endIndex - position)
            }
            guard length >= UInt64(headerLength), length <= UInt64(data.endIndex - position) else { throw ParsingError() }
            let end = position + Int(length)
            let payload = Data(data[(position + headerLength)..<end])
            let children = type == "jumb" ? try parse(payload, depth: depth + 1) : nil
            boxes.append(JUMBFBox(type: type, payload: children == nil ? payload : Data(), children: children))
            position = end
        }
        return boxes
    }

    var serialized: Data {
        var body = payload
        if let children { body = children.reduce(into: Data()) { $0.append($1.serialized) } }
        var output = Data()
        BigEndian.append(UInt32(body.count + 8), to: &output)
        output.append(contentsOf: type.utf8)
        output.append(body)
        return output
    }

    /// The label in a superbox description: 16 bytes of type, 1 byte of flags, then the label if flag 2 is set.
    var label: String? {
        guard let description = children?.first(where: { $0.type == "jumd" })?.payload, description.count > 17 else { return nil }
        let flags = description[description.startIndex + 16]
        guard flags & 0x02 != 0 else { return nil }
        let text = description[(description.startIndex + 17)...].prefix { $0 != 0 }
        return String(bytes: text, encoding: .utf8)
    }
}

/// Reads and writes big-endian integers in Data with any start index.
enum BigEndian {
    static func uint16(_ data: Data, at index: Int) -> UInt16 {
        UInt16(data[index]) << 8 | UInt16(data[index + 1])
    }

    static func uint32(_ data: Data, at index: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(data[index + $1]) }
    }

    static func uint64(_ data: Data, at index: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 << 8 | UInt64(data[index + $1]) }
    }

    static func append(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    static func append(_ value: UInt32, to data: inout Data) {
        for shift in stride(from: 24, through: 0, by: -8) { data.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
    }
}

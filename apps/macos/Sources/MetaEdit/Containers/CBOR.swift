import Foundation

/// A CBOR value (RFC 8949). C2PA stores its claims and assertions in this format.
/// Values keep their exact form, such as the width of a float, so an edit changes only what was edited.
indirect enum CBOR: Sendable {
    struct Entry: Sendable {
        var key: CBOR
        var value: CBOR
    }

    case unsigned(UInt64)
    /// The value is -1 - n.
    case negative(UInt64)
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map([Entry])
    case tagged(UInt64, CBOR)
    case bool(Bool)
    case null
    case undefined
    case simple(UInt8)
    case float16(UInt16)
    case float32(Float)
    case float64(Double)

    struct DecodingError: Error {}

    /// Hostile files must not exhaust the stack.
    private static let maximumDepth = 64

    // MARK: Decoding

    static func decode(_ data: Data) throws -> CBOR {
        var reader = Reader(bytes: [UInt8](data))
        let value = try reader.value(depth: 0)
        guard reader.isAtEnd else { throw DecodingError() }
        return value
    }

    private struct Reader {
        let bytes: [UInt8]
        var position = 0

        var isAtEnd: Bool { position == bytes.count }

        mutating func byte() throws -> UInt8 {
            guard position < bytes.count else { throw DecodingError() }
            defer { position += 1 }
            return bytes[position]
        }

        mutating func big(_ count: Int) throws -> UInt64 {
            var result: UInt64 = 0
            for _ in 0..<count { result = result << 8 | UInt64(try byte()) }
            return result
        }

        /// The argument of an item; nil means indefinite length.
        mutating func argument(_ info: UInt8) throws -> UInt64? {
            switch info {
            case 0..<24: return UInt64(info)
            case 24: return try big(1)
            case 25: return try big(2)
            case 26: return try big(4)
            case 27: return try big(8)
            case 31: return nil
            default: throw DecodingError()
            }
        }

        mutating func take(_ count: UInt64) throws -> ArraySlice<UInt8> {
            guard count <= UInt64(bytes.count - position) else { throw DecodingError() }
            defer { position += Int(count) }
            return bytes[position..<(position + Int(count))]
        }

        var nextIsBreak: Bool { position < bytes.count && bytes[position] == 0xFF }

        /// The bytes of a string, joining the chunks of an indefinite one.
        mutating func stringBytes(major: UInt8, length: UInt64?) throws -> [UInt8] {
            if let length { return Array(try take(length)) }
            var result: [UInt8] = []
            while !nextIsBreak {
                let head = try byte()
                guard head >> 5 == major, let chunk = try argument(head & 0x1F) else { throw DecodingError() }
                result += try take(chunk)
            }
            position += 1
            return result
        }

        mutating func value(depth: Int) throws -> CBOR {
            guard depth < CBOR.maximumDepth else { throw DecodingError() }
            let head = try byte()
            let major = head >> 5
            let info = head & 0x1F
            if major == 7 { return try simple(info) }
            let argument = try argument(info)
            switch major {
            case 0, 1:
                guard let argument else { throw DecodingError() }
                return major == 0 ? .unsigned(argument) : .negative(argument)
            case 2:
                return .bytes(Data(try stringBytes(major: 2, length: argument)))
            case 3:
                guard let text = String(bytes: try stringBytes(major: 3, length: argument), encoding: .utf8) else { throw DecodingError() }
                return .text(text)
            case 4:
                var items: [CBOR] = []
                if let argument {
                    guard argument <= UInt64(bytes.count - position) else { throw DecodingError() }
                    for _ in 0..<argument { items.append(try value(depth: depth + 1)) }
                } else {
                    while !nextIsBreak { items.append(try value(depth: depth + 1)) }
                    position += 1
                }
                return .array(items)
            case 5:
                var entries: [Entry] = []
                if let argument {
                    guard argument <= UInt64(bytes.count - position) else { throw DecodingError() }
                    for _ in 0..<argument {
                        let key = try value(depth: depth + 1)
                        entries.append(Entry(key: key, value: try value(depth: depth + 1)))
                    }
                } else {
                    while !nextIsBreak {
                        let key = try value(depth: depth + 1)
                        entries.append(Entry(key: key, value: try value(depth: depth + 1)))
                    }
                    position += 1
                }
                return .map(entries)
            default:
                guard let argument else { throw DecodingError() }
                return .tagged(argument, try value(depth: depth + 1))
            }
        }

        mutating func simple(_ info: UInt8) throws -> CBOR {
            switch info {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 22: return .null
            case 23: return .undefined
            case 24: return .simple(try byte())
            case 25: return .float16(UInt16(try big(2)))
            case 26: return .float32(Float(bitPattern: UInt32(try big(4))))
            case 27: return .float64(Double(bitPattern: try big(8)))
            case 0..<20: return .simple(info)
            default: throw DecodingError()
            }
        }
    }

    // MARK: Encoding

    var encoded: Data {
        var output = Data()
        encode(to: &output)
        return output
    }

    private static func head(_ major: UInt8, _ argument: UInt64, to output: inout Data) {
        let top = major << 5
        switch argument {
        case 0..<24:
            output.append(top | UInt8(argument))
        case 24...0xFF:
            output.append(top | 24)
            output.append(UInt8(argument))
        case 0x100...0xFFFF:
            output.append(top | 25)
            big(argument, 2, to: &output)
        case 0x10000...0xFFFF_FFFF:
            output.append(top | 26)
            big(argument, 4, to: &output)
        default:
            output.append(top | 27)
            big(argument, 8, to: &output)
        }
    }

    private static func big(_ value: UInt64, _ count: Int, to output: inout Data) {
        for index in (0..<count).reversed() { output.append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
    }

    private func encode(to output: inout Data) {
        switch self {
        case .unsigned(let value): Self.head(0, value, to: &output)
        case .negative(let value): Self.head(1, value, to: &output)
        case .bytes(let value):
            Self.head(2, UInt64(value.count), to: &output)
            output.append(value)
        case .text(let value):
            let utf8 = Data(value.utf8)
            Self.head(3, UInt64(utf8.count), to: &output)
            output.append(utf8)
        case .array(let items):
            Self.head(4, UInt64(items.count), to: &output)
            items.forEach { $0.encode(to: &output) }
        case .map(let entries):
            Self.head(5, UInt64(entries.count), to: &output)
            for entry in entries {
                entry.key.encode(to: &output)
                entry.value.encode(to: &output)
            }
        case .tagged(let tag, let value):
            Self.head(6, tag, to: &output)
            value.encode(to: &output)
        case .bool(let value): output.append(value ? 0xF5 : 0xF4)
        case .null: output.append(0xF6)
        case .undefined: output.append(0xF7)
        case .simple(let value):
            if value < 24 {
                output.append(0xE0 | value)
            } else {
                output.append(0xF8)
                output.append(value)
            }
        case .float16(let bits):
            output.append(0xF9)
            Self.big(UInt64(bits), 2, to: &output)
        case .float32(let value):
            output.append(0xFA)
            Self.big(UInt64(value.bitPattern), 4, to: &output)
        case .float64(let value):
            output.append(0xFB)
            Self.big(value.bitPattern, 8, to: &output)
        }
    }

    // MARK: JSON

    /// JSON assertions are edited through the same tree. Keys are sorted, so field names stay stable.
    init?(json: Any) {
        switch json {
        case let dictionary as [String: Any]:
            var entries: [Entry] = []
            for key in dictionary.keys.sorted() {
                guard let value = dictionary[key], let converted = CBOR(json: value) else { return nil }
                entries.append(Entry(key: .text(key), value: converted))
            }
            self = .map(entries)
        case let array as [Any]:
            var items: [CBOR] = []
            for value in array {
                guard let converted = CBOR(json: value) else { return nil }
                items.append(converted)
            }
            self = .array(items)
        case let string as String:
            self = .text(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if CFNumberIsFloatType(number) {
                self = .float64(number.doubleValue)
            } else if number.int64Value < 0 {
                self = .negative(UInt64(-1 - number.int64Value))
            } else {
                self = .unsigned(number.uint64Value)
            }
        case is NSNull:
            self = .null
        default:
            return nil
        }
    }

    /// Nil when the value has no JSON form, such as bytes.
    var jsonObject: Any? {
        switch self {
        case .text(let value): return value
        case .unsigned(let value): return value
        case .negative(let value): return value < UInt64(Int64.max) ? -1 - Int64(value) : nil
        case .bool(let value): return value
        case .null: return NSNull()
        case .float32(let value): return Double(value)
        case .float64(let value): return value
        case .array(let items):
            let converted = items.compactMap(\.jsonObject)
            return converted.count == items.count ? converted : nil
        case .map(let entries):
            var dictionary: [String: Any] = [:]
            for entry in entries {
                guard case .text(let key) = entry.key, let value = entry.value.jsonObject else { return nil }
                dictionary[key] = value
            }
            return dictionary
        default:
            return nil
        }
    }
}

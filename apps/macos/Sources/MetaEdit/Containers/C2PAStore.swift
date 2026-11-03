import Foundation

/// The C2PA manifest store of a file: its readable values as fields, and edits to them.
/// See "Content Credentials" in docs/metadata-schema.md.
struct C2PAStore: Sendable {
    struct Leaf: Sendable {
        /// Field label and key, such as `c2pa.actions.v2: actions[0].softwareAgent.name`.
        let label: String
        let kind: FieldKind
        let value: FieldValue
    }

    /// Superbox label of the store, the first box of what JPEG and PNG embed.
    static let storeLabel = "c2pa"

    private var root: JUMBFBox

    /// Nil unless `data` is a manifest store.
    init?(_ data: Data) {
        guard let boxes = try? JUMBFBox.parse(data), let root = boxes.first, root.label == Self.storeLabel else { return nil }
        self.root = root
    }

    var serialized: Data { root.serialized }

    /// References and hashes that describe the record itself; changing them only corrupts it.
    private static let hiddenClaimKeys: Set<String> = ["assertions", "created_assertions", "gathered_assertions", "redacted_assertions", "signature"]

    private static func isHashAssertion(_ label: String) -> Bool { label.hasPrefix("c2pa.hash.") }

    // MARK: Walking the store

    /// Calls `body` for every box with values: its position, the prefix of its field labels and the content box.
    /// The active manifest, the last one in the store, comes first and has no prefix.
    private func forEachContent(_ body: (_ path: [Int], _ prefix: String, _ isClaim: Bool, _ content: JUMBFBox) throws -> Void) rethrows {
        let children = root.children ?? []
        let manifests = children.indices.filter { children[$0].type == "jumb" }
        for (number, manifestIndex) in manifests.reversed().enumerated() {
            let manifestLabel = number == 0 ? "" : "#\(number + 1) "
            let parts = children[manifestIndex].children ?? []
            for partIndex in parts.indices where parts[partIndex].type == "jumb" {
                let part = parts[partIndex]
                guard let label = part.label else { continue }
                if label == "c2pa.assertions" {
                    let assertions = part.children ?? []
                    for assertionIndex in assertions.indices where assertions[assertionIndex].type == "jumb" {
                        let assertion = assertions[assertionIndex]
                        guard let name = assertion.label, !Self.isHashAssertion(name) else { continue }
                        try visit(assertion, path: [manifestIndex, partIndex, assertionIndex], prefix: "\(manifestLabel)\(name): ", isClaim: false, body)
                    }
                } else if label.hasPrefix("c2pa.claim") {
                    try visit(part, path: [manifestIndex, partIndex], prefix: "\(manifestLabel)\(label): ", isClaim: true, body)
                }
            }
        }
    }

    private func visit(_ box: JUMBFBox, path: [Int], prefix: String, isClaim: Bool,
                       _ body: ([Int], String, Bool, JUMBFBox) throws -> Void) rethrows {
        let children = box.children ?? []
        guard let index = children.firstIndex(where: { $0.type == "cbor" || $0.type == "json" }) else { return }
        try body(path + [index], prefix, isClaim, children[index])
    }

    private static func decode(_ box: JUMBFBox) -> CBOR? {
        if box.type == "cbor" { return try? CBOR.decode(box.payload) }
        return (try? JSONSerialization.jsonObject(with: box.payload)).flatMap { CBOR(json: $0) }
    }

    private static func encode(_ value: CBOR, type: String) throws -> Data {
        if type == "cbor" { return value.encoded }
        guard let object = value.jsonObject else { throw JUMBFBox.ParsingError() }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])
    }

    private static func keyText(_ key: CBOR) -> String? {
        switch key {
        case .text(let text): return text
        case .unsigned(let value): return "\(value)"
        case .negative(let value): return "-\(value &+ 1)"
        default: return nil
        }
    }

    private static func join(_ path: String, _ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }

    // MARK: Reading

    var leaves: [Leaf] {
        var result: [Leaf] = []
        forEachContent { _, prefix, isClaim, box in
            guard let value = Self.decode(box) else { return }
            Self.collect(value, path: "", prefix: prefix, isClaim: isClaim, into: &result)
        }
        return result
    }

    private static func collect(_ value: CBOR, path: String, prefix: String, isClaim: Bool, into result: inout [Leaf]) {
        func add(_ kind: FieldKind, _ strings: [String]) {
            if let field = FieldValue(strings: strings, kind: kind) {
                result.append(Leaf(label: prefix + path, kind: kind, value: field))
            }
        }
        switch value {
        case .text(let text): add(text.contains("\n") ? .multiline : .text, [text])
        case .unsigned(let number): add(.integer, ["\(number)"])
        case .negative(let number) where number < UInt64(Int64.max): add(.integer, ["\(-1 - Int64(number))"])
        case .bool(let flag): add(.boolean, [flag ? "true" : "false"])
        case .float32(let number): add(.text, ["\(number)"])
        case .float64(let number): add(.text, ["\(number)"])
        case .tagged(_, let inner): collect(inner, path: path, prefix: prefix, isClaim: isClaim, into: &result)
        case .array(let items):
            for (index, item) in items.enumerated() {
                collect(item, path: "\(path)[\(index)]", prefix: prefix, isClaim: isClaim, into: &result)
            }
        case .map(let entries):
            for entry in entries {
                guard let key = keyText(entry.key) else { continue }
                if isClaim, path.isEmpty, hiddenClaimKeys.contains(key) { continue }
                collect(entry.value, path: join(path, key), prefix: prefix, isClaim: isClaim, into: &result)
            }
        default:
            break
        }
    }

    // MARK: Editing

    /// Applies changes by field label; a nil value removes the value. Boxes without changes keep their bytes.
    mutating func apply(_ changes: [String: FieldValue?]) throws {
        var updates: [(path: [Int], payload: Data)] = []
        try forEachContent { path, prefix, _, box in
            guard changes.keys.contains(where: { $0.hasPrefix(prefix) }), let value = Self.decode(box) else { return }
            var changed = false
            let result = try Self.transform(value, path: "", prefix: prefix, changes: changes, changed: &changed)
            guard changed else { return }
            updates.append((path, try Self.encode(result ?? .map([]), type: box.type)))
        }
        for update in updates { Self.replacePayload(of: &root, path: update.path[...], with: update.payload) }
    }

    private static func replacePayload(of box: inout JUMBFBox, path: ArraySlice<Int>, with payload: Data) {
        guard let index = path.first else {
            box.payload = payload
            return
        }
        replacePayload(of: &box.children![index], path: path.dropFirst(), with: payload)
    }

    /// The value after the changes; nil when it was removed or nothing is left inside it.
    private static func transform(_ value: CBOR, path: String, prefix: String, changes: [String: FieldValue?], changed: inout Bool) throws -> CBOR? {
        switch value {
        case .tagged(let tag, let inner):
            return try transform(inner, path: path, prefix: prefix, changes: changes, changed: &changed).map { .tagged(tag, $0) }
        case .array(let items):
            var kept: [CBOR] = []
            for (index, item) in items.enumerated() {
                if let result = try transform(item, path: "\(path)[\(index)]", prefix: prefix, changes: changes, changed: &changed) { kept.append(result) }
            }
            return kept.isEmpty && !items.isEmpty ? nil : .array(kept)
        case .map(let entries):
            var kept: [CBOR.Entry] = []
            for entry in entries {
                guard let key = keyText(entry.key) else {
                    kept.append(entry)
                    continue
                }
                if let result = try transform(entry.value, path: join(path, key), prefix: prefix, changes: changes, changed: &changed) {
                    kept.append(CBOR.Entry(key: entry.key, value: result))
                }
            }
            return kept.isEmpty && !entries.isEmpty ? nil : .map(kept)
        default:
            let label = prefix + path
            guard let change = changes[label] else { return value }
            changed = true
            guard let change else { return nil }
            return try replacement(for: value, with: change, label: label)
        }
    }

    /// The new value keeps the type of the old one.
    private static func replacement(for value: CBOR, with change: FieldValue, label: String) throws -> CBOR {
        let text = change.strings.joined(separator: FieldValue.separator)
        let invalid = MetadataError(tr("Invalid value for %@", label))
        switch value {
        case .bool:
            guard case .bool(let flag) = change else { throw invalid }
            return .bool(flag)
        case .unsigned, .negative:
            if let number = UInt64(text) { return .unsigned(number) }
            guard let number = Int64(text) else { throw invalid }
            return .negative(UInt64(-1 - number))
        case .float32, .float64, .float16:
            guard let number = Double(text) else { throw invalid }
            return .float64(number)
        default:
            return .text(text)
        }
    }
}

import Foundation

/// A pattern such as `{artist} - {title}` that turns tags into a file name and back.
/// See "Names and tags" in docs/metadata-schema.md.
struct NamePattern {
    static let tokens: [(name: String, field: GeneralField)] = [
        ("artist", .artist), ("title", .title), ("album", .album), ("albumArtist", .albumArtist),
        ("track", .track), ("disc", .disc), ("year", .date), ("genre", .genre),
    ]

    private enum Part {
        case literal(String)
        case token(GeneralField)
    }

    private let parts: [Part]

    init(_ text: String) {
        var parts: [Part] = []
        var rest = Substring(text)
        while let match = rest.firstMatch(of: /\{(\w+)\}/) {
            if !rest[..<match.range.lowerBound].isEmpty { parts.append(.literal(String(rest[..<match.range.lowerBound]))) }
            if let token = Self.tokens.first(where: { $0.name == String(match.1) }) {
                parts.append(.token(token.field))
            } else {
                parts.append(.literal(String(match.0)))
            }
            rest = rest[match.range.upperBound...]
        }
        if !rest.isEmpty { parts.append(.literal(String(rest))) }
        self.parts = parts
    }

    private var hasTokens: Bool { parts.contains { if case .token = $0 { return true } else { return false } } }

    /// The name without extension; nil when a value is missing.
    func name(from value: (GeneralField) -> String?) -> String? {
        guard hasTokens else { return nil }
        var result = ""
        for part in parts {
            switch part {
            case .literal(let text):
                result += text
            case .token(let field):
                guard let text = value(field).map({ Self.fileText($0, for: field) }), !text.isEmpty else { return nil }
                result += text
            }
        }
        return result.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func fileText(_ value: String, for field: GeneralField) -> String {
        switch field {
        case .track, .disc:
            let number = value.split(separator: "/").first.map(String.init) ?? value
            return field == .track && number.count == 1 ? "0" + number : number
        case .date:
            return String(value.prefix(4))
        default:
            return value
        }
    }

    /// The values a name holds; nil when it does not match.
    func values(from name: String) -> [GeneralField: String]? {
        guard hasTokens else { return nil }
        var pattern = "^"
        var fields: [GeneralField] = []
        for part in parts {
            switch part {
            case .literal(let text):
                pattern += NSRegularExpression.escapedPattern(for: text)
            case .token(let field):
                pattern += "(.+?)"
                fields.append(field)
            }
        }
        pattern += "$"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { return nil }
        var result: [GeneralField: String] = [:]
        for (index, field) in fields.enumerated() {
            guard let range = Range(match.range(at: index + 1), in: name) else { return nil }
            result[field] = name[range].trimmingCharacters(in: .whitespaces)
        }
        return result
    }
}

/// What the Names and Tags dialog would do to one file.
@MainActor
struct NameChange: Identifiable {
    enum Problem { case missingValue, noMatch, nameTaken }

    let id: UUID
    let file: FileItem
    var newName: String?
    var tags: [GeneralField: String] = [:]
    var problem: Problem?

    init(file: FileItem) {
        id = file.id
        self.file = file
    }

    static func renames(_ files: [FileItem], pattern: NamePattern) -> [NameChange] {
        var used = Set<String>()
        return files.map { file in
            var change = NameChange(file: file)
            let stem = pattern.name { field in file.currentValue(for: field.key)?.displayText }
            guard let stem, !stem.isEmpty else {
                change.problem = .missingValue
                return change
            }
            let name = file.url.pathExtension.isEmpty ? stem : "\(stem).\(file.url.pathExtension)"
            let destination = file.url.deletingLastPathComponent().appendingPathComponent(name)
            let isItself = name.lowercased() == file.name.lowercased()
            if !used.insert(destination.path.lowercased()).inserted
                || (!isItself && FileManager.default.fileExists(atPath: destination.path)) {
                change.problem = .nameTaken
            }
            change.newName = name
            return change
        }
    }

    static func tagging(_ files: [FileItem], pattern: NamePattern) -> [NameChange] {
        files.map { file in
            var change = NameChange(file: file)
            let stem = file.url.deletingPathExtension().lastPathComponent
            guard let values = pattern.values(from: stem) else {
                change.problem = .noMatch
                return change
            }
            change.tags = values.filter { file.spec(for: $0.key.key)?.writable == true }
            if change.tags.isEmpty { change.problem = .noMatch }
            return change
        }
    }

    func apply() {
        guard problem == nil else { return }
        if let newName, newName != file.name { file.stage(.text(newName), for: FileField.name.key) }
        for (field, value) in tags { file.stage(.text(value), for: field.key) }
    }
}

/// Moves dates by a fixed time and keeps how they are written. See "Shifting dates" in docs/metadata-schema.md.
enum DateShift {
    /// Every field of a file that holds the moment the picture was taken.
    private static let keys: [FieldKey] = [
        GeneralField.date.key, .xmp("exif:DateTimeOriginal"), .xmp("exif:DateTimeDigitized"),
        .xmp("xmp:CreateDate"), .xmp("photoshop:DateCreated"),
    ]

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }()

    /// Nil for text that has no time, such as a year alone.
    static func shifted(_ text: String, by seconds: Int) -> String? {
        guard let match = text.firstMatch(of: /^(\d{4})([-:])(\d{2})[-:](\d{2})([T ])(\d{2}):(\d{2})(?::(\d{2}))?(.*)$/),
              let year = Int(match.1), let month = Int(match.3), let day = Int(match.4),
              let hour = Int(match.6), let minute = Int(match.7) else { return nil }
        let second = match.8.flatMap { Int($0) } ?? 0
        let parts = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: parts), let moved = calendar.date(byAdding: .second, value: seconds, to: date) else { return nil }
        let new = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: moved)
        guard let newYear = new.year, let newMonth = new.month, let newDay = new.day,
              let newHour = new.hour, let newMinute = new.minute, let newSecond = new.second else { return nil }
        let separator = match.2
        var result = String(format: "%04d%@%02d%@%02d%@%02d:%02d", newYear, String(separator), newMonth, String(separator), newDay, String(match.5), newHour, newMinute)
        if match.8 != nil { result += String(format: ":%02d", newSecond) }
        return result + match.9
    }

    /// The date a file shows now, to preview the shift.
    @MainActor
    static func currentDate(of file: FileItem) -> String? {
        guard isShiftable(file) else { return nil }
        return file.currentValue(for: GeneralField.date.key)?.displayText
    }

    /// Songs have release dates, not a moment of shooting.
    @MainActor
    private static func isShiftable(_ file: FileItem) -> Bool {
        guard let owner = file.owners[GeneralField.date.key] else { return false }
        return owner == .imageIO || file.spec(for: GeneralField.date.key)?.label == "Date"
    }

    @MainActor
    static func canShift(_ file: FileItem) -> Bool {
        currentDate(of: file).flatMap { shifted($0, by: 0) } != nil
    }

    @MainActor
    static func apply(to file: FileItem, by seconds: Int) {
        guard canShift(file) else { return }
        for key in keys {
            guard file.spec(for: key)?.writable == true, let text = file.currentValue(for: key)?.displayText,
                  let moved = shifted(text, by: seconds) else { continue }
            file.stage(.text(moved), for: key)
        }
    }
}

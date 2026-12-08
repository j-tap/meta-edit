import Foundation
import PDFKit

/// Properties of PDF, Office and OpenDocument files. See "Document group" in docs/metadata-schema.md.
struct DocumentProvider: MetadataProvider {
    let id = ProviderID.document

    private static let officeExtensions: Set<String> = ["docx", "docm", "dotx", "xlsx", "xlsm", "xltx", "pptx", "pptm", "potx"]
    private static let openDocumentExtensions: Set<String> = ["odt", "ods", "odp", "odg"]

    func supports(_ url: URL) -> Bool {
        let name = url.pathExtension.lowercased()
        return name == "pdf" || Self.officeExtensions.contains(name) || Self.openDocumentExtensions.contains(name)
    }

    private func isPDF(_ url: URL) -> Bool { url.pathExtension.lowercased() == "pdf" }

    func read(url: URL) throws -> ProviderData {
        let found: [DocumentField: String]
        let canWrite: Bool
        if isPDF(url) {
            guard let document = PDFDocument(url: url) else { throw MetadataError(tr("Could not change the document %@", url.lastPathComponent)) }
            found = Self.pdfValues(document)
            canWrite = !document.isEncrypted
        } else {
            found = try PackagedProperties(url: url).values
            canWrite = true
        }
        var data = ProviderData()
        for field in DocumentField.allCases {
            // Only PDF has a producer. Office and OpenDocument files keep nothing like it, so they get no such field,
            // and a producer set for several files at once only goes to the PDFs.
            if field == .producer, !isPDF(url) { continue }
            let isEditable = field.isEditable || field == .producer
            data.add(field.spec(writable: canWrite && isEditable), found[field].map(FieldValue.text))
        }
        if canWrite { data.add(.embeddedMetadata, .text(FieldSpec.presentValue)) }
        return data
    }

    func write(url: URL, changes: [FieldKey: FieldValue?]) throws -> URL {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".metaedit-\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let clears = changes[.embeddedMetadata] != nil
        var edits: [DocumentField: String?] = [:]
        for case (.document(let field), let value) in changes.map({ ($0.key, $0.value) }) where !clears {
            edits[field] = .some(value?.strings.joined(separator: FieldValue.separator))
        }
        if isPDF(url) {
            try writePDF(url: url, clears: clears, edits: edits, to: temporary)
        } else {
            try FileManager.default.copyItem(at: url, to: temporary)
            var properties = try PackagedProperties(url: temporary)
            if clears { try properties.clear() }
            try properties.set(edits)
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        return url
    }

    // MARK: PDF

    private static let pdfAttributes: [(DocumentField, PDFDocumentAttribute)] = [
        (.title, .titleAttribute), (.author, .authorAttribute), (.subject, .subjectAttribute),
        (.creatorTool, .creatorAttribute), (.producer, .producerAttribute),
    ]

    private static func pdfValues(_ document: PDFDocument) -> [DocumentField: String] {
        let attributes = document.documentAttributes ?? [:]
        var result: [DocumentField: String] = [:]
        for (field, attribute) in pdfAttributes {
            if let text = attributes[attribute] as? String, !text.isEmpty { result[field] = text }
        }
        if let keywords = attributes[PDFDocumentAttribute.keywordsAttribute] as? [String], !keywords.isEmpty {
            result[.keywords] = keywords.joined(separator: ", ")
        } else if let keywords = attributes[PDFDocumentAttribute.keywordsAttribute] as? String, !keywords.isEmpty {
            result[.keywords] = keywords
        }
        if let date = attributes[PDFDocumentAttribute.creationDateAttribute] as? Date { result[.created] = date.formatted(.iso8601) }
        if let date = attributes[PDFDocumentAttribute.modificationDateAttribute] as? Date { result[.modified] = date.formatted(.iso8601) }
        return result
    }

    private func writePDF(url: URL, clears: Bool, edits: [DocumentField: String?], to temporary: URL) throws {
        let failure = MetadataError(tr("Could not change the document %@", url.lastPathComponent))
        guard let document = PDFDocument(url: url), !document.isEncrypted else { throw failure }
        let pageCount = document.pageCount
        var attributes = clears ? [:] : (document.documentAttributes ?? [:])
        for (field, value) in edits {
            guard let attribute = Self.pdfAttributes.first(where: { $0.0 == field })?.1 ?? (field == .keywords ? .keywordsAttribute : nil) else { continue }
            attributes[attribute] = value ?? nil
        }
        document.documentAttributes = attributes
        guard document.write(to: temporary), let written = PDFDocument(url: temporary), written.pageCount == pageCount else { throw failure }
        if !clears, let producer = edits[.producer] {
            // PDFKit on macOS 26 replaces the producer with its own when it writes, so the producer is set again by
            // an incremental update: a new information dictionary appended after the file PDFKit wrote.
            var values = written.documentAttributes ?? [:]
            values[PDFDocumentAttribute.producerAttribute] = producer ?? nil
            var bytes = try Data(contentsOf: temporary)
            guard Self.appendInformation(values, to: &bytes) else { throw failure }
            try bytes.write(to: temporary)
            guard let updated = PDFDocument(url: temporary), updated.pageCount == pageCount,
                  Self.pdfValues(updated)[.producer] == producer.flatMap({ $0.isEmpty ? nil : $0 }) else { throw failure }
        }
        if clears {
            let left = Self.pdfValues(written)
            let isClean = [DocumentField.title, .author, .subject, .keywords, .creatorTool].allSatisfy { left[$0] == nil }
            var bytes = try Data(contentsOf: temporary)
            Self.blankMetadataStreams(in: &bytes)
            guard isClean, !bytes.contains(Data("xmpmeta".utf8)) else {
                throw MetadataError(tr("Could not remove all metadata from %@. The file was not changed.", url.lastPathComponent))
            }
            try bytes.write(to: temporary)
            guard PDFDocument(url: temporary)?.pageCount == pageCount else { throw failure }
        }
    }

    /// Appends an incremental update that replaces the information dictionary, as PDF 1.7 section 7.5.6 describes:
    /// one new object, a cross-reference section for it and a trailer that points back to the previous one.
    /// Returns false for a file whose trailer it cannot read; then nothing is appended.
    private static func appendInformation(_ values: [AnyHashable: Any], to data: inout Data) -> Bool {
        let text = String(decoding: data.suffix(4096), as: UTF8.self)
        func last(_ pattern: String) -> Substring? {
            guard let regex = try? Regex(pattern) else { return nil }
            return text.matches(of: regex).last?.output[1].substring
        }
        guard let previous = last(#"startxref\s+(\d+)"#), let size = last(#"/Size\s+(\d+)"#).flatMap({ Int($0) }),
              let root = last(#"/Root\s+(\d+\s+\d+\s+R)"#) else { return false }
        let id = last(#"(/ID\s*\[[^\]]*\])"#).map { " \($0)" } ?? ""
        var entries = ""
        for (key, value) in values {
            guard let key = (key as? PDFDocumentAttribute)?.rawValue ?? key as? String else { continue }
            if let date = value as? Date {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(identifier: "UTC")
                formatter.dateFormat = "yyyyMMddHHmmss"
                entries += " /\(key) (D:\(formatter.string(from: date))Z)"
            } else {
                let string = (value as? [String])?.joined(separator: ", ") ?? (value as? String)
                guard let string, !string.isEmpty else { continue }
                // UTF-16 with a byte order mark, written as hex, holds any text without escaping.
                let hex = ([0xFE, 0xFF] + Array(string.utf16).flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
                    .map { String(format: "%02X", $0) }.joined()
                entries += " /\(key) <\(hex)>"
            }
        }
        if data.last != 0x0A { data.append(0x0A) }
        let objectOffset = data.count
        data.append(Data("\(size) 0 obj\n<<\(entries) >>\nendobj\n".utf8))
        let xrefOffset = data.count
        let update = "xref\n\(size) 1\n\(String(format: "%010d", objectOffset)) 00000 n \n"
            + "trailer\n<< /Size \(size + 1) /Root \(root) /Info \(size) 0 R /Prev \(previous)\(id) >>\n"
            + "startxref\n\(xrefOffset)\n%%EOF\n"
        data.append(Data(update.utf8))
        return true
    }

    /// Overwrites XMP streams with spaces. PDFKit keeps them when it writes a document. A stream may hold any bytes,
    /// so the object keeps its length and no offset in the file changes. Being outside the document dictionary, such
    /// streams are never hidden inside compressed object streams.
    private static func blankMetadataStreams(in data: inout Data) {
        let nearby = 1024
        for marker in ["/Type /Metadata", "/Type/Metadata"] {
            var position = data.startIndex
            while let found = data.range(of: Data(marker.utf8), in: position..<data.endIndex) {
                position = found.upperBound
                let window = found.upperBound..<min(found.upperBound + nearby, data.endIndex)
                guard let start = data.range(of: Data("stream".utf8), in: window),
                      let end = data.range(of: Data("endstream".utf8), in: start.upperBound..<data.endIndex) else { continue }
                data.replaceSubrange(start.upperBound..<end.lowerBound, with: Data(repeating: 0x20, count: end.lowerBound - start.upperBound))
                position = end.upperBound
            }
        }
    }
}

/// The properties inside an Office or OpenDocument file, which is a ZIP archive of XML files.
struct PackagedProperties {
    private static let corePath = "docProps/core.xml"
    private static let appPath = "docProps/app.xml"
    private static let customPath = "docProps/custom.xml"
    private static let relationshipsPath = "_rels/.rels"
    private static let contentTypesPath = "[Content_Types].xml"
    private static let metaPath = "meta.xml"

    private static let emptyCore = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:dcmitype="http://purl.org/dc/dcmitype/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"></cp:coreProperties>
    """
    private static let emptyApp = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties"></Properties>
    """
    private static let emptyMeta = """
    <?xml version="1.0" encoding="UTF-8"?>
    <office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:meta="urn:oasis:names:tc:opendocument:xmlns:meta:1.0" office:version="1.2"><office:meta></office:meta></office:document-meta>
    """

    /// Tag of each field, per kind of file; the end tag of the container comes after the last property.
    private static let officeTags: [(DocumentField, String)] = [
        (.title, "dc:title"), (.author, "dc:creator"), (.subject, "dc:subject"), (.keywords, "cp:keywords"),
        (.lastModifiedBy, "cp:lastModifiedBy"), (.created, "dcterms:created"), (.modified, "dcterms:modified"),
    ]
    private static let officeAppTags: [(DocumentField, String)] = [(.company, "Company"), (.creatorTool, "Application")]
    private static let openDocumentTags: [(DocumentField, String)] = [
        (.title, "dc:title"), (.author, "meta:initial-creator"), (.subject, "dc:subject"), (.keywords, "meta:keyword"),
        (.lastModifiedBy, "dc:creator"), (.creatorTool, "meta:generator"), (.created, "meta:creation-date"), (.modified, "dc:date"),
    ]

    private let url: URL
    private let isOffice: Bool
    private var xml: String
    private var appXML: String

    init(url: URL) throws {
        self.url = url
        // Throws for a file that only has the name of an archive.
        _ = try ZipArchive.list(url)
        let core = try ZipArchive.read(Self.corePath, from: url)
        let types = try ZipArchive.read(Self.contentTypesPath, from: url)
        isOffice = core != nil || types != nil
        if isOffice {
            xml = String(decoding: core ?? Data(Self.emptyCore.utf8), as: UTF8.self)
            appXML = String(decoding: try ZipArchive.read(Self.appPath, from: url) ?? Data(), as: UTF8.self)
        } else {
            xml = String(decoding: try ZipArchive.read(Self.metaPath, from: url) ?? Data(Self.emptyMeta.utf8), as: UTF8.self)
            appXML = ""
        }
    }

    var values: [DocumentField: String] {
        var result: [DocumentField: String] = [:]
        for (field, tag) in isOffice ? Self.officeTags : Self.openDocumentTags {
            if let value = Self.value(of: tag, in: xml) { result[field] = value }
        }
        for (field, tag) in isOffice ? Self.officeAppTags : [] {
            if let value = Self.value(of: tag, in: appXML) { result[field] = value }
        }
        return result
    }

    private static func pattern(_ tag: String) -> String { "<\(tag)(\\s[^>]*)?>([\\s\\S]*?)</\(tag)>|<\(tag)(\\s[^>]*)?/>" }

    private static func value(of tag: String, in xml: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern(tag)),
              let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              let range = Range(match.range(at: 2), in: xml) else { return nil }
        let text = xml[range]
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Empties the properties in the archive. What cannot be emptied, because readers expect a format, is deleted.
    mutating func clear() throws {
        if isOffice {
            xml = Self.emptyCore
            appXML = Self.emptyApp
            let entries = try ZipArchive.list(url)
            let removed = entries.filter { $0 == Self.customPath || $0.hasPrefix("docProps/thumbnail") }
            var files = [Self.corePath: Data(xml.utf8), Self.appPath: Data(appXML.utf8)]
            if !removed.isEmpty {
                if let relationships = try ZipArchive.read(Self.relationshipsPath, from: url) {
                    files[Self.relationshipsPath] = Data(Self.removing(removed, from: String(decoding: relationships, as: UTF8.self), element: "Relationship", attribute: "Target").utf8)
                }
                if let types = try ZipArchive.read(Self.contentTypesPath, from: url) {
                    files[Self.contentTypesPath] = Data(Self.removing(removed, from: String(decoding: types, as: UTF8.self), element: "Override", attribute: "PartName").utf8)
                }
            }
            try ZipArchive.update(url, replacing: files, removing: removed)
        } else {
            xml = Self.emptyMeta
            try ZipArchive.update(url, replacing: [Self.metaPath: Data(xml.utf8)], removing: [])
        }
    }

    private static func removing(_ paths: [String], from xml: String, element: String, attribute: String) -> String {
        paths.reduce(xml) { result, path in
            let pattern = "<\(element)\\b[^>]*\(attribute)=\"/?\(NSRegularExpression.escapedPattern(for: path))\"[^>]*/>"
            return result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
    }

    /// Sets or removes editable properties in the archive.
    mutating func set(_ edits: [DocumentField: String?]) throws {
        guard !edits.isEmpty else { return }
        let failure = MetadataError(tr("Could not change the document %@", url.lastPathComponent))
        let tags = isOffice ? Self.officeTags : Self.openDocumentTags
        var appEdits = edits.filter { edit in isOffice && Self.officeAppTags.contains { $0.0 == edit.key } }
        // Removing a value from a package without app.xml needs no new part.
        if appXML.isEmpty, appEdits.values.allSatisfy({ ($0 ?? "").isEmpty }) { appEdits = [:] }
        for (field, value) in edits {
            guard let tag = tags.first(where: { $0.0 == field })?.1 else { continue }
            guard Self.replace(tag, with: value, in: &xml, container: isOffice ? "</cp:coreProperties>" : "</office:meta>") else { throw failure }
        }
        var files: [String: Data] = [:]
        if edits.keys.contains(where: { field in !(isOffice && Self.officeAppTags.contains { $0.0 == field }) }) { files[isOffice ? Self.corePath : Self.metaPath] = Data(xml.utf8) }
        if !appEdits.isEmpty {
            let isNew = appXML.isEmpty
            if isNew { appXML = Self.emptyApp }
            for (field, value) in appEdits {
                guard let tag = Self.officeAppTags.first(where: { $0.0 == field })?.1 else { continue }
                guard Self.replace(tag, with: value, in: &appXML, container: "</Properties>") else { throw failure }
            }
            files[Self.appPath] = Data(appXML.utf8)
            if isNew { try addAppPart(to: &files) }
        }
        guard !files.isEmpty else { return }
        try ZipArchive.update(url, replacing: files, removing: [])
    }

    /// Removes the element and, for a value that is not empty, puts a new one before the end tag of the container.
    private static func replace(_ tag: String, with value: String?, in xml: inout String, container: String) -> Bool {
        xml = xml.replacingOccurrences(of: pattern(tag), with: "", options: .regularExpression)
        guard let value, !value.isEmpty else { return true }
        guard let end = xml.range(of: container) else { return false }
        xml.insert(contentsOf: "<\(tag)>\(escape(value))</\(tag)>", at: end.lowerBound)
        return true
    }

    /// A new app.xml is only read by Office when the package lists it among its relationships and content types.
    private func addAppPart(to files: inout [String: Data]) throws {
        let failure = MetadataError(tr("Could not change the document %@", url.lastPathComponent))
        guard let relationships = try ZipArchive.read(Self.relationshipsPath, from: url),
              let types = try ZipArchive.read(Self.contentTypesPath, from: url) else { throw failure }
        var relationshipsXML = String(decoding: relationships, as: UTF8.self)
        var typesXML = String(decoding: types, as: UTF8.self)
        if !relationshipsXML.contains(Self.appPath) {
            let relationship = #"<Relationship Id="rIdMetaEditApp" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>"#
            guard let end = relationshipsXML.range(of: "</Relationships>") else { throw failure }
            relationshipsXML.insert(contentsOf: relationship, at: end.lowerBound)
        }
        if !typesXML.contains("/\(Self.appPath)") {
            let override = #"<Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>"#
            guard let end = typesXML.range(of: "</Types>") else { throw failure }
            typesXML.insert(contentsOf: override, at: end.lowerBound)
        }
        files[Self.relationshipsPath] = Data(relationshipsXML.utf8)
        files[Self.contentTypesPath] = Data(typesXML.utf8)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Reads and updates entries of a ZIP archive with the zip tools every Mac has.
enum ZipArchive {
    private static let unzip = "/usr/bin/unzip"
    private static let zip = "/usr/bin/zip"

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String], in directory: URL? = nil) throws -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    /// Nil when the archive has no such entry.
    static func read(_ entry: String, from archive: URL) throws -> Data? {
        // Square brackets are wildcards for unzip, and [Content_Types].xml has them.
        let pattern = entry.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        let result = try run(unzip, ["-p", archive.path, pattern])
        return result.status == 0 ? result.output : nil
    }

    static func list(_ archive: URL) throws -> [String] {
        let result = try run(unzip, ["-Z1", archive.path])
        guard result.status == 0 else { throw MetadataError(tr("Could not change the document %@", archive.lastPathComponent)) }
        return String(decoding: result.output, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// Entries keep their place in the archive; OpenDocument requires its first entry to stay first.
    static func update(_ archive: URL, replacing files: [String: Data], removing removed: [String]) throws {
        let failure = MetadataError(tr("Could not change the document %@", archive.lastPathComponent))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("metaedit-zip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (path, data) in files {
            let file = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        if !files.isEmpty {
            // No wildcards here: zip takes these paths literally from the working directory with -nw.
            guard try run(zip, ["-q", "-X", "-nw", archive.path] + files.keys.sorted(), in: directory).status == 0 else { throw failure }
        }
        if !removed.isEmpty {
            guard try run(zip, ["-q", "-d", archive.path] + removed).status == 0 else { throw failure }
        }
        guard try run(unzip, ["-tqq", archive.path]).status == 0 else { throw failure }
    }
}

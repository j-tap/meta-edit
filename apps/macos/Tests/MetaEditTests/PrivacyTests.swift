import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import PDFKit
import Testing
@testable import MetaEdit

/// C2PA, blocks ImageIO does not show, Clear All Metadata and previews.
/// Results are checked with ExifTool when it is installed, because it reads the files independently of the app.
@Suite(.serialized)
@MainActor
final class PrivacyTests {
    private let tempDir: URL
    private static let softwareAgent = "c2pa.actions.v2: actions[0].softwareAgent.name"
    private static let generator = "c2pa.claim.v2: claim_generator_info[0].name"
    private static let author = "stds.schema-org.CreativeWork: author[0].name"

    init() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("metaedit-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func copy(_ name: String, as newName: String? = nil) throws -> URL {
        let destination = tempDir.appendingPathComponent(newName ?? name)
        try FileManager.default.copyItem(at: ProviderTests.fixtures.appendingPathComponent(name), to: destination)
        return destination
    }

    private func load(_ url: URL) -> FileItem {
        let item = FileItem(url: url)
        item.load()
        return item
    }

    private func save(_ item: FileItem) async throws {
        try await item.save(preserveModificationDate: true, onlyWhereEmpty: [])
    }

    // MARK: Synthetic files

    private func box(_ type: String, _ payload: Data) -> Data {
        var data = Data()
        BigEndian.append(UInt32(payload.count + 8), to: &data)
        return data + Data(type.utf8) + payload
    }

    private func superbox(_ label: String, _ children: [Data]) -> Data {
        // Type, flags with "label present" and "requestable", the label.
        let description = Data(repeating: 0x11, count: 16) + Data([0x03]) + Data(label.utf8) + Data([0])
        return box("jumb", box("jumd", description) + children.reduce(Data(), +))
    }

    private func text(_ string: String) -> CBOR { .text(string) }

    private func map(_ entries: [(String, CBOR)]) -> CBOR {
        .map(entries.map { CBOR.Entry(key: .text($0.0), value: $0.1) })
    }

    /// A manifest store shaped like the ones OpenAI and Google write. `padding` makes it larger than a JPEG segment.
    private func store(padding: Int = 0) throws -> Data {
        let actions = map([("actions", .array([map([
            ("action", text("c2pa.created")),
            ("softwareAgent", map([("name", text("gpt-image")), ("version", text("2.0"))])),
            ("digitalSourceType", text("http://cv.iptc.org/newscodes/digitalsourcetype/trainedAlgorithmicMedia")),
            ("when", .tagged(0, text("2026-08-01T16:26:16Z"))),
        ])]))])
        let hash = map([("name", text("jumbf manifest")), ("hash", .bytes(Data(repeating: 7, count: 32)))])
        let claim = map([
            ("claim_generator_info", .array([map([("name", text("OpenAI Media Service API"))])])),
            ("instanceID", text("xmp:iid:1")),
            ("signature", text("self#jumbf=c2pa.signature")),
            ("assertions", .array([map([("url", text("self#jumbf=c2pa.assertions/c2pa.actions.v2"))])])),
            ("pad", .bytes(Data(repeating: 9, count: padding))),
        ])
        let creativeWork = try JSONSerialization.data(withJSONObject: ["author": [["name": "Private Person"]]])
        return superbox("c2pa", [superbox("urn:uuid:1", [
            superbox("c2pa.assertions", [
                superbox("c2pa.actions.v2", [box("cbor", actions.encoded)]),
                superbox("c2pa.hash.data", [box("cbor", hash.encoded)]),
                superbox("stds.schema-org.CreativeWork", [box("json", creativeWork)]),
            ]),
            superbox("c2pa.claim.v2", [box("cbor", claim.encoded)]),
            superbox("c2pa.signature", [box("cbor", Data([0x40]))]),
        ])])
    }

    private func signedJPEG(padding: Int = 0, comment: String? = nil) throws -> URL {
        var image = try Data(contentsOf: ProviderTests.fixtures.appendingPathComponent("sample.jpg"))
        var addition = Data()
        let jumbf = try store(padding: padding)
        var payload = jumbf.dropFirst(8)
        var sequence: UInt32 = 1
        repeat {
            var body = Data([0x4A, 0x50, 0, 1])
            BigEndian.append(sequence, to: &body)
            body.append(jumbf.prefix(8))
            body.append(payload.prefix(60000))
            addition.append(contentsOf: [0xFF, 0xEB])
            BigEndian.append(UInt16(body.count + 2), to: &addition)
            addition.append(body)
            payload = payload.dropFirst(60000)
            sequence += 1
        } while !payload.isEmpty
        if let comment {
            addition.append(contentsOf: [0xFF, 0xFE])
            BigEndian.append(UInt16(comment.utf8.count + 2), to: &addition)
            addition.append(Data(comment.utf8))
        }
        image.insert(contentsOf: addition, at: 2)
        let url = tempDir.appendingPathComponent("signed-\(UUID().uuidString.prefix(6)).jpg")
        try image.write(to: url)
        return url
    }

    private func pngChunk(_ type: String, _ body: Data) -> Data {
        var data = Data()
        BigEndian.append(UInt32(body.count), to: &data)
        let typed = Data(type.utf8) + body
        data.append(typed)
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in typed {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
        }
        BigEndian.append(~crc, to: &data)
        return data
    }

    /// `sample.png` with chunks added right after the header.
    private func png(adding chunks: Data) throws -> URL {
        var image = try Data(contentsOf: ProviderTests.fixtures.appendingPathComponent("sample.png"))
        image.insert(contentsOf: chunks, at: 33)
        let url = tempDir.appendingPathComponent("png-\(UUID().uuidString.prefix(6)).png")
        try image.write(to: url)
        return url
    }

    private func signedPNG() throws -> URL {
        try png(adding: pngChunk("caBX", try store()))
    }

    // MARK: ExifTool

    private static let exifTool = ["/opt/homebrew/bin/exiftool", "/usr/local/bin/exiftool"].first { FileManager.default.isExecutableFile(atPath: $0) }

    /// `Group:Tag = value` lines ExifTool sees, without what describes the file rather than its content.
    private func exifTags(_ url: URL) throws -> [String]? {
        guard let tool = Self.exifTool else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-a", "-G1", "-s", "-u", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init)
            .filter { !$0.hasPrefix("[ExifTool]") && !$0.hasPrefix("[System]") && !$0.hasPrefix("[File]") && !$0.hasPrefix("[Composite]") }
    }

    private func runExifTool(_ arguments: [String], _ url: URL) throws -> Bool {
        guard let tool = Self.exifTool else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-q", "-overwrite_original"] + arguments + [url.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private static let privateTerms = [
        "SecretCam", "SN123", "55.75", "55 deg", "37 deg", "Private Person", "hello comment", "secret text",
        "2019:01:02", "2019-01-02", "Secret Title", "gpt-image", "OpenAI", "Moscow",
    ]

    private func leaks(in tags: [String]) -> [String] {
        tags.filter { line in Self.privateTerms.contains { line.localizedCaseInsensitiveContains($0) } }
    }

    private func pixels(_ url: URL) throws -> Data {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return try #require(image.dataProvider?.data) as Data
    }

    // MARK: CBOR and JUMBF

    @Test func cborKeepsTheFormOfValues() throws {
        let value: CBOR = .array([
            .unsigned(1), .unsigned(70000), .negative(9), .bool(true), .null, .undefined,
            .float16(0x3E00), .float32(1.5), .float64(2.25), .bytes(Data([1, 2])), .text("привет"),
            .tagged(0, .text("2026")), map([("a", .array([]))]),
        ])
        let encoded = value.encoded
        #expect(try CBOR.decode(encoded).encoded == encoded)
    }

    @Test func cborReadsIndefiniteLengths() throws {
        // [_ "ab" as chunks, {_ "k": 1}]
        let data = Data([0x82, 0x7F, 0x61, 0x61, 0x61, 0x62, 0xFF, 0xBF, 0x61, 0x6B, 0x01, 0xFF])
        guard case .array(let items) = try CBOR.decode(data), case .text("ab") = items[0], case .map(let entries) = items[1] else {
            Issue.record("wrong structure")
            return
        }
        #expect(entries.count == 1)
    }

    @Test func damagedDataIsRefusedWithoutCrashing() throws {
        #expect(throws: (any Error).self) { try CBOR.decode(Data([0x9B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])) }
        #expect(throws: (any Error).self) { try CBOR.decode(Data(repeating: 0x81, count: 200_000)) }
        #expect(throws: (any Error).self) { try CBOR.decode(Data([0x7A, 0xFF, 0xFF, 0xFF, 0xFF])) }
        #expect(throws: (any Error).self) { try JUMBFBox.parse(Data([0, 0, 0, 200, 0x6A, 0x75, 0x6D, 0x62])) }
        #expect(C2PAStore(Data([1, 2, 3])) == nil)
        // A valid store cut at every length must never crash the parser.
        let whole = try store()
        for length in stride(from: 0, to: whole.count, by: 7) { _ = C2PAStore(whole.prefix(length))?.leaves }
        let jpeg = try Data(contentsOf: signedJPEG())
        for length in stride(from: 0, to: min(jpeg.count, 3000), by: 11) { _ = ImageContainer(jpeg.prefix(length))?.serialized }
        let png = try Data(contentsOf: signedPNG())
        for length in stride(from: 0, to: min(png.count, 3000), by: 11) { _ = ImageContainer(png.prefix(length))?.serialized }
    }

    // MARK: Reading C2PA

    @Test func c2paValuesAreFieldsForJPEGAndPNG() throws {
        for url in [try signedJPEG(), try signedPNG()] {
            let item = load(url)
            #expect(item.hasContentCredentials)
            #expect(item.values[.c2pa(Self.softwareAgent)] == .text("gpt-image"))
            #expect(item.values[.c2pa(Self.generator)] == .text("OpenAI Media Service API"))
            #expect(item.values[.c2pa(Self.author)] == .text("Private Person"))
            #expect(item.values[.c2pa("c2pa.actions.v2: actions[0].digitalSourceType")]?.displayText.hasSuffix("trainedAlgorithmicMedia") == true)
            #expect(item.values[.c2pa("c2pa.actions.v2: actions[0].when")] == .text("2026-08-01T16:26:16Z"))
            let labels = item.specs.compactMap { spec -> String? in
                if case .c2pa(let label) = spec.key { return label }
                return nil
            }
            #expect(!labels.contains { $0.contains("hash") || $0.contains("signature") || $0.contains("assertions[") || $0.contains("pad") })
            #expect(item.spec(for: .c2pa(Self.softwareAgent))?.group == .credentials)
        }
    }

    @Test func aRecordOverSeveralJPEGSegmentsIsReadWhole() throws {
        let item = load(try signedJPEG(padding: 200_000))
        #expect(item.values[.c2pa(Self.generator)] == .text("OpenAI Media Service API"))
    }

    // MARK: Editing C2PA

    @Test func editingAC2PAValueKeepsTheRestOfTheFile() async throws {
        for url in [try signedJPEG(padding: 130_000), try signedPNG()] {
            let before = try pixels(url)
            let item = load(url)
            item.stage(.text("Мой редактор"), for: .c2pa(Self.softwareAgent))
            #expect(item.stagedChangesBreakSignature)
            try await save(item)
            let reread = load(url)
            #expect(reread.values[.c2pa(Self.softwareAgent)] == .text("Мой редактор"))
            #expect(reread.values[.c2pa(Self.generator)] == .text("OpenAI Media Service API"))
            #expect(reread.values[.c2pa(Self.author)] == .text("Private Person"))
            #expect(try pixels(url) == before)
            if let tags = try exifTags(url) {
                #expect(tags.contains { $0.contains("Мой редактор") }, "\(tags)")
            }
        }
    }

    @Test func removingAC2PAValueDropsWhatBecomesEmpty() async throws {
        let url = try signedPNG()
        let item = load(url)
        item.stage(nil, for: .c2pa(Self.author))
        item.stage(nil, for: .c2pa(Self.softwareAgent))
        try await save(item)
        let reread = load(url)
        #expect(reread.values[.c2pa(Self.author)] == nil)
        #expect(reread.values[.c2pa(Self.softwareAgent)] == nil)
        #expect(reread.values[.c2pa("c2pa.actions.v2: actions[0].softwareAgent.version")] == .text("2.0"))
        #expect(reread.hasContentCredentials)
    }

    @Test func integersKeepTheirTypeAndBadValuesFail() async throws {
        let leaf = CBOR.map([CBOR.Entry(key: .text("n"), value: .unsigned(5))])
        var store = try #require(C2PAStore(superbox("c2pa", [superbox("m", [
            superbox("c2pa.assertions", [superbox("x", [box("cbor", leaf.encoded)])]),
        ])])))
        #expect(store.leaves.first?.kind == .integer)
        try store.apply(["x: n": .text("-4")])
        #expect(store.leaves.first?.value == .text("-4"))
        #expect(throws: (any Error).self) { try store.apply(["x: n": .text("abc")]) }
    }

    @Test func wholeRecordCanBeRemoved() async throws {
        for url in [try signedJPEG(padding: 130_000), try signedPNG()] {
            let item = load(url)
            item.stage(nil, for: .container(ImageContainer.c2paName))
            try await save(item)
            let reread = load(url)
            #expect(!reread.hasContentCredentials)
            #expect(try #require(ImageContainer(Data(contentsOf: url))).items.allSatisfy { $0.kind != "EB" && $0.kind != "caBX" })
            #expect(!(try Data(contentsOf: url)).contains(Data("Private Person".utf8)))
        }
    }

    @Test func signatureDataCanBeRemovedAloneInOneStep() async throws {
        for url in [try signedJPEG(padding: 130_000, comment: "keep me"), try signedPNG()] {
            let setup = load(url)
            setup.stage(.text("Keep this title"), for: .general(.title))
            try await save(setup)
            let before = try pixels(url)

            let item = load(url)
            #expect(!item.isRemovingCredentials)
            item.stage(.text("edited first"), for: .c2pa(Self.softwareAgent))
            item.stageCredentialsRemoval()
            #expect(item.isRemovingCredentials)
            #expect(item.currentValue(for: .c2pa(Self.softwareAgent)) == nil)
            #expect(item.currentValue(for: .general(.title)) == .text("Keep this title"))

            item.revertCredentialsRemoval()
            #expect(!item.isDirty)
            #expect(item.currentValue(for: .c2pa(Self.softwareAgent)) == .text("gpt-image"))

            item.stageCredentialsRemoval()
            try await save(item)
            let reread = load(url)
            #expect(!reread.hasContentCredentials)
            #expect(!SelectionFields.compute([reread]).contains { $0.group == .credentials })
            #expect(reread.values[.general(.title)] == .text("Keep this title"))
            if url.pathExtension == "jpg" { #expect(reread.values[.container("JPEG Comment")] == .text("keep me")) }
            let bytes = try Data(contentsOf: url)
            for term in ["Private Person", "gpt-image", "OpenAI"] { #expect(!bytes.contains(Data(term.utf8)), "\(term)") }
            #expect(try pixels(url) == before)
        }
    }

    // MARK: Keeping the record

    /// The bug that started this: saving a JPEG through ImageIO lost the record.
    @Test func editingATitleKeepsTheRecord() async throws {
        for url in [try signedJPEG(padding: 130_000, comment: "keep me"), try signedPNG()] {
            let before = try pixels(url)
            let item = load(url)
            item.stage(.text("Новый заголовок"), for: .general(.title))
            #expect(item.stagedChangesBreakSignature)
            try await save(item)
            let reread = load(url)
            #expect(reread.values[.general(.title)] == .text("Новый заголовок"))
            #expect(reread.values[.c2pa(Self.softwareAgent)] == .text("gpt-image"))
            #expect(try pixels(url) == before)
            if url.pathExtension == "jpg" { #expect(reread.values[.container("JPEG Comment")] == .text("keep me")) }
        }
    }

    @Test func fileAttributesDoNotTouchTheSignature() async throws {
        let url = try signedJPEG()
        let before = try Data(contentsOf: url)
        let item = load(url)
        item.stage(.list(["Red"]), for: FileField.tags.key)
        item.stage(.text("note"), for: FileField.comment.key)
        #expect(!item.stagedChangesBreakSignature)
        try await save(item)
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func editingOneBlockLeavesOtherBytesAlone() async throws {
        let url = try signedJPEG(comment: "old")
        let before = try #require(ImageContainer(Data(contentsOf: url)))
        let item = load(url)
        item.stage(.text("new"), for: .container("JPEG Comment"))
        try await save(item)
        let after = try #require(ImageContainer(Data(contentsOf: url)))
        #expect(after.tail == before.tail)
        #expect(after.items.first { $0.name == ImageContainer.c2paName }?.body == before.items.first { $0.name == ImageContainer.c2paName }?.body)
        #expect(load(url).values[.container("JPEG Comment")] == .text("new"))
    }

    // MARK: Other hidden fields

    @Test func pngTextChunksAreEditable() async throws {
        let ztxt = Data("Comment".utf8) + Data([0, 0]) + Data([0x78, 0x9C, 0x2B, 0x4E, 0x4D, 0x2E, 0x4A, 0x2D, 0x51, 0x28, 0x49, 0xAD, 0x28, 0x01, 0x00, 0x16, 0x36, 0x04, 0x5F])
        let url = try png(adding:
            pngChunk("tEXt", Data("parameters".utf8) + Data([0]) + Data("a cat, seed 42".utf8))
            + pngChunk("iTXt", Data("Note".utf8) + Data([0, 0, 0, 0, 0]) + Data("привет".utf8))
            + pngChunk("zTXt", ztxt)
            + pngChunk("tIME", Data([7, 0xEA, 1, 1, 0, 0, 0])))
        let before = try pixels(url)
        let item = load(url)
        #expect(item.values[.container("PNG parameters")] == .text("a cat, seed 42"))
        #expect(item.values[.container("PNG Note")] == .text("привет"))
        #expect(item.values[.container("PNG Comment")] == .text("secret text"))
        #expect(item.spec(for: .container("PNG tIME"))?.kind == .block)

        item.stage(.text("собака"), for: .container("PNG parameters"))
        item.stage(nil, for: .container("PNG Note"))
        item.stage(nil, for: .container("PNG tIME"))
        try await save(item)

        let reread = load(url)
        #expect(reread.values[.container("PNG parameters")] == .text("собака"))
        #expect(reread.values[.container("PNG Note")] == nil)
        #expect(reread.spec(for: .container("PNG tIME")) == nil)
        #expect(try pixels(url) == before)
        // ExifTool checks chunk CRCs and reports a bad one.
        if let tags = try exifTags(url) { #expect(!tags.contains { $0.contains("Warning") }, "\(tags)") }
    }

    @Test func jpegBlocksAreShownAndRemovable() async throws {
        let url = try copy("rich.jpg", as: "blocks.jpg")
        let item = load(url)
        #expect(item.spec(for: .container("JPEG Exif"))?.kind == .block)
        let before = try pixels(url)
        item.stage(nil, for: .container("JPEG Exif"))
        try await save(item)
        let reread = load(url)
        #expect(reread.spec(for: .container("JPEG Exif")) == nil)
        #expect(try pixels(url) == before)
    }

    @Test func nestedXMPValuesAreFields() async throws {
        let url = try copy("sample.jpg", as: "nested.jpg")
        guard try runExifTool(["-XMP-xmpMM:HistorySoftwareAgent=TestAgent 1.0", "-XMP-xmpMM:HistoryAction=created",
                               "-XMP-iptcExt:DigitalSourceType=http://cv.iptc.org/newscodes/digitalsourcetype/trainedAlgorithmicMedia"], url) else { return }
        let item = load(url)
        let agent = FieldKey.xmp("xmpMM:History[0].softwareAgent")
        #expect(item.values[agent] == .text("TestAgent 1.0"), "\(item.specs.map(\.label))")
        #expect(item.values[.xmp("Iptc4xmpExt:DigitalSourceType")]?.displayText.hasSuffix("trainedAlgorithmicMedia") == true)
        item.stage(.text("Other 2.0"), for: agent)
        try await save(item)
        let reread = load(url)
        #expect(reread.values[agent] == .text("Other 2.0"))
        #expect(reread.values[.xmp("xmpMM:History[0].action")] == .text("created"))
        #expect(try exifTags(url)?.contains { $0.contains("HistorySoftwareAgent") && $0.contains("Other 2.0") } == true)
    }

    @Test func listsInOtherNamespacesCanBeEdited() async throws {
        let url = try copy("sample.jpg", as: "ns.jpg")
        guard try runExifTool(["-XMP-iptcExt:PersonInImage=Anna", "-XMP-iptcExt:PersonInImage=Boris"], url) else { return }
        let key = FieldKey.xmp("Iptc4xmpExt:PersonInImage")
        let item = load(url)
        #expect(item.values[key] == .list(["Anna", "Boris"]))
        item.stage(.list(["Vera"]), for: key)
        try await save(item)
        #expect(load(url).values[key] == .list(["Vera"]))
    }

    @Test func iptcRowsWithAnXMPCounterpartAreEditable() async throws {
        let url = try copy("sample.jpg", as: "iptc.jpg")
        guard try runExifTool(["-IPTC:City=Moscow"], url) else { return }
        let key = FieldKey.iptc(kCGImagePropertyIPTCCity as String)
        let item = load(url)
        #expect(item.spec(for: key)?.writable == true)
        item.stage(.text("Kazan"), for: key)
        try await save(item)
        let reread = load(url)
        #expect(reread.values[key] == .text("Kazan"))
        #expect(reread.values[ImageField.city.key] == .text("Kazan"))
    }

    // MARK: Clearing

    private let identifying = [
        "-GPSLatitude=55.75", "-GPSLatitudeRef=N", "-GPSLongitude=37.61", "-GPSLongitudeRef=E", "-Make=SecretCam", "-Model=M1",
        "-SerialNumber=SN123", "-Artist=Private Person", "-XMP-dc:Creator=Private Person", "-XMP-dc:Title=Secret Title",
        "-UserComment=hello comment", "-DateTimeOriginal=2019:01:02 03:04:05",
    ]

    private func expectClean(_ url: URL, file: Comment) throws {
        guard let tags = try exifTags(url) else { return }
        #expect(leaks(in: tags).isEmpty, "\(file): \(leaks(in: tags))")
    }

    @Test func clearingImagesLeavesNothingIdentifying() async throws {
        for name in ["sample.jpg", "rich.jpg", "sample.png", "sample.heic"] {
            let url = try copy(name, as: "clear-\(name)")
            guard try runExifTool(identifying, url) else { return }
            let before = try pixels(url)
            let item = load(url)
            #expect(item.canClearEmbeddedMetadata, "\(name)")
            item.stageClearAll()
            try await save(item)
            try expectClean(url, file: "\(name)")
            #expect(try pixels(url) == before, "\(name)")
            #expect(item.error == nil, "\(name): \(item.error ?? "")")
        }
    }

    @Test func clearingRemovesHiddenBlocksToo() async throws {
        let jpeg = try signedJPEG(padding: 130_000, comment: "hello comment")
        let png = try png(adding: pngChunk("caBX", try store()) + pngChunk("tEXt", Data("parameters".utf8) + Data([0]) + Data("secret text".utf8)))
        for url in [jpeg, png] {
            let item = load(url)
            item.stageClearAll()
            try await save(item)
            let bytes = try Data(contentsOf: url)
            for term in ["Private Person", "gpt-image", "OpenAI", "hello comment", "secret text"] {
                #expect(!bytes.contains(Data(term.utf8)), "\(url.lastPathComponent): \(term)")
            }
            #expect(!load(url).hasContentCredentials)
        }
    }

    @Test func clearingKeepsOrientationAndColorProfile() async throws {
        let jpeg = try copy("sample.jpg", as: "turned.jpg")
        guard try runExifTool(["-Orientation#=6", "-Make=SecretCam"] + [], jpeg) else { return }
        let item = load(jpeg)
        item.stageClearAll()
        try await save(item)
        let source = try #require(CGImageSourceCreateWithURL(jpeg as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyOrientation] as? Int == 6)
        try expectClean(jpeg, file: "turned")

        var image = try Data(contentsOf: ProviderTests.fixtures.appendingPathComponent("sample.jpg"))
        let profile = Data([0xFF, 0xE2, 0x00, 0x12]) + Data("ICC_PROFILE\0".utf8) + Data([1, 1, 0, 0])
        image.insert(contentsOf: profile, at: 2)
        var container = try #require(ImageContainer(image))
        container.removeAllMetadata(orientation: 1)
        #expect(container.items.contains { $0.body.starts(with: Data("ICC_PROFILE\0".utf8)) })
    }

    @Test func clearingDropsPicturesAfterTheMainOne() throws {
        var image = try Data(contentsOf: ProviderTests.fixtures.appendingPathComponent("sample.jpg"))
        let main = image.count
        image.append(Data("SECOND IMAGE WITH METADATA".utf8))
        var container = try #require(ImageContainer(image))
        container.removeAllMetadata(orientation: 1)
        let cleaned = container.serialized
        #expect(!cleaned.contains(Data("SECOND IMAGE".utf8)))
        #expect(cleaned.count <= main)
        #expect(CGImageSourceCreateWithData(cleaned as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) } != nil)
    }

    @Test func clearingAudioRemovesTagsAndEveryPicture() async throws {
        for name in ["sample.mp3", "sample.flac", "sample.m4a", "sample.ogg", "sample.opus", "sample.wav", "sample.aiff", "sample.mkv"] {
            let url = try copy(name, as: "clear-\(name)")
            let item = load(url)
            item.stage(.text("Secret Title"), for: .general(.title))
            try await save(item)
            let tagged = load(url)
            tagged.stageClearAll()
            try await save(tagged)
            let reread = load(url)
            #expect(reread.values[.general(.title)] == nil, "\(name)")
            #expect(reread.values[.general(.cover)] == nil, "\(name)")
            let rawValues = reread.specs.filter { if case .tagLibProperty = $0.key { return reread.values[$0.key] != nil }; return false }
            #expect(rawValues.isEmpty, "\(name): \(rawValues.map(\.label))")
            try expectClean(url, file: "\(name)")
        }
    }

    @Test func clearingMoviesRemovesLocationAndDates() async throws {
        for name in ["sample.mp4", "sample.mov"] {
            let url = try copy(name, as: "clear-\(name)")
            guard try runExifTool([
                "-QuickTime:GPSCoordinates=55.75, 37.61", "-QuickTime:Make=SecretCam", "-QuickTime:Title=Secret Title",
                "-QuickTime:CreateDate=2019:01:02 03:04:05", "-QuickTime:TrackCreateDate=2019:01:02 03:04:05",
            ], url) else { return }
            let tagsBefore = try #require(try exifTags(url))
            #expect(!leaks(in: tagsBefore).isEmpty, "\(name): nothing to remove")
            let size = try Data(contentsOf: url).count
            let item = load(url)
            #expect(item.canClearEmbeddedMetadata)
            item.stageClearAll()
            try await save(item)
            try expectClean(url, file: "\(name)")
            let bytes = try Data(contentsOf: url)
            #expect(!bytes.contains(Data("SecretCam".utf8)), "\(name)")
            #expect(bytes.count <= size, "\(name)")
            // The movie must still be a movie.
            let tags = try #require(try exifTags(url))
            #expect(tags.contains { $0.contains("ImageWidth") }, "\(name)")
            #expect(!tags.contains { $0.contains("Warning") || $0.contains("Error") }, "\(name): \(tags)")
        }
    }

    @Test func clearingRemovesFileAttributesButKeepsNameAndDates() async throws {
        let url = try copy("sample.txt", as: "attributes.txt")
        let item = load(url)
        item.stage(.list(["Red"]), for: FileField.tags.key)
        item.stage(.text("private"), for: FileField.comment.key)
        item.stage(.list(["https://private.example"]), for: FileField.whereFrom.key)
        try await save(item)
        let created = item.values[FileField.created.key]

        item.stageClearAll()
        #expect(item.staged[FileField.name.key] == nil)
        #expect(item.staged[FileField.created.key] == nil)
        #expect(item.staged[FileField.modified.key] == nil)
        try await save(item)

        let reread = load(url)
        #expect(reread.values[FileField.tags.key] == nil)
        #expect(reread.values[FileField.comment.key] == nil)
        #expect(reread.values[FileField.whereFrom.key] == nil)
        #expect(reread.name == "attributes.txt")
        #expect(reread.values[FileField.created.key] == created)
    }

    @Test func clearIsStagedAndRevertable() async throws {
        let url = try signedJPEG()
        let before = try Data(contentsOf: url)
        let item = load(url)
        item.stageClearAll()
        #expect(item.isDirty)
        #expect(try Data(contentsOf: url) == before)
        item.revertAll()
        #expect(!item.isDirty)
    }

    @Test func formatsThatCannotBeClearedSaySo() throws {
        #expect(!load(try copy("sample.txt", as: "doc.txt")).canClearEmbeddedMetadata)
        #expect(!load(try copy("sample.tiff", as: "doc.tiff")).canClearEmbeddedMetadata)
    }

    @Test func clearAllHasNoRowOfItsOwn() throws {
        let item = load(try copy("sample.jpg", as: "row.jpg"))
        #expect(item.supports(.embeddedMetadata))
        #expect(!SelectionFields.compute([item]).flatMap(\.fields).contains { $0.spec.key == .embeddedMetadata })
    }

    // MARK: Documents

    private func run(_ tool: String, _ arguments: [String], in directory: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    /// A small but complete Word document with private properties, a custom property and a thumbnail.
    private func docx(name: String = "report.docx") throws -> URL {
        let folder = tempDir.appendingPathComponent("build-\(UUID().uuidString)")
        let files: [String: String] = [
            "[Content_Types].xml": """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="jpeg" ContentType="image/jpeg"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/><Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/><Override PartName="/docProps/custom.xml" ContentType="application/vnd.openxmlformats-officedocument.custom-properties+xml"/></Types>
            """,
            "_rels/.rels": """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/><Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/custom-properties" Target="docProps/custom.xml"/><Relationship Id="rId5" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail" Target="docProps/thumbnail.jpeg"/></Relationships>
            """,
            "word/document.xml": """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>The document text</w:t></w:r></w:p></w:body></w:document>
            """,
            "docProps/core.xml": """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?><cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><dc:title>Secret Title</dc:title><dc:creator>Private Person</dc:creator><cp:lastModifiedBy>Private Editor</cp:lastModifiedBy><dcterms:created xsi:type="dcterms:W3CDTF">2019-01-02T03:04:05Z</dcterms:created></cp:coreProperties>
            """,
            "docProps/app.xml": """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties"><Application>Microsoft Office Word</Application><Company>Secret Company</Company></Properties>
            """,
            "docProps/custom.xml": """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties"><property name="Client">Secret Client</property></Properties>
            """,
            "docProps/thumbnail.jpeg": "Secret Thumbnail",
        ]
        for (path, text) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.trimmingCharacters(in: .whitespacesAndNewlines).write(to: url, atomically: true, encoding: .utf8)
        }
        let result = tempDir.appendingPathComponent(name)
        #expect(try run("/usr/bin/zip", ["-q", "-X", "-r", result.path, "."], in: folder).status == 0)
        return result
    }

    private func odt() throws -> URL {
        let folder = tempDir.appendingPathComponent("build-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        let files = [
            "mimetype": "application/vnd.oasis.opendocument.text",
            "META-INF/manifest.xml": #"<?xml version="1.0" encoding="UTF-8"?><manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2"><manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.text"/><manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/><manifest:file-entry manifest:full-path="meta.xml" manifest:media-type="text/xml"/></manifest:manifest>"#,
            "content.xml": #"<?xml version="1.0" encoding="UTF-8"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" office:version="1.2"><office:body><office:text><text:p>The document text</text:p></office:text></office:body></office:document-content>"#,
            "meta.xml": #"<?xml version="1.0" encoding="UTF-8"?><office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:meta="urn:oasis:names:tc:opendocument:xmlns:meta:1.0" office:version="1.2"><office:meta><dc:title>Secret Title</dc:title><meta:initial-creator>Private Person</meta:initial-creator><dc:creator>Private Editor</dc:creator><meta:generator>LibreOffice</meta:generator></office:meta></office:document-meta>"#,
        ]
        for (path, text) in files { try text.write(to: folder.appendingPathComponent(path), atomically: true, encoding: .utf8) }
        let result = tempDir.appendingPathComponent("notes.odt")
        #expect(try run("/usr/bin/zip", ["-q", "-X", "-0", result.path, "mimetype"], in: folder).status == 0)
        #expect(try run("/usr/bin/zip", ["-q", "-X", "-r", result.path, ".", "-x", "mimetype"], in: folder).status == 0)
        return result
    }

    private func documentText(_ url: URL) throws -> String {
        try run("/usr/bin/textutil", ["-convert", "txt", "-stdout", url.path], in: tempDir).output
    }

    @Test func officeAndOpenDocumentPropertiesAreShown() throws {
        let word = load(try docx())
        #expect(word.values[DocumentField.title.key] == .text("Secret Title"))
        #expect(word.values[DocumentField.author.key] == .text("Private Person"))
        #expect(word.values[DocumentField.lastModifiedBy.key] == .text("Private Editor"))
        #expect(word.values[DocumentField.company.key] == .text("Secret Company"))
        #expect(word.canClearEmbeddedMetadata)
        #expect(word.spec(for: DocumentField.company.key)?.writable == false)
        #expect(!word.supports(DocumentField.producer.key))
        let writer = load(try odt())
        #expect(writer.values[DocumentField.author.key] == .text("Private Person"))
        #expect(writer.values[DocumentField.creatorTool.key] == .text("LibreOffice"))
    }

    @Test func clearingOfficeAndOpenDocumentLeavesTheDocument() async throws {
        for url in [try docx(), try odt()] {
            #expect(try documentText(url).contains("The document text"))
            let item = load(url)
            item.stageClearAll()
            try await save(item)
            #expect(try documentText(url).contains("The document text"), "\(url.lastPathComponent)")
            for entry in try ZipArchive.list(url) where !entry.hasSuffix("/") {
                let bytes = try #require(try ZipArchive.read(entry, from: url), "\(entry)")
                for term in ["Secret", "Private", "Microsoft", "LibreOffice", "2019"] {
                    #expect(!bytes.contains(Data(term.utf8)), "\(url.lastPathComponent)/\(entry): \(term)")
                }
            }
            let reread = load(url)
            #expect(reread.values[DocumentField.author.key] == nil)
            #expect(reread.error == nil)
        }
        let word = tempDir.appendingPathComponent("report.docx")
        #expect(try ZipArchive.list(word).allSatisfy { !$0.contains("custom") && !$0.contains("thumbnail") })
        let relationships = String(decoding: try #require(try ZipArchive.read("_rels/.rels", from: word)), as: UTF8.self)
        #expect(!relationships.contains("custom") && !relationships.contains("thumbnail") && relationships.contains("officeDocument"))
        let types = String(decoding: try #require(try ZipArchive.read("[Content_Types].xml", from: word)), as: UTF8.self)
        #expect(!types.contains("custom.xml") && types.contains("document.xml"))
        // OpenDocument readers require this entry to stay first.
        #expect(try ZipArchive.list(tempDir.appendingPathComponent("notes.odt")).first == "mimetype")
    }

    @Test func documentPropertiesAreEditable() async throws {
        for url in [try docx(), try odt()] {
            let item = load(url)
            item.stage(.text("Tom & <Jerry>"), for: DocumentField.author.key)
            item.stage(nil, for: DocumentField.title.key)
            item.stage(.text("Pages & <Co>"), for: DocumentField.creatorTool.key)
            try await save(item)
            let reread = load(url)
            #expect(reread.values[DocumentField.author.key] == .text("Tom & <Jerry>"), "\(url.lastPathComponent)")
            #expect(reread.values[DocumentField.title.key] == nil)
            #expect(reread.values[DocumentField.creatorTool.key] == .text("Pages & <Co>"), "\(url.lastPathComponent)")
            #expect(try documentText(url).contains("The document text"))
        }
    }

    @Test func aProducerSetForPDFAndWordTogetherOnlyGoesToThePDF() throws {
        let pdf = load(try copy("sample.pdf", as: "mixed.pdf"))
        let word = load(try docx())
        #expect(!word.supports(DocumentField.producer.key))
        let row = SelectionFields.compute([word, pdf]).flatMap(\.fields).first { $0.spec.key == DocumentField.producer.key }
        #expect(row?.spec.writable == true)
        #expect(row?.supportCount == 1)
        AppState().stage(.text("Producer"), for: DocumentField.producer.key, in: [word, pdf])
        #expect(pdf.staged[DocumentField.producer.key] != nil)
        #expect(word.staged.isEmpty)
    }

    @Test func theApplicationIsAddedToAnOfficeFileWithoutAppProperties() async throws {
        let url = try docx()
        let folder = tempDir.appendingPathComponent("strip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(try run("/usr/bin/zip", ["-q", "-d", url.path, "docProps/app.xml"], in: folder).status == 0)
        let item = load(url)
        #expect(item.values[DocumentField.creatorTool.key] == nil)
        #expect(item.spec(for: DocumentField.creatorTool.key)?.writable == true)
        item.stage(.text("Pages"), for: DocumentField.creatorTool.key)
        try await save(item)
        #expect(load(url).values[DocumentField.creatorTool.key] == .text("Pages"))
        let relationships = String(decoding: try #require(try ZipArchive.read("_rels/.rels", from: url)), as: UTF8.self)
        #expect(relationships.contains("docProps/app.xml"))
        let types = String(decoding: try #require(try ZipArchive.read("[Content_Types].xml", from: url)), as: UTF8.self)
        #expect(types.contains("/docProps/app.xml"))
        #expect(try documentText(url).contains("The document text"))
    }

    @Test func clearingPDFLeavesPagesAndRemovesProperties() async throws {
        let url = try copy("sample.pdf", as: "clear.pdf")
        guard try runExifTool(["-PDF:Author=Private Person", "-PDF:Title=Secret Title", "-PDF:Subject=Secret Subject", "-PDF:Keywords=secret text",
                               "-PDF:Creator=SecretCam", "-XMP-dc:Creator=Private Person", "-XMP-dc:Title=Secret Title"], url) else { return }
        #expect(!leaks(in: try #require(try exifTags(url))).isEmpty)
        let before = try #require(PDFDocument(url: url))
        let pages = before.pageCount
        let text = before.string
        let item = load(url)
        #expect(item.values[DocumentField.author.key] == .text("Private Person"))
        item.stageClearAll()
        try await save(item)
        #expect(item.error == nil, "\(item.error ?? "")")
        try expectClean(url, file: "pdf")
        let bytes = try Data(contentsOf: url)
        for term in ["Private Person", "Secret Title", "SecretCam"] { #expect(!bytes.contains(Data(term.utf8)), "\(term)") }
        let after = try #require(PDFDocument(url: url))
        #expect(after.pageCount == pages)
        #expect(after.string == text)
        print("[pdf] left: \(try exifTags(url) ?? [])")
    }

    @Test func pdfPropertiesAreEditable() async throws {
        let url = try copy("sample.pdf", as: "edit.pdf")
        let item = load(url)
        item.stage(.text("Новый автор"), for: DocumentField.author.key)
        item.stage(.text("Новая программа"), for: DocumentField.creatorTool.key)
        #expect(item.spec(for: DocumentField.producer.key)?.writable == true)
        item.stage(.text("Новый создатель"), for: DocumentField.producer.key)
        try await save(item)
        #expect(load(url).values[DocumentField.producer.key] == .text("Новый создатель"))
        #expect(load(url).values[DocumentField.author.key] == .text("Новый автор"))
        #expect(load(url).values[DocumentField.creatorTool.key] == .text("Новая программа"))
        // Another reader sees the same values, so the appended update is a valid PDF.
        if let tags = try exifTags(url) {
            #expect(tags.contains { $0.hasSuffix("Producer                        : Новый создатель") }, "\(tags)")
            #expect(tags.contains { $0.hasSuffix("Author                          : Новый автор") }, "\(tags)")
        }
        let removing = load(url)
        removing.stage(nil, for: DocumentField.producer.key)
        try await save(removing)
        #expect(load(url).values[DocumentField.producer.key] == nil)
        #expect(load(url).values[DocumentField.author.key] == .text("Новый автор"))
        #expect(PDFDocument(url: url)?.pageCount == PDFDocument(url: ProviderTests.fixtures.appendingPathComponent("sample.pdf"))?.pageCount)
    }

    @Test func aDamagedOfficeFileIsLeftAlone() async throws {
        let url = tempDir.appendingPathComponent("broken.docx")
        try Data("not a zip".utf8).write(to: url)
        let item = load(url)
        #expect(!item.canClearEmbeddedMetadata)
        #expect(try Data(contentsOf: url) == Data("not a zip".utf8))
    }

    @Test func pdfAnnotationsAndLinksSurviveClearing() async throws {
        let url = try copy("sample.pdf", as: "annotated.pdf")
        let document = try #require(PDFDocument(url: url))
        let page = try #require(document.page(at: 0))
        let link = PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 100, height: 20), forType: .link, withProperties: nil)
        link.url = URL(string: "https://example.com")
        page.addAnnotation(link)
        #expect(document.write(to: url))
        let item = load(url)
        item.stageClearAll()
        try await save(item)
        #expect(PDFDocument(url: url)?.page(at: 0)?.annotations.contains { $0.url?.absoluteString == "https://example.com" } == true)
    }

    // MARK: Presets

    private let located = ["-GPSLatitude=55.75", "-GPSLatitudeRef=N", "-GPSLongitude=37.61", "-GPSLongitudeRef=E", "-Make=SecretCam", "-Artist=Private Person", "-Copyright=Keep Copyright"]

    @Test func locationPresetRemovesOnlyTheLocation() async throws {
        for name in ["sample.jpg", "sample.png", "sample.heic", "sample.tiff"] {
            let url = try copy(name, as: "located-\(name)")
            guard try runExifTool(located, url) else { return }
            let before = try pixels(url)
            let item = load(url)
            #expect(item.privacyMarks.contains(.location), "\(name)")
            #expect(item.coordinates?.latitude == 55.75, "\(name)")
            try await item.clear(.location, preserveModificationDate: true)
            let tags = try #require(try exifTags(url))
            let coordinates = tags.filter { line in ["GPSLatitude", "GPSLongitude", "GPSPosition"].contains { line.contains($0) } }
            #expect(coordinates.isEmpty, "\(name): \(coordinates)")
            #expect(tags.contains { $0.contains("SecretCam") }, "\(name) lost the camera")
            let reread = load(url)
            #expect(!reread.privacyMarks.contains(.location), "\(name)")
            #expect(reread.coordinates == nil, "\(name)")
            #expect(try pixels(url) == before, "\(name)")
        }
    }

    /// Devices and tools each store the location of a movie in a different place.
    @Test(arguments: ["Keys", "ItemList", "UserData"])
    func locationPresetWorksOnMovies(group: String) async throws {
        for name in ["sample.mp4", "sample.mov"] {
            let url = try copy(name, as: "located-\(group)-\(name)")
            guard try runExifTool(["-\(group):GPSCoordinates=55.75, 37.61", "-Keys:Make=SecretCam", "-Keys:Model=M1"], url) else { return }
            let tags = try #require(try exifTags(url))
            guard tags.contains(where: { $0.contains("GPSCoordinates") }) else { continue }
            let item = load(url)
            #expect(item.coordinates?.latitude == 55.75, "\(name) \(group): \(item.values[ImageField.gps.key]?.displayText ?? "none")")
            #expect(item.values[ImageField.camera.key] != nil, "\(name) \(group)")
            #expect(item.privacyMarks.contains(.location) && item.privacyMarks.contains(.device), "\(name) \(group)")
            try await item.clear(.location, preserveModificationDate: true)
            let after = try #require(try exifTags(url))
            #expect(!after.contains { $0.contains("GPS") }, "\(name) \(group): \(after.filter { $0.contains("GPS") })")
            #expect(after.contains { $0.contains("SecretCam") }, "\(name) \(group) lost the camera")
            #expect(after.contains { $0.contains("ImageWidth") }, "\(name) \(group)")
            #expect(!after.contains { $0.contains("Warning") || $0.contains("Error") }, "\(name) \(group)")
            #expect(load(url).coordinates == nil, "\(name) \(group)")
            #expect(!(try Data(contentsOf: url)).contains(Data("+55.75".utf8)), "\(name) \(group)")
        }
    }

    @Test func gpsIsCutFromATIFFBlockWithoutTouchingOtherValues() throws {
        let url = try copy("sample.png", as: "tiff-block.png")
        guard try runExifTool(["-GPSLatitude=55.75", "-GPSLatitudeRef=N", "-Make=SecretCam"], url) else { return }
        var container = try #require(ImageContainer(Data(contentsOf: url)))
        container.removeLocationFromExif()
        try container.serialized.write(to: url)
        let tags = try #require(try exifTags(url))
        #expect(!tags.contains { $0.contains("GPS") })
        #expect(tags.contains { $0.contains("SecretCam") })
        #expect(ImageContainer.removingGPS(fromTIFF: Data([1, 2])) == nil)
    }

    @Test func exceptAuthorKeepsAuthorAndCopyright() async throws {
        for name in ["sample.jpg", "sample.png", "sample.heic"] {
            let url = try copy(name, as: "author-\(name)")
            guard try runExifTool(located + ["-UserComment=hello comment", "-XMP-dc:Title=Secret Title"], url) else { return }
            let item = load(url)
            try await item.clear(.exceptAuthorship, preserveModificationDate: true)
            let reread = load(url)
            #expect(reread.values[GeneralField.artist.key] == .text("Private Person"), "\(name)")
            #expect(reread.values[GeneralField.copyright.key] == .text("Keep Copyright"), "\(name)")
            let tags = try #require(try exifTags(url))
            let leaked = tags.filter { line in ["SecretCam", "hello comment", "Secret Title", "GPS"].contains { line.contains($0) } }
            #expect(leaked.isEmpty, "\(name): \(leaked)")
            #expect(!reread.privacyMarks.contains(.location), "\(name)")
        }
        let word = load(try docx())
        try await word.clear(.exceptAuthorship, preserveModificationDate: true)
        #expect(word.values[DocumentField.author.key] == .text("Private Person"))
        #expect(word.values[DocumentField.company.key] == nil)
        #expect(word.values[DocumentField.title.key] == nil)
    }

    @Test func signaturePresetKeepsOtherMetadata() async throws {
        let url = try signedJPEG(comment: "keep me")
        let setup = load(url)
        setup.stage(.text("Keep"), for: .general(.title))
        try await save(setup)
        let item = load(url)
        try await item.clear(.signature, preserveModificationDate: true)
        let reread = load(url)
        #expect(!reread.hasContentCredentials)
        #expect(reread.values[.general(.title)] == .text("Keep"))
        #expect(reread.values[.container("JPEG Comment")] == .text("keep me"))
    }

    @Test func nothingToClearLeavesAFileAlone() async throws {
        let url = try copy("sample.jpg", as: "plain.jpg")
        let before = try Data(contentsOf: url)
        let item = load(url)
        #expect(!item.hasSomethingToClear(.signature))
        #expect(!item.hasSomethingToClear(.location))
        try await item.clear(.signature, preserveModificationDate: true)
        try await item.clear(.location, preserveModificationDate: true)
        #expect(try Data(contentsOf: url) == before)
    }

    // MARK: Clean copies

    @Test func aCleanCopyLeavesTheOriginalAlone() async throws {
        let original = try copy("rich.jpg", as: "holiday.jpg")
        guard try runExifTool(identifying, original) else { return }
        let before = try Data(contentsOf: original)
        let folder = tempDir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let copy = try await CleanCopy.make(of: original, in: folder, preset: .everything)
        #expect(copy.lastPathComponent == "holiday.jpg")
        #expect(try Data(contentsOf: original) == before)
        try expectClean(copy, file: "copy")
        #expect(!leaks(in: try #require(try exifTags(original))).isEmpty)

        let second = try await CleanCopy.make(of: original, in: folder, preset: .everything)
        #expect(second.lastPathComponent == "holiday 2.jpg")
        #expect(FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func aCopyNextToTheOriginalGetsAMarkedName() async throws {
        let original = try copy("sample.jpg", as: "photo.jpg")
        let copy = try await CleanCopy.make(of: original, in: tempDir, preset: .everything)
        #expect(copy.lastPathComponent == tr("%@ (clean)", "photo") + ".jpg")
        #expect(FileManager.default.fileExists(atPath: original.path))
        let report = await AppState.makeCopies(of: [(original, tempDir), (tempDir.appendingPathComponent("missing.jpg"), tempDir)], preset: .everything)
        #expect(report.done.count == 1)
        #expect(report.failed.map(\.name) == ["missing.jpg"])
    }

    @Test func aCopyThatCouldNotBeClearedIsDeleted() async throws {
        // PNG signature only: the provider opens it, but it cannot be read as an image to clear.
        let original = tempDir.appendingPathComponent("broken.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xE1, 0xFF]).write(to: original)
        let folder = tempDir.appendingPathComponent("failed")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try? await CleanCopy.make(of: original, in: folder, preset: .everything)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            let bytes = try Data(contentsOf: folder.appendingPathComponent(name))
            #expect(bytes == (try Data(contentsOf: original)))
        }
    }

    // MARK: Marks

    @Test func marksShowWhatAFileGivesAway() async throws {
        let signed = load(try signedPNG())
        #expect(signed.privacyMarks.contains(.signature))
        #expect(signed.privacyMarks.contains(.ai))
        #expect(signed.privacyMarks.contains(.author))
        #expect(!signed.privacyMarks.contains(.location))
        let word = load(try docx())
        #expect(word.privacyMarks == [.author])
        let plain = load(try copy("sample.txt", as: "plain.txt"))
        #expect(plain.privacyMarks.isEmpty)
        // The artist of a song is not private.
        let song = load(try copy("sample.mp3", as: "song.mp3"))
        song.stage(.text("Band"), for: .general(.artist))
        try await save(song)
        #expect(!load(song.url).privacyMarks.contains(.author))
        try await signed.clear(.everything, preserveModificationDate: true)
        #expect(signed.privacyMarks.isEmpty)
    }

    @Test func coordinatesAndLocationTextParse() {
        #expect(Coordinates("55.75000, 37.61000") == Coordinates("55.75, 37.61"))
        #expect(Coordinates("nowhere") == nil)
        #expect(MovieContainer.parseLocation("+55.7500+037.6100+150.000/")?.0 == 55.75)
        #expect(MovieContainer.parseLocation("-33.8688+151.2093/")?.1 == 151.2093)
        #expect(MovieContainer.parseLocation("garbage") == nil)
    }

    // MARK: Names and tags

    @Test func patternBuildsAndReadsNames() {
        let pattern = NamePattern("{track} - {artist} - {title}")
        let values: [GeneralField: String] = [.track: "3/12", .artist: "AC/DC", .title: "Back: in Black"]
        #expect(pattern.name { values[$0] } == "03 - AC-DC - Back- in Black")
        #expect(pattern.name { $0 == .artist ? "x" : nil } == nil)
        #expect(pattern.values(from: "03 - Band - Song - Live") == [.track: "03", .artist: "Band", .title: "Song - Live"])
        #expect(pattern.values(from: "no separators") == nil)
        #expect(NamePattern("{year}").name { $0 == .date ? "2019-05-01" : nil } == "2019")
        #expect(NamePattern("plain").name { _ in "x" } == nil)
        #expect(NamePattern("plain").values(from: "plain") == nil)
        #expect(NamePattern("{unknown} {title}").name { _ in "T" } == "{unknown} T")
    }

    @Test func renameFromTagsIsStagedAndKeepsTheExtension() async throws {
        let first = load(try copy("sample.mp3", as: "a.mp3"))
        first.stage(.text("Band"), for: .general(.artist))
        first.stage(.text("Song"), for: .general(.title))
        try await save(first)
        let changes = NameChange.renames([first], pattern: NamePattern("{artist} - {title}"))
        #expect(changes[0].newName == "Band - Song.mp3")
        changes[0].apply()
        #expect(first.isDirty)
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("a.mp3").path))
        try await save(first)
        #expect(first.name == "Band - Song.mp3")
        #expect(FileManager.default.fileExists(atPath: first.url.path))
    }

    @Test func renameMarksProblemsAndLeavesThoseFilesAlone() async throws {
        let one = load(try copy("sample.mp3", as: "one.mp3"))
        let two = load(try copy("sample.mp3", as: "two.mp3"))
        let empty = load(try copy("sample.flac", as: "empty.flac"))
        for file in [one, two] {
            file.stage(.text("Same"), for: .general(.title))
            try await save(file)
        }
        empty.stage(nil, for: .general(.title))
        try await save(empty)
        let changes = NameChange.renames([one, two, empty], pattern: NamePattern("{title}"))
        #expect(changes[0].problem == nil)
        #expect(changes[1].problem == .nameTaken)
        #expect(changes[2].problem == .missingValue)
        changes.forEach { $0.apply() }
        #expect(one.isDirty)
        #expect(!two.isDirty)
        #expect(!empty.isDirty)
        // A name taken by another file on disk.
        _ = try copy("sample.mp3", as: "Taken.mp3")
        let taken = NameChange.renames([one], pattern: NamePattern("Taken{track}"))
        #expect(taken[0].problem == .missingValue || taken[0].newName != nil)
        one.stage(.text("7"), for: .general(.track))
        #expect(NameChange.renames([one], pattern: NamePattern("{title}")).first?.problem == nil)
        one.stage(.text("Taken"), for: .general(.title))
        #expect(NameChange.renames([one], pattern: NamePattern("{title}")).first?.problem == .nameTaken)
    }

    @Test func tagsFromNameFillOnlyFieldsTheFileHas() async throws {
        let song = load(try copy("sample.mp3", as: "07 - Band - Song.mp3"))
        let photo = load(try copy("sample.jpg", as: "07 - Band - Photo.jpg"))
        let other = load(try copy("sample.mp3", as: "nothing.mp3"))
        let changes = NameChange.tagging([song, photo, other], pattern: NamePattern("{track} - {artist} - {title}"))
        #expect(changes[2].problem == .noMatch)
        changes.forEach { $0.apply() }
        try await save(song)
        #expect(song.values[.general(.track)] == .text("07"))
        #expect(song.values[.general(.artist)] == .text("Band"))
        #expect(song.values[.general(.title)] == .text("Song"))
        #expect(photo.currentValue(for: .general(.title)) == .text("Photo"))
        #expect(photo.staged[.general(.track)] == nil)
        #expect(!other.isDirty)
    }

    // MARK: Shifting dates

    @Test func shiftingKeepsHowDatesAreWritten() {
        #expect(DateShift.shifted("2019:12:31 23:30:00", by: 3600) == "2020:01:01 00:30:00")
        #expect(DateShift.shifted("2019-01-02T03:04:05+03:00", by: -3 * 3600 - 4 * 60) == "2019-01-02T00:00:05+03:00")
        #expect(DateShift.shifted("2019-01-02T03:04", by: 60) == "2019-01-02T03:05")
        #expect(DateShift.shifted("2024-02-28 12:00:00", by: 86400) == "2024-02-29 12:00:00")
        #expect(DateShift.shifted("2019", by: 3600) == nil)
        #expect(DateShift.shifted("2019-01-02", by: 3600) == nil)
    }

    @Test func shiftingMovesEveryDateOfAPhoto() async throws {
        let url = try copy("sample.jpg", as: "shift.jpg")
        guard try runExifTool(["-DateTimeOriginal=2019:01:02 03:04:05", "-CreateDate=2019:01:02 03:04:05", "-XMP-photoshop:DateCreated=2019:01:02 03:04:05"], url) else { return }
        let item = load(url)
        #expect(DateShift.canShift(item), "\(item.values[.general(.date)]?.displayText ?? "none")")
        DateShift.apply(to: item, by: 3 * 3600)
        try await save(item)
        let tags = try #require(try exifTags(url))
        let dates = tags.filter { $0.contains("DateTimeOriginal") || $0.contains("DateCreated") || $0.contains("CreateDate") }
        #expect(!dates.isEmpty)
        #expect(dates.allSatisfy { $0.contains("06:04:05") }, "\(dates)")
    }

    @Test func songsAreNotShifted() async throws {
        let song = load(try copy("sample.mp3", as: "dated.mp3"))
        song.stage(.text("2019-01-02T03:04:05"), for: .general(.date))
        try await save(song)
        #expect(!DateShift.canShift(load(song.url)))
    }

    // MARK: Keeping the original

    private func originalCopy(of url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent("\(url.deletingPathExtension().lastPathComponent)-original.\(url.pathExtension)")
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test(arguments: ["sample.jpg", "sample.png", "sample.heic", "sample.mp3", "sample.flac", "sample.mp4"])
    func theFirstSaveKeepsTheOriginalAndLaterOnesLeaveIt(name: String) async throws {
        let url = try copy(name, as: "keep-\(name)")
        let before = try Data(contentsOf: url)
        let item = load(url)
        item.stage(.text("First"), for: .general(.title))
        try await save(item)

        let kept = originalCopy(of: url)
        #expect(try Data(contentsOf: kept) == before)
        #expect(item.url == url)
        #expect(item.values[.general(.title)] == .text("First"))
        #expect(try Data(contentsOf: url) != before)
        // The copy is still a working file of the same kind.
        #expect(load(kept).values[.general(.title)] != .text("First"))

        item.stage(.text("Second"), for: .general(.title))
        try await save(item)
        #expect(load(url).values[.general(.title)] == .text("Second"))
        #expect(try Data(contentsOf: kept) == before)
    }

    @Test func theCopyKeepsAttributesAndDates() async throws {
        let url = try copy("sample.jpg", as: "dated.jpg")
        let tagged = load(url)
        tagged.stage(.text("private note"), for: FileField.comment.key)
        try await save(tagged)
        #expect(!exists(originalCopy(of: url)))
        let date = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)

        let item = load(url)
        item.stage(.text("Title"), for: .general(.title))
        try await save(item)
        let kept = load(originalCopy(of: url))
        #expect(kept.values[FileField.comment.key] == .text("private note"))
        #expect(kept.values[FileField.modified.key] == .date(date))
    }

    @Test func fillingAttributesAndRenamingMakeNoCopy() async throws {
        let url = try copy("sample.jpg", as: "outside.jpg")
        let item = load(url)
        item.stage(.list(["Red"]), for: FileField.tags.key)
        item.stage(.text("note"), for: FileField.comment.key)
        try await save(item)
        item.stage(.text("renamed.jpg"), for: FileField.name.key)
        try await save(item)
        #expect(item.name == "renamed.jpg")
        let names = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(!names.contains { $0.contains("-original") }, "\(names)")
    }

    @Test func changingExistingAttributesKeepsThemInACopy() async throws {
        let url = try copy("sample.txt", as: "attrs.txt")
        let item = load(url)
        item.stage(.list(["https://secret.example"]), for: FileField.whereFrom.key)
        item.stage(.list(["Red"]), for: FileField.tags.key)
        try await save(item)
        #expect(!exists(originalCopy(of: url)))
        item.stageClearAll()
        try await save(item)
        #expect(item.values[FileField.whereFrom.key] == nil)
        #expect(item.hasOriginalCopy)
        try await item.restoreOriginal(trash: testTrash)
        #expect(item.values[FileField.whereFrom.key] == .list(["https://secret.example"]))
        #expect(item.values[FileField.tags.key] == .list(["Red"]))
    }

    @Test func aCopyFollowsItsFileWhenRenamed() async throws {
        let url = try copy("sample.mp3", as: "old.mp3")
        let before = try Data(contentsOf: url)
        let item = load(url)
        item.stage(.text("Title"), for: .general(.title))
        item.stage(.text("new.mp3"), for: FileField.name.key)
        try await save(item)
        #expect(item.name == "new.mp3")
        #expect(try Data(contentsOf: originalCopy(of: item.url)) == before)
        #expect(!exists(originalCopy(of: url)))
        #expect(item.hasOriginalCopy)

        item.stage(.text("newer.mp3"), for: FileField.name.key)
        try await save(item)
        #expect(try Data(contentsOf: originalCopy(of: item.url)) == before)
        try await item.restoreOriginal(trash: testTrash)
        #expect(item.name == "newer.mp3")
        #expect(try Data(contentsOf: item.url) == before)
    }

    @Test(arguments: ["sample.jpg", "sample.png", "sample.heic", "sample.mp3", "sample.mp4"])
    func restoringBringsBackTheFileExactly(name: String) async throws {
        let url = try copy(name, as: "restore-\(name)")
        let before = try Data(contentsOf: url)
        let date = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let item = load(url)
        #expect(!item.hasOriginalCopy)
        item.stage(.text("Changed"), for: .general(.title))
        try await save(item)
        #expect(item.hasOriginalCopy)

        item.stage(.text("Unsaved"), for: .general(.title))
        try await item.restoreOriginal(trash: testTrash)
        #expect(try Data(contentsOf: url) == before)
        #expect(!exists(originalCopy(of: url)))
        #expect(!item.hasOriginalCopy)
        #expect(!item.isDirty)
        #expect(item.currentValue(for: .general(.title)) != .text("Changed"))
        #expect(item.values[FileField.modified.key] == .date(date))

        // The cycle starts over: the next change keeps a copy again.
        item.stage(.text("Again"), for: .general(.title))
        try await save(item)
        #expect(try Data(contentsOf: originalCopy(of: url)) == before)
    }

    /// Stands in for the system Trash, so tests leave nothing in the real one.
    private var testTrash: @Sendable (URL) throws -> Void {
        let folder = tempDir.appendingPathComponent("trash")
        return { file in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent))
        }
    }

    @Test func restoringSendsTheCurrentVersionToTheTrash() async throws {
        let url = try copy("sample.jpg", as: "current.jpg")
        let first = try Data(contentsOf: url)
        let item = load(url)
        item.stage(.text("Edited"), for: .general(.title))
        try await save(item)
        let edited = try Data(contentsOf: url)
        try await item.restoreOriginal(trash: testTrash)
        #expect(try Data(contentsOf: url) == first)
        let trashed = tempDir.appendingPathComponent("trash/current-before-restore.jpg")
        #expect(try Data(contentsOf: trashed) == edited)
        #expect(load(trashed).values[.general(.title)] == .text("Edited"))
        #expect(!exists(tempDir.appendingPathComponent("current-before-restore.jpg")))
    }

    @Test func withoutATrashTheCurrentVersionStaysNextToTheFile() async throws {
        let url = try copy("sample.jpg", as: "network.jpg")
        let item = load(url)
        item.stage(.text("Edited"), for: .general(.title))
        try await save(item)
        let edited = try Data(contentsOf: url)
        struct NoTrash: Error {}
        try await item.restoreOriginal(trash: { _ in throw NoTrash() })
        #expect(try Data(contentsOf: tempDir.appendingPathComponent("network-before-restore.jpg")) == edited)
        #expect(item.currentValue(for: .general(.title)) != .text("Edited"))
        // A second round does not overwrite the first one.
        item.stage(.text("Edited again"), for: .general(.title))
        try await save(item)
        let again = try Data(contentsOf: url)
        try await item.restoreOriginal(trash: { _ in throw NoTrash() })
        #expect(try Data(contentsOf: tempDir.appendingPathComponent("network-before-restore 2.jpg")) == again)
        #expect(try Data(contentsOf: tempDir.appendingPathComponent("network-before-restore.jpg")) == edited)
    }

    @Test func ifTheCurrentVersionCannotBeCopiedNothingChanges() async throws {
        let folder = tempDir.appendingPathComponent("locked-restore")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("photo.jpg")
        try FileManager.default.copyItem(at: ProviderTests.fixtures.appendingPathComponent("sample.jpg"), to: url)
        let item = load(url)
        item.stage(.text("Edited"), for: .general(.title))
        try await save(item)
        let edited = try Data(contentsOf: url)
        let original = try Data(contentsOf: originalCopy(of: url))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        await #expect(throws: (any Error).self) { try await item.restoreOriginal(trash: self.testTrash) }
        #expect(try Data(contentsOf: url) == edited)
        #expect(try Data(contentsOf: originalCopy(of: url)) == original)
    }

    @Test func restoringWithoutACopyFailsAndLeavesTheFile() async throws {
        let url = try copy("sample.jpg", as: "nocopy.jpg")
        let before = try Data(contentsOf: url)
        let item = load(url)
        item.stage(.text("Staged"), for: .general(.title))
        await #expect(throws: (any Error).self) { try await item.restoreOriginal(trash: testTrash) }
        #expect(try Data(contentsOf: url) == before)
        #expect(item.isDirty)
    }

    @Test func restoringThroughTheAppHandlesEachFile() async throws {
        let good = load(try copy("sample.jpg", as: "good.jpg"))
        let goodBefore = try Data(contentsOf: good.url)
        good.stage(.text("Changed"), for: .general(.title))
        try await save(good)
        let other = load(try copy("sample.png", as: "other.png"))
        let state = AppState()
        state.files = [good, other]
        state.selection = [good.id, other.id]
        #expect(state.selectedFilesWithOriginals.map(\.name) == ["good.jpg"])
        #expect(state.canRestoreSelected)
        await state.restoreOriginals(state.selectedFilesWithOriginals, trash: testTrash).value
        #expect(try Data(contentsOf: good.url) == goodBefore)
        #expect(!state.canRestoreSelected)
    }

    /// The bug this guards against: restoring somebody else's file over this one.
    @Test func aFileThatOnlyHasTheNameIsNeverUsed() async throws {
        let url = try copy("sample.jpg", as: "taken.jpg")
        let first = try Data(contentsOf: url)
        let foreign = Data("someone else's file".utf8)
        try foreign.write(to: originalCopy(of: url))
        let item = load(url)
        #expect(!item.hasOriginalCopy)
        item.stage(.text("Title"), for: .general(.title))
        try await save(item)
        #expect(try Data(contentsOf: originalCopy(of: url)) == foreign)
        let own = tempDir.appendingPathComponent("taken-original 2.jpg")
        #expect(try Data(contentsOf: own) == first)
        #expect(item.hasOriginalCopy)
        try await item.restoreOriginal(trash: testTrash)
        #expect(try Data(contentsOf: url) == first)
        #expect(try Data(contentsOf: originalCopy(of: url)) == foreign)
        #expect(!exists(own))
    }

    @Test func aRestoredFileIsNotTakenForACopy() async throws {
        let url = try copy("sample.jpg", as: "unmarked.jpg")
        let item = load(url)
        item.stage(.text("Title"), for: .general(.title))
        try await save(item)
        #expect(OriginalCopy.isOriginalCopy(originalCopy(of: url)))
        try await item.restoreOriginal(trash: testTrash)
        #expect(!OriginalCopy.isOriginalCopy(url))
    }

    @Test func cleanCopiesAreNotBackedUp() async throws {
        let url = try copy("sample.jpg", as: "off.jpg")
        let item = load(url)
        item.stage(.text("Title"), for: .general(.title))
        try await item.save(preserveModificationDate: true, onlyWhereEmpty: [], keepsOriginal: false)
        #expect(!exists(originalCopy(of: url)))
    }

    @Test func removingCopiesSendsOnlyTheAppsCopiesToTheTrash() async throws {
        let edited = load(try copy("sample.jpg", as: "tidy.jpg"))
        edited.stage(.text("Title"), for: .general(.title))
        try await save(edited)
        let foreign = load(try copy("sample.png", as: "other.png"))
        let theirs = Data("not ours".utf8)
        try theirs.write(to: originalCopy(of: foreign.url))
        let state = AppState()
        state.files = [edited, foreign]
        state.selection = [edited.id, foreign.id]
        #expect(state.selectedFilesWithOriginals.map(\.name) == ["tidy.jpg"])
        await state.removeOriginalCopies(state.selectedFilesWithOriginals, trash: testTrash).value
        #expect(!exists(originalCopy(of: edited.url)))
        #expect(exists(tempDir.appendingPathComponent("trash/tidy-original.jpg")))
        #expect(!edited.hasOriginalCopy)
        #expect(try Data(contentsOf: originalCopy(of: foreign.url)) == theirs)
    }

    // MARK: A write that goes wrong

    /// Damages the file the way a bug or a crash could, in place.
    fileprivate struct DamagingProvider: MetadataProvider {
        enum Damage: Sendable { case truncateAndSucceed, garbleAndSucceed, truncateAndFail }
        let id = ProviderID.imageIO
        let damage: Damage
        func supports(_ url: URL) -> Bool { true }
        func read(url: URL) throws -> ProviderData { ProviderData() }
        func write(url: URL, changes: [FieldKey: FieldValue?]) throws -> URL {
            var bytes = try Data(contentsOf: url)
            switch damage {
            case .truncateAndSucceed, .truncateAndFail:
                bytes = bytes.prefix(bytes.count / 3)
            case .garbleAndSucceed:
                // The tail of the file: past the headers, so it still opens, with wrong pixels.
                for index in (bytes.count * 3 / 4)..<(bytes.count - 2) { bytes[index] = UInt8(truncatingIfNeeded: index &* 31) }
            }
            try bytes.write(to: url)
            if damage == .truncateAndFail { throw MetadataError("write failed") }
            return url
        }
    }

    private func itemThatDamages(_ url: URL, _ damage: DamagingProvider.Damage) -> FileItem {
        var snapshot = FileItem.read(url)
        snapshot.providers = [DamagingProvider(damage: damage)] + snapshot.providers.filter { $0.id == .file }
        let item = FileItem(url: url)
        item.apply(snapshot)
        return item
    }

    @Test(arguments: [DamagingProvider.Damage.truncateAndSucceed, .garbleAndSucceed, .truncateAndFail])
    fileprivate func aDamagedFileIsPutBackAutomatically(damage: DamagingProvider.Damage) async throws {
        let url = try copy("rich.jpg", as: "damage-\(UUID().uuidString.prefix(4)).jpg")
        let before = try Data(contentsOf: url)
        let date = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let item = itemThatDamages(url, damage)
        item.stage(.text("Title"), for: .general(.title))
        await #expect(throws: (any Error).self) { try await self.save(item) }
        #expect(try Data(contentsOf: url) == before, "\(damage)")
        #expect(item.error != nil)
        #expect(item.isDirty)
        #expect(load(url).values[FileField.modified.key] == .date(date))
        // Nothing to restore from: the file never changed. And no hidden leftovers.
        #expect(!exists(originalCopy(of: url)))
        let names = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(!names.contains { $0.contains("metaedit-safety") }, "\(names)")
    }

    @Test func aDamagedSongIsPutBackAutomatically() async throws {
        let url = try copy("sample.flac", as: "damaged.flac")
        let before = try Data(contentsOf: url)
        var snapshot = FileItem.read(url)
        snapshot.providers = [DamagingProvider(damage: .truncateAndSucceed)] + snapshot.providers.filter { $0.id == .file }
        snapshot.owners[GeneralField.title.key] = .imageIO
        let item = FileItem(url: url)
        item.apply(snapshot)
        item.stage(.text("Title"), for: .general(.title))
        await #expect(throws: (any Error).self) { try await self.save(item) }
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func aLaterDamagedSaveLeavesTheFirstCopyAndTheLastGoodVersion() async throws {
        let url = try copy("rich.jpg", as: "second.jpg")
        let first = try Data(contentsOf: url)
        let good = load(url)
        good.stage(.text("Good"), for: .general(.title))
        try await save(good)
        let lastGood = try Data(contentsOf: url)
        let item = itemThatDamages(url, .truncateAndSucceed)
        item.stage(.text("Bad"), for: .general(.title))
        await #expect(throws: (any Error).self) { try await self.save(item) }
        #expect(try Data(contentsOf: url) == lastGood)
        #expect(try Data(contentsOf: originalCopy(of: url)) == first)
    }

    @Test func aFolderThatForbidsTheCopyLeavesTheFileAlone() async throws {
        let folder = tempDir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("photo.jpg")
        try FileManager.default.copyItem(at: ProviderTests.fixtures.appendingPathComponent("sample.jpg"), to: url)
        let before = try Data(contentsOf: url)
        let item = load(url)
        item.stage(.text("Title"), for: .general(.title))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        await #expect(throws: (any Error).self) { try await self.save(item) }
        #expect(try Data(contentsOf: url) == before)
        #expect(item.isDirty)
        #expect(item.error != nil)
    }

    @Test func aFailedWriteRemovesItsCopyAndLeavesTheFile() async throws {
        // A record with a number: text cannot be written there, so the write fails after the copy was made.
        let numbers = CBOR.map([CBOR.Entry(key: .text("n"), value: .unsigned(5))])
        let record = superbox("c2pa", [superbox("m", [superbox("c2pa.assertions", [superbox("x", [box("cbor", numbers.encoded)])])])])
        let url = try png(adding: pngChunk("caBX", record))
        let before = try Data(contentsOf: url)
        let item = load(url)
        item.stage(.text("not a number"), for: .c2pa("x: n"))
        await #expect(throws: (any Error).self) { try await self.save(item) }
        #expect(try Data(contentsOf: url) == before)
        #expect(!exists(originalCopy(of: url)))
        #expect(item.isDirty)
    }

    @Test func cleanCopiesLeaveNoOriginalAndClearingAnOriginalDoes() async throws {
        let url = try copy("sample.jpg", as: "trip.jpg")
        guard try runExifTool(identifying, url) else { return }
        let folder = tempDir.appendingPathComponent("clean")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cleanCopy = try await CleanCopy.make(of: url, in: folder, preset: .everything)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [cleanCopy.lastPathComponent])
        #expect(!exists(originalCopy(of: url)))

        let item = load(url)
        try await item.clear(.everything, preserveModificationDate: true)
        try expectClean(url, file: "cleared")
        // The copy kept next to it still holds the private data, which is why the dialog warns about it.
        #expect(!leaks(in: try #require(try exifTags(originalCopy(of: url)))).isEmpty)
    }

    @Test func addingAFolderSkipsOnlyTheAppsCopies() async throws {
        let folder = tempDir.appendingPathComponent("album")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let song = folder.appendingPathComponent("song.mp3")
        let lookalike = folder.appendingPathComponent("live-original.mp3")
        for url in [song, lookalike] {
            try FileManager.default.copyItem(at: ProviderTests.fixtures.appendingPathComponent("sample.mp3"), to: url)
        }
        let item = load(song)
        item.stage(.text("Title"), for: .general(.title))
        try await save(item)
        let state = AppState()
        await state.addURLs([folder]).value
        #expect(state.files.map(\.name).sorted() == ["live-original.mp3", "song.mp3"])
        await state.addURLs([originalCopy(of: song)]).value
        #expect(state.files.count == 3)
    }

    // MARK: Updates

    @Test func updatesAskFirstAndAreVerified() throws {
        let plistURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any])
        #expect((plist["SUFeedURL"] as? String)?.hasPrefix("https://github.com/j-tap/meta-edit/") == true)
        #expect(plist["SUPublicEDKey"] as? String == "__UPDATE_PUBLIC_KEY__")
        // Never installs on its own: this is the file safety rule.
        #expect(plist["SUAllowsAutomaticUpdates"] as? Bool == false)
        #expect(plist["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
    }

    @Test func withoutAKeyTheAppOffersNoUpdates() {
        #expect(!AppUpdater.shared.isConfigured)
        AppUpdater.shared.start()
        #expect(!AppUpdater.shared.checksAutomatically)
    }

    // MARK: Previews

    @Test func previewsExistForDifferentKinds() async throws {
        for name in ["sample.jpg", "sample.png", "sample.pdf", "sample.txt", "sample.mp4"] {
            let image = await Thumbnails.image(for: try copy(name, as: "preview-\(name)"), revision: 1, side: 64, scale: 2)
            #expect(image != nil, "\(name)")
        }
    }

    // MARK: What the signature covers

    private func digest(_ data: Data, length: Int) -> Data {
        switch length {
        case 48: return Data(SHA384.hash(data: data))
        case 64: return Data(SHA512.hash(data: data))
        default: return Data(SHA256.hash(data: data))
        }
    }

    private func mapValue(_ value: CBOR?, _ key: String) -> CBOR? {
        var current = value
        while case .tagged(_, let inner)? = current { current = inner }
        guard case .map(let entries)? = current else { return nil }
        for entry in entries {
            if case .text(key) = entry.key { return entry.value }
        }
        return nil
    }

    /// The checks a verifier makes before it looks at the signature, without a certificate or a trust list:
    /// whether the hash of the file matches the record, and whether the hashes in the claim match the assertions.
    private func bindingStatus(_ url: URL) throws -> (fileMatches: Bool, assertionsMatch: Bool, checked: Int)? {
        let file = try Data(contentsOf: url)
        guard let body = ImageContainer(file)?.items.first(where: { $0.name == ImageContainer.c2paName })?.body,
              let manifest = try JUMBFBox.parse(body).first?.children?.last(where: { $0.type == "jumb" }) else { return nil }
        let parts = manifest.children ?? []
        guard let assertions = parts.first(where: { $0.label == "c2pa.assertions" })?.children,
              let hashBox = assertions.first(where: { $0.label == "c2pa.hash.data" })?.children?.first(where: { $0.type == "cbor" }),
              let claimBox = parts.first(where: { $0.label?.hasPrefix("c2pa.claim") == true })?.children?.first(where: { $0.type == "cbor" }) else { return nil }

        let binding = try CBOR.decode(hashBox.payload)
        guard case .bytes(let expected)? = mapValue(binding, "hash") else { return nil }
        var ranges: [Range<Int>] = []
        if case .array(let items)? = mapValue(binding, "exclusions") {
            for item in items {
                guard case .unsigned(let start)? = mapValue(item, "start"), case .unsigned(let length)? = mapValue(item, "length") else { continue }
                ranges.append(Int(start)..<Int(start + length))
            }
        }
        var hashed = Data()
        var position = 0
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where range.lowerBound <= file.count {
            if range.lowerBound > position { hashed.append(file[position..<range.lowerBound]) }
            position = max(position, min(range.upperBound, file.count))
        }
        if position < file.count { hashed.append(file[position...]) }
        let fileMatches = digest(hashed, length: expected.count) == expected

        let claim = try CBOR.decode(claimBox.payload)
        var references: [CBOR] = []
        for key in ["assertions", "created_assertions", "gathered_assertions"] {
            if case .array(let items)? = mapValue(claim, key) { references += items }
        }
        var checked = 0
        var assertionsMatch = true
        for reference in references {
            guard case .text(let link)? = mapValue(reference, "url"), case .bytes(let hash)? = mapValue(reference, "hash"),
                  let name = link.split(separator: "/").last.map(String.init),
                  let assertion = assertions.first(where: { $0.label == name }) else { continue }
            checked += 1
            // The hash covers the superbox without its own 8-byte header.
            if digest(Data(assertion.serialized.dropFirst(8)), length: hash.count) != hash { assertionsMatch = false }
        }
        return (fileMatches, assertionsMatch, checked)
    }

    /// Runs on real files only: a made-up record has no valid hashes to compare.
    @Test func editsBreakTheHashesTheSignatureProtects() async throws {
        guard let folder = ProcessInfo.processInfo.environment["METAEDIT_C2PA_SAMPLES"] else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder).sorted() {
            let source = URL(fileURLWithPath: folder).appendingPathComponent(name)
            guard load(source).hasContentCredentials else { continue }
            func fresh(_ tag: String) throws -> URL {
                let url = tempDir.appendingPathComponent("\(tag)-\(name)")
                try FileManager.default.copyItem(at: source, to: url)
                return url
            }
            let original = try #require(try bindingStatus(source), "\(name)")
            print("[hash] \(name) original: \(original)")
            #expect(original.fileMatches, "\(name)")
            #expect(original.assertionsMatch, "\(name)")
            #expect(original.checked > 0, "\(name)")

            let titled = load(try fresh("title"))
            titled.stage(.text("New title"), for: .general(.title))
            try await save(titled)
            let afterTitle = try #require(try bindingStatus(titled.url), "\(name)")
            print("[hash] \(name) after title: \(afterTitle)")
            #expect(!afterTitle.fileMatches, "\(name)")

            // A value of an assertion that the claim lists, not of the claim itself.
            let edited = load(try fresh("value"))
            let label = try #require(edited.specs.compactMap { spec -> String? in
                if case .c2pa(let label) = spec.key, !label.hasPrefix("c2pa.claim"), spec.kind == .text { return label }
                return nil
            }.first, "\(name)")
            edited.stage(.text("Changed value"), for: .c2pa(label))
            try await save(edited)
            let afterValue = try #require(try bindingStatus(edited.url), "\(name)")
            print("[hash] \(name) after value: \(afterValue)")
            #expect(!afterValue.assertionsMatch, "\(name)")

            let tagged = load(try fresh("tags"))
            tagged.stage(.list(["Red"]), for: FileField.tags.key)
            try await save(tagged)
            let afterTags = try #require(try bindingStatus(tagged.url), "\(name)")
            print("[hash] \(name) after Finder tag: \(afterTags)")
            #expect(afterTags.fileMatches && afterTags.assertionsMatch, "\(name)")
        }
    }

    // MARK: Real files

    /// Runs on real files when METAEDIT_C2PA_SAMPLES names a folder of copies. They are not in the repository.
    @Test func realSamples() async throws {
        guard let folder = ProcessInfo.processInfo.environment["METAEDIT_C2PA_SAMPLES"] else { return }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        #expect(!names.isEmpty)
        for name in names {
            let source = URL(fileURLWithPath: folder).appendingPathComponent(name)
            let probe = load(source)
            guard probe.hasContentCredentials else {
                // Only tag names are printed: the values of real files stay private.
                let names = { (tags: [String]) in Set(tags.compactMap { $0.split(separator: ":").first.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") } }) }
                let copy = tempDir.appendingPathComponent("plain-\(name)")
                try FileManager.default.copyItem(at: source, to: copy)
                let before = names(try #require(try exifTags(copy)))
                let item = load(copy)
                #expect(item.canClearEmbeddedMetadata, "\(source.pathExtension)")
                item.stageClearAll()
                try await save(item)
                let after = names(try #require(try exifTags(copy)))
                let groups = ["[GPS]", "[ExifIFD]", "[IFD0]", "[IFD1]", "[XMP", "[IPTC]", "[MakerNotes]", "[Apple]", "[UserData]", "[ItemList]", "[Keys]", "[JUMBF]", "[CBOR]"]
                let left = after.filter { tag in groups.contains { tag.hasPrefix($0) } }
                #expect(left.isEmpty, "\(source.pathExtension): \(left)")
                print("[plain] .\(source.pathExtension): \(before.count) tags -> \(after.count); metadata groups left: \(left)")
                continue
            }
            let labels = probe.specs.compactMap { spec -> String? in
                if case .c2pa(let label) = spec.key { return label }
                return nil
            }
            print("[real] \(name): \(labels.count) values, e.g. \(labels.prefix(6))")
            #expect(!labels.isEmpty, "\(name)")
            let ext = source.pathExtension

            let edited = tempDir.appendingPathComponent("edited-\(name)")
            try FileManager.default.copyItem(at: source, to: edited)
            let pixelsBefore = try pixels(edited)
            let item = load(edited)
            let label = try #require(labels.first { item.spec(for: .c2pa($0))?.kind == .text })
            item.stage(.text("EDITED-BY-TEST"), for: .c2pa(label))
            item.stage(.text("TITLE-BY-TEST"), for: .general(.title))
            try await save(item)
            let tags = try #require(try exifTags(edited))
            #expect(tags.contains { $0.contains("EDITED-BY-TEST") }, "\(name)")
            #expect(try pixels(edited) == pixelsBefore, "\(name)")
            #expect(load(edited).values[.general(.title)] == .text("TITLE-BY-TEST"), "\(name)")
            #expect(load(edited).hasContentCredentials, "\(name)")

            let cleared = tempDir.appendingPathComponent("cleared.\(ext)")
            try? FileManager.default.removeItem(at: cleared)
            try FileManager.default.copyItem(at: source, to: cleared)
            let cleaning = load(cleared)
            cleaning.stageClearAll()
            try await save(cleaning)
            let left = try #require(try exifTags(cleared))
            #expect(!left.contains { $0.hasPrefix("[JUMBF]") || $0.hasPrefix("[CBOR]") }, "\(name): \(left)")
            #expect(try pixels(cleared) == pixelsBefore, "\(name)")
            print("[real] \(name): after clear: \(left)")
        }
    }
}

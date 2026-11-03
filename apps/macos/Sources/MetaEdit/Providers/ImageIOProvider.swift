import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Image metadata (XMP, Exif, IPTC) through ImageIO. Writing copies the image data losslessly and
/// replaces only the metadata segments; the pixels are never re-encoded.
///
/// Two ImageIO quirks are handled here: an XMP packet is only serialised when the `iio:hasXMP`
/// marker tag is present, and the IPTC IIM block is regenerated from XMP on write, so IPTC-only
/// values are mirrored into XMP before writing to keep them. Blocks ImageIO neither shows nor keeps, such as
/// C2PA and comments, are handled by ImageContainer.
struct ImageIOProvider: MetadataProvider {
    let id = ProviderID.imageIO

    private static let readableTypes = Set((CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [])
    private static let writableTypes = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
    /// Types other than JPEG and PNG that can be cleared completely. A test proves it for each one: ImageIO itself
    /// keeps camera tags when asked to drop them, and what stays in other formats may be invisible to it.
    private static let clearableTypes: Set<String> = ["public.heic", "public.heif"]
    // Core Foundation strings are not Sendable, so the static tables below hold Swift strings.
    private static let iioNamespace = "http://ns.apple.com/ImageIO/1.0/"

    private static let namespaces: [String: String] = [
        "dc": kCGImageMetadataNamespaceDublinCore as String,
        "xmp": kCGImageMetadataNamespaceXMPBasic as String,
        "xmpRights": kCGImageMetadataNamespaceXMPRights as String,
        "photoshop": kCGImageMetadataNamespacePhotoshop as String,
        "exif": kCGImageMetadataNamespaceExif as String,
        "exifEX": kCGImageMetadataNamespaceExifEX as String,
        "aux": kCGImageMetadataNamespaceExifAux as String,
        "tiff": kCGImageMetadataNamespaceTIFF as String,
        "Iptc4xmpCore": kCGImageMetadataNamespaceIPTCCore as String,
    ]

    private enum XMPShape: Sendable { case text, langAlt, seq, bag }

    /// A value in one of ImageIO's property dictionaries, such as the IPTC object name.
    private struct PropertyPath: Sendable {
        let dictionary: String
        let key: String

        func strings(in properties: [CFString: Any]) -> [String] {
            guard let values = properties[dictionary as CFString] as? [CFString: Any] else { return [] }
            return ImageIOProvider.strings(from: values[key as CFString] as CFTypeRef?)
        }
    }

    /// Where a field lives: an XMP path, read with an Exif or IPTC fallback.
    private struct Mapping: Sendable {
        let field: any FieldDefinition
        let path: String
        let shape: XMPShape
        let fallback: PropertyPath?

        init(_ field: any FieldDefinition, path: String, shape: XMPShape, fallback: (dictionary: CFString, key: CFString)?) {
            self.field = field
            self.path = path
            self.shape = shape
            self.fallback = fallback.map { PropertyPath(dictionary: $0.dictionary as String, key: $0.key as String) }
        }
    }

    private static let mappings: [Mapping] = [
        Mapping(GeneralField.title, path: "dc:title", shape: .langAlt,
                fallback: (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCObjectName)),
        Mapping(GeneralField.artist, path: "dc:creator", shape: .seq,
                fallback: (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFArtist)),
        Mapping(GeneralField.description, path: "dc:description", shape: .langAlt,
                fallback: (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCaptionAbstract)),
        Mapping(GeneralField.keywords, path: "dc:subject", shape: .bag,
                fallback: (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCKeywords)),
        Mapping(GeneralField.copyright, path: "dc:rights", shape: .langAlt,
                fallback: (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFCopyright)),
        Mapping(GeneralField.date, path: "photoshop:DateCreated", shape: .text,
                fallback: (kCGImagePropertyExifDictionary, kCGImagePropertyExifDateTimeOriginal)),
        Mapping(GeneralField.rating, path: "xmp:Rating", shape: .text, fallback: nil),
        Mapping(ImageField.headline, path: "photoshop:Headline", shape: .text,
                fallback: (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCHeadline)),
        Mapping(ImageField.credit, path: "photoshop:Credit", shape: .text,
                fallback: (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCredit)),
        Mapping(ImageField.source, path: "photoshop:Source", shape: .text,
                fallback: (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCSource)),
        Mapping(ImageField.city, path: "photoshop:City", shape: .text,
                fallback: (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCity)),
        Mapping(ImageField.state, path: "photoshop:State", shape: .text,
                fallback: (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCProvinceState)),
        Mapping(ImageField.country, path: "photoshop:Country", shape: .text,
                fallback: (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCountryPrimaryLocationName)),
        Mapping(ImageField.colorLabel, path: "xmp:Label", shape: .text, fallback: nil),
        Mapping(ImageField.software, path: "xmp:CreatorTool", shape: .text,
                fallback: (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFSoftware)),
        Mapping(ImageField.userComment, path: "exif:UserComment", shape: .text,
                fallback: (kCGImagePropertyExifDictionary, kCGImagePropertyExifUserComment)),
    ]

    private static let mappingsByKey = Dictionary(uniqueKeysWithValues: mappings.map { ($0.field.key, $0) })

    /// IPTC datasets ImageIO regenerates from an XMP property, so they are written through that property.
    private static let mappingsByIPTCName: [String: Mapping] = {
        let iptc = mappings.filter { $0.fallback?.dictionary == kCGImagePropertyIPTCDictionary as String }
        return Dictionary(iptc.compactMap { mapping in mapping.fallback.map { ($0.key, mapping) } }, uniquingKeysWith: { first, _ in first })
    }()

    func supports(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) else { return false }
        return Self.readableTypes.contains(type.identifier)
    }

    // MARK: Read

    func read(url: URL) throws -> ProviderData {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
            throw MetadataError(tr("ImageIO could not open %@", url.lastPathComponent))
        }
        let type = CGImageSourceGetType(source).map { $0 as String } ?? ""
        let writable = Self.writableTypes.contains(type)
        let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]

        var data = ProviderData()
        for mapping in Self.mappings {
            let strings = Self.currentStrings(for: mapping, metadata: metadata, properties: properties)
            data.add(mapping.field.spec(for: .image, writable: writable), FieldValue(strings: strings, kind: mapping.field.kind))
        }

        for (field, text) in Self.technical(properties) {
            data.add(field.spec(), .text(text))
        }

        // Raw tags keep the order they are added in: XMP by path, then IPTC by name.
        if let metadata {
            var tags: [(path: String, strings: [String], kind: FieldKind)] = []
            CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, nil) { path, tag in
                let path = path as String
                guard !path.hasPrefix("iio:") else { return true }
                // A structure, such as an entry of xmpMM:History, shows each of its values as a field.
                if Self.holdsStructures(tag) {
                    tags += Self.nestedValues(of: path, in: metadata).map { ($0.path, $0.strings, .text) }
                    return true
                }
                let strings = Self.strings(from: CGImageMetadataTagCopyValue(tag))
                guard !strings.isEmpty else { return true }
                switch CGImageMetadataTagGetType(tag) {
                case .string, .default, .alternateText:
                    tags.append((path, strings, .text))
                case .arrayOrdered, .arrayUnordered, .alternateArray:
                    tags.append((path, strings, .list))
                default:
                    break
                }
                return true
            }
            for tag in tags.sorted(by: { $0.path < $1.path }) {
                data.add(.raw(.xmp(tag.path), label: tag.path, kind: tag.kind, writable: writable, order: data.specs.count),
                         FieldValue(strings: tag.strings, kind: tag.kind))
            }
        }
        if let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            for (name, value) in iptc.sorted(by: { ($0.key as String) < ($1.key as String) }) {
                let strings = Self.strings(from: value as CFTypeRef?)
                guard !strings.isEmpty else { continue }
                let kind: FieldKind = strings.count > 1 ? .list : .text
                let isWritable = writable && Self.mappingsByIPTCName[name as String] != nil
                data.add(.raw(.iptc(name as String), label: "IPTC " + (name as String), kind: kind, writable: isWritable, order: data.specs.count),
                         FieldValue(strings: strings, kind: kind))
            }
        }

        let container = (try? Data(contentsOf: url, options: .mappedIfSafe)).flatMap { ImageContainer($0) }
        if let container { Self.addContainerFields(of: container, to: &data) }
        if container != nil || Self.clearableTypes.contains(type) {
            data.add(.embeddedMetadata, .text(FieldSpec.presentValue))
        }
        if writable, properties[kCGImagePropertyGPSDictionary] != nil {
            data.add(.embeddedLocation, .text(FieldSpec.presentValue))
        }
        return data
    }

    /// Fields for what only the file itself shows: C2PA values, comments, PNG text and binary blocks.
    private static func addContainerFields(of container: ImageContainer, to data: inout ProviderData) {
        for item in container.items {
            guard let name = item.name else { continue }
            if name == ImageContainer.c2paName {
                data.add(FieldSpec(key: .container(name), label: name, group: .credentials, kind: .block, order: 0), .text(FieldSpec.presentValue))
                let leaves = container.c2paStore?.leaves ?? []
                for (order, leaf) in leaves.enumerated() {
                    data.add(FieldSpec(key: .c2pa(leaf.label), label: leaf.label, group: .credentials, kind: leaf.kind, order: order + 1), leaf.value)
                }
            } else if case .text(let text) = item.role {
                let kind: FieldKind = text.contains("\n") ? .multiline : .text
                data.add(.raw(.container(name), label: name, kind: kind, writable: true, order: data.specs.count), FieldValue(strings: [text], kind: kind))
            } else {
                data.add(.raw(.container(name), label: name, kind: .block, writable: true, order: data.specs.count), .text(FieldSpec.presentValue))
            }
        }
    }

    private static func holdsStructures(_ tag: CGImageMetadataTag) -> Bool {
        switch CGImageMetadataTagGetType(tag) {
        case .structure:
            return true
        case .arrayOrdered, .arrayUnordered, .alternateArray:
            guard let items = CGImageMetadataTagCopyValue(tag) as? [CGImageMetadataTag] else { return false }
            return items.contains { CGImageMetadataTagGetType($0) == .structure || holdsStructures($0) }
        default:
            return false
        }
    }

    /// Plain values under `root`, each with the full path that reads and writes it.
    private static func nestedValues(of root: String, in metadata: CGImageMetadata) -> [(path: String, strings: [String])] {
        var result: [(path: String, strings: [String])] = []
        let options = [kCGImageMetadataEnumerateRecursively: true] as CFDictionary
        CGImageMetadataEnumerateTagsUsingBlock(metadata, root as CFString, options) { path, tag in
            let path = path as String
            let full = path.hasPrefix(root) ? path : (path.hasPrefix("[") ? root + path : root + "." + path)
            switch CGImageMetadataTagGetType(tag) {
            case .string, .default:
                let strings = strings(from: CGImageMetadataTagCopyValue(tag))
                if !strings.isEmpty { result.append((full, strings)) }
            default:
                break
            }
            return true
        }
        return result
    }

    /// XMP value first, then the Exif / IPTC fallback.
    private static func currentStrings(for mapping: Mapping, metadata: CGImageMetadata?, properties: [CFString: Any]) -> [String] {
        if let metadata, let tag = CGImageMetadataCopyTagWithPath(metadata, nil, mapping.path as CFString) {
            let strings = strings(from: CGImageMetadataTagCopyValue(tag))
            if !strings.isEmpty { return strings }
        }
        return mapping.fallback?.strings(in: properties) ?? []
    }

    private static func strings(from value: CFTypeRef?) -> [String] {
        guard let value else { return [] }
        switch CFGetTypeID(value) {
        case CFStringGetTypeID():
            let string = value as! String
            return string.isEmpty ? [] : [string]
        case CFNumberGetTypeID():
            return [(value as! NSNumber).stringValue]
        case CFBooleanGetTypeID():
            return [(value as! Bool) ? "True" : "False"]
        case CFArrayGetTypeID():
            return (value as! [Any]).flatMap { strings(from: $0 as CFTypeRef) }
        case CFDictionaryGetTypeID():
            return (value as! [String: Any]).sorted { $0.key < $1.key }.flatMap { strings(from: $0.value as CFTypeRef) }
        case CGImageMetadataTagGetTypeID():
            return strings(from: CGImageMetadataTagCopyValue(value as! CGImageMetadataTag))
        default:
            return []
        }
    }

    private static func technical(_ properties: [CFString: Any]) -> [(ImageField, String)] {
        var result: [(ImageField, String)] = []
        if let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int {
            result.append((.dimensions, "\(width) × \(height)"))
        }
        if let dpi = properties[kCGImagePropertyDPIWidth] as? Double, dpi > 0 {
            result.append((.resolution, "\(Int(dpi.rounded())) dpi"))
        }
        if let model = properties[kCGImagePropertyColorModel] as? String {
            let depth = (properties[kCGImagePropertyDepth] as? Int).map { " \($0)-bit" } ?? ""
            result.append((.colorModel, model + depth))
        }
        if let profile = properties[kCGImagePropertyProfileName] as? String {
            result.append((.colorProfile, profile))
        }
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, orientation != 1 {
            result.append((.orientation, "\(orientation)"))
        }
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let make = tiff[kCGImagePropertyTIFFMake] as? String ?? ""
        let model = tiff[kCGImagePropertyTIFFModel] as? String ?? ""
        if !make.isEmpty || !model.isEmpty {
            let camera = model.hasPrefix(make) ? model : [make, model].filter { !$0.isEmpty }.joined(separator: " ")
            result.append((.camera, camera))
        }
        if let lens = exif[kCGImagePropertyExifLensModel] as? String, !lens.isEmpty {
            result.append((.lens, lens))
        }
        var exposure: [String] = []
        if let time = exif[kCGImagePropertyExifExposureTime] as? Double, time > 0 {
            exposure.append(time >= 1 ? String(format: "%g s", time) : "1/\(Int((1 / time).rounded())) s")
        }
        if let fNumber = exif[kCGImagePropertyExifFNumber] as? Double, fNumber > 0 {
            exposure.append(String(format: "f/%g", fNumber))
        }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first {
            exposure.append("ISO \(iso)")
        }
        if let focal = exif[kCGImagePropertyExifFocalLength] as? Double, focal > 0 {
            exposure.append(String(format: "%g mm", focal))
        }
        if !exposure.isEmpty {
            result.append((.exposure, exposure.joined(separator: ", ")))
        }
        if let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           let latitude = gps[kCGImagePropertyGPSLatitude] as? Double,
           let longitude = gps[kCGImagePropertyGPSLongitude] as? Double {
            let latitudeSign = (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -1.0 : 1.0
            let longitudeSign = (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -1.0 : 1.0
            result.append((.gps, String(format: "%.5f, %.5f", latitude * latitudeSign, longitude * longitudeSign)))
        }
        return result
    }

    // MARK: Write

    func write(url: URL, changes: [FieldKey: FieldValue?]) throws -> URL {
        let original = try Data(contentsOf: url, options: .mappedIfSafe)
        let container = ImageContainer(original)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).metaedit-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: temporary) }

        if changes[.embeddedMetadata] != nil {
            try writeWithoutMetadata(url: url, container: container, to: temporary)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            return url
        }

        var blocks: [String: FieldValue?] = [:]
        var credentials: [String: FieldValue?] = [:]
        var imageChanges: [FieldKey: FieldValue?] = [:]
        for (key, value) in changes {
            switch key {
            case .container(let name): blocks[name] = .some(value)
            case .c2pa(let label): credentials[label] = .some(value)
            default: imageChanges[key] = .some(value)
            }
        }

        var base = original
        if !imageChanges.isEmpty {
            try writeThroughImageIO(url: url, changes: imageChanges, to: temporary)
            guard container != nil else {
                try Self.checkLocationIsGone(changes, in: temporary, of: url)
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
                return url
            }
            base = try Data(contentsOf: temporary)
        }
        guard let container else { return url }
        guard var result = ImageContainer(base) else {
            throw MetadataError(tr("ImageIO could not open %@", url.lastPathComponent))
        }
        if !imageChanges.isEmpty { result.restoreBlocks(from: container) }
        if changes[.embeddedLocation] != nil { result.removeLocationFromExif() }
        if changes[.embeddedLocation] != nil, let store = result.c2paStore {
            // A record may hold the coordinates too, as values of an Exif assertion.
            for leaf in store.leaves where ["gps", "location"].contains(where: leaf.label.lowercased().contains) {
                credentials[leaf.label] = .some(nil)
            }
        }
        if !credentials.isEmpty, var store = result.c2paStore {
            try store.apply(credentials)
            result.setC2PAStore(store)
        }
        for (name, value) in blocks { result.apply(value, toItemNamed: name) }
        try result.serialized.write(to: temporary)
        try Self.checkLocationIsGone(changes, in: temporary, of: url)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        return url
    }

    private static func checkLocationIsGone(_ changes: [FieldKey: FieldValue?], in written: URL, of url: URL) throws {
        guard changes[.embeddedLocation] != nil,
              let source = CGImageSourceCreateWithURL(written as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyGPSDictionary] != nil else { return }
        throw MetadataError(tr("Could not remove all metadata from %@. The file was not changed.", url.lastPathComponent))
    }

    /// Writes the image without its metadata to `temporary`, and refuses the result if anything identifying is left.
    private func writeWithoutMetadata(url: URL, container: ImageContainer?, to temporary: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let type = CGImageSourceGetType(source) else {
            throw MetadataError(tr("ImageIO could not open %@", url.lastPathComponent))
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        if var container {
            container.removeAllMetadata(orientation: orientation)
            try container.serialized.write(to: temporary)
        } else {
            guard Self.clearableTypes.contains(type as String) else {
                throw MetadataError(tr("ImageIO cannot write %@ files", url.pathExtension.uppercased()))
            }
            do {
                try HEIFContainer.removingMetadata(from: Data(contentsOf: url)).write(to: temporary)
            } catch {
                throw MetadataError(tr("Could not remove all metadata from %@. The file was not changed.", url.lastPathComponent))
            }
        }
        guard !Self.holdsIdentifyingMetadata(temporary) else {
            throw MetadataError(tr("Could not remove all metadata from %@. The file was not changed.", url.lastPathComponent))
        }
    }

    /// Values that say something about the person, the device or the place, as ImageIO sees them after a clear.
    private static func holdsIdentifyingMetadata(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return true }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        if properties[kCGImagePropertyGPSDictionary] != nil || properties[kCGImagePropertyIPTCDictionary] != nil { return true }
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let identifyingTIFF = [
            kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFCopyright,
            kCGImagePropertyTIFFSoftware, kCGImagePropertyTIFFImageDescription, kCGImagePropertyTIFFDateTime, kCGImagePropertyTIFFHostComputer,
        ]
        if identifyingTIFF.contains(where: { tiff[$0] != nil }) { return true }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let identifyingExif = [
            kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifUserComment,
            kCGImagePropertyExifLensModel, kCGImagePropertyExifBodySerialNumber, kCGImagePropertyExifCameraOwnerName,
            kCGImagePropertyExifMakerNote,
        ]
        return identifyingExif.contains { exif[$0] != nil }
    }

    /// Writes ImageIO's metadata changes to `temporary`. The pixels are copied, not re-encoded.
    private func writeThroughImageIO(url: URL, changes: [FieldKey: FieldValue?], to temporary: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let type = CGImageSourceGetType(source) else {
            throw MetadataError(tr("ImageIO could not open %@", url.lastPathComponent))
        }
        guard Self.writableTypes.contains(type as String) else {
            throw MetadataError(tr("ImageIO cannot write %@ files", url.pathExtension.uppercased()))
        }
        let existing = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        guard let metadata = existing.map({ CGImageMetadataCreateMutableCopy($0) }) ?? CGImageMetadataCreateMutable() else {
            throw MetadataError(tr("Could not prepare metadata"))
        }
        var error: Unmanaged<CFError>?
        for (prefix, namespace) in Self.namespaces {
            _ = CGImageMetadataRegisterNamespaceForPrefix(metadata, namespace as CFString, prefix as CFString, &error)
            error = nil
        }
        if CGImageMetadataCopyTagWithPath(metadata, nil, "iio:hasXMP" as CFString) == nil {
            _ = CGImageMetadataRegisterNamespaceForPrefix(metadata, Self.iioNamespace as CFString, "iio" as CFString, &error)
            error = nil
            _ = CGImageMetadataSetValueWithPath(metadata, nil, "iio:hasXMP" as CFString, kCFBooleanTrue)
        }

        // Keep IPTC-only values: ImageIO rebuilds the IPTC block from XMP, so mirror them into XMP first.
        for mapping in Self.mappings where mapping.fallback?.dictionary == kCGImagePropertyIPTCDictionary as String {
            let hasXMP = existing.flatMap { CGImageMetadataCopyTagWithPath($0, nil, mapping.path as CFString) } != nil
            guard !hasXMP, let strings = mapping.fallback?.strings(in: properties), !strings.isEmpty else { continue }
            try apply(FieldValue(strings: strings, kind: mapping.field.kind), path: mapping.path, shape: mapping.shape, to: metadata)
        }

        var removesLocation = false
        for (key, value) in changes {
            if key == .embeddedLocation {
                removesLocation = true
                var paths: [String] = []
                CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, nil) { path, _ in
                    if (path as String).contains("GPS") { paths.append(path as String) }
                    return true
                }
                paths.forEach { _ = CGImageMetadataRemoveTagWithPath(metadata, nil, $0 as CFString) }
            } else if case .xmp(let path) = key {
                let fallbackShape: XMPShape
                if case .list? = value { fallbackShape = .seq } else { fallbackShape = .text }
                let shape = Self.shape(ofExisting: path, in: existing) ?? fallbackShape
                try apply(value, path: path, shape: shape, to: metadata)
            } else if case .iptc(let name) = key, let mapping = Self.mappingsByIPTCName[name] {
                try apply(value, path: mapping.path, shape: mapping.shape, to: metadata)
            } else if let mapping = Self.mappingsByKey[key] {
                try apply(value, path: mapping.path, shape: mapping.shape, to: metadata)
            }
        }

        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, type, 1, nil) else {
            throw MetadataError(tr("Could not create %@", temporary.lastPathComponent))
        }
        var options: [CFString: Any] = [kCGImageDestinationMetadata: metadata, kCGImageDestinationMergeMetadata: false]
        if removesLocation { options[kCGImageMetadataShouldExcludeGPS] = true }
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &error) else {
            let reason = error?.takeRetainedValue().localizedDescription ?? tr("unknown error")
            throw MetadataError(tr("ImageIO could not write %@: %@", url.lastPathComponent, reason))
        }
    }

    private static func shape(ofExisting path: String, in metadata: CGImageMetadata?) -> XMPShape? {
        guard let metadata, let tag = CGImageMetadataCopyTagWithPath(metadata, nil, path as CFString) else { return nil }
        switch CGImageMetadataTagGetType(tag) {
        case .alternateText: return .langAlt
        case .arrayOrdered: return .seq
        case .arrayUnordered, .alternateArray: return .bag
        default: return .text
        }
    }

    private func apply(_ value: FieldValue?, path: String, shape: XMPShape, to metadata: CGMutableImageMetadata) throws {
        let strings = value?.strings ?? []
        guard !strings.isEmpty else {
            _ = CGImageMetadataRemoveTagWithPath(metadata, nil, path as CFString)
            return
        }
        let ok: Bool
        switch shape {
        case .text:
            ok = CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, strings.joined(separator: FieldValue.separator) as CFString)
        case .langAlt:
            _ = CGImageMetadataRemoveTagWithPath(metadata, nil, path as CFString)
            ok = CGImageMetadataSetValueWithPath(metadata, nil, "\(path)[x-default]" as CFString, strings.joined(separator: FieldValue.separator) as CFString)
        case .seq, .bag:
            let parts = path.split(separator: ":", maxSplits: 1).map(String.init)
            // A namespace outside the table is known from the tag that already uses it.
            let existing = CGImageMetadataCopyTagWithPath(metadata, nil, path as CFString).flatMap { CGImageMetadataTagCopyNamespace($0) as String? }
            guard parts.count == 2, let namespace = Self.namespaces[parts[0]] ?? existing else {
                throw MetadataError(tr("Unknown XMP namespace in %@", path))
            }
            let tagType: CGImageMetadataType = shape == .seq ? .arrayOrdered : .arrayUnordered
            guard let tag = CGImageMetadataTagCreate(namespace as CFString, parts[0] as CFString, parts[1] as CFString, tagType, strings as CFArray) else {
                throw MetadataError(tr("Could not create tag %@", path))
            }
            ok = CGImageMetadataSetTagWithPath(metadata, nil, path as CFString, tag)
        }
        guard ok else { throw MetadataError(tr("Could not set %@", path)) }
    }
}

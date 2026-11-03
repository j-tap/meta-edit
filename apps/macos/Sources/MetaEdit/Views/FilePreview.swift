import AppKit
@preconcurrency import QuickLookThumbnailing
import SwiftUI

/// Thumbnails from Quick Look, which knows pictures, documents, text and video. Kept by file and revision.
@MainActor
enum Thumbnails {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(for url: URL, revision: Int, side: CGFloat, scale: CGFloat) async -> NSImage? {
        let key = "\(url.path)#\(revision)#\(Int(side))" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: side, height: side), scale: scale, representationTypes: .all
        )
        let thumbnail: CGImage? = await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                continuation.resume(returning: representation?.cgImage)
            }
        }
        guard let thumbnail else { return nil }
        let image = NSImage(cgImage: thumbnail, size: .zero)
        cache.setObject(image, forKey: key)
        return image
    }
}

/// A thumbnail of the file in a `side` × `side` square; the file icon until it is ready or if there is none.
struct FilePreview: View {
    @Environment(\.displayScale) private var scale
    let file: FileItem
    let side: CGFloat
    @ViewState private var thumbnail: NSImage?

    var body: some View {
        Image(nsImage: thumbnail ?? file.icon)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: side > 64 ? 6 : 3))
            .task(id: "\(file.url.path)#\(file.revision)") {
                let image = await Thumbnails.image(for: file.url, revision: file.revision, side: side, scale: scale)
                if let image { thumbnail = image }
            }
    }
}

/// Shows what the selection is: one large preview, or a strip when several files are selected.
struct PreviewSection: View {
    private static let singleSide: CGFloat = 240
    private static let stripSide: CGFloat = 96

    let files: [FileItem]

    var body: some View {
        if files.count == 1 {
            FilePreview(file: files[0], side: Self.singleSide)
                .frame(maxWidth: .infinity)
            if let coordinates = files[0].coordinates {
                // A new identity per file, so a map opened for one file does not stay open for the next.
                LocationSection(coordinates: coordinates).id(files[0].id)
            }
        } else {
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(files) { file in
                        VStack(spacing: 4) {
                            FilePreview(file: file, side: Self.stripSide)
                            Text(file.name)
                                .font(.caption2)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(width: Self.stripSide)
                        }
                        .help(file.name)
                    }
                }
            }
        }
    }
}

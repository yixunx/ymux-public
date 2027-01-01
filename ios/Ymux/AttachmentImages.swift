import CryptoKit
import ImageIO
import SwiftUI
import UIKit
import YmuxProtocol

/// A discussion entry's Markdown split around its images: `![…](assets/…)`, which is how
/// an image pasted on the Mac or sent from a phone appears. Other text, including links to
/// attached files and images on the web, stays Markdown.
enum DiscussionParts {
    enum Part: Equatable { case text(String), image(path: String) }
    private static let image = try! NSRegularExpression(pattern: #"!\[[^\]\n]*\]\((assets/[^\s)]+)\)"#)

    static func split(_ markdown: String) -> [Part] {
        let ns = markdown as NSString
        var parts: [Part] = [], last = 0
        func text(_ end: Int) {
            let piece = ns.substring(with: NSRange(location: last, length: end - last)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { parts.append(.text(piece)) }
        }
        for match in image.matches(in: markdown, range: NSRange(location: 0, length: ns.length)) {
            let path = ns.substring(with: match.range(at: 1))
            // The host refuses these anyway; leave them as written.
            guard !path.split(separator: "/").contains(".."), !path.contains("%"), !path.contains("\\") else { continue }
            text(match.range.location)
            parts.append(.image(path: path))
            last = match.range.location + match.range.length
        }
        text(ns.length)
        return parts
    }
}

/// Discussion images, fetched from the Mac once and kept on disk (Caches), since an
/// attachment's path names a new file each time and never changes. Thumbnails are
/// decoded small with ImageIO and kept in memory; the full picture is decoded only for
/// the viewer, at most `fullPixels` on its longer side.
@MainActor final class AttachmentImages {
    static let thumbnailPixels: CGFloat = 720, fullPixels: CGFloat = 4096
    /// The `goalID` that names the goal manager's discussion (#325); goal IDs are UUIDs.
    static let manager = "manager"
    static let quickChat = "quickChat"
    /// The disk cache is trimmed to this, oldest first, when the app starts.
    static let diskLimit = 200 * 1024 * 1024

    let directory: URL
    private let thumbnails = NSCache<NSString, UIImage>()
    private var downloads: [String: Task<URL?, Never>] = [:]

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("attachments")) {
        self.directory = directory
        thumbnails.totalCostLimit = 64 * 1024 * 1024
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let directory = directory
        Task.detached(priority: .background) { Self.trim(directory, to: Self.diskLimit) }
    }

    func file(goalID: String, path: String) -> URL {
        let digest = SHA256.hash(data: Data((goalID + "\n" + path).utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest)
    }

    /// The cached file, downloading it with `fetch` first if needed. Two views asking for
    /// the same image share one download. Nil when it can't be had now (offline, refused).
    func local(goalID: String, path: String, fetch: @escaping @Sendable () async throws -> Data) async -> URL? {
        let url = file(goalID: goalID, path: path)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        if let running = downloads[url.path] { return await running.value }
        let task = Task<URL?, Never> {
            guard let data = try? await fetch() else { return nil }
            // Off the main thread: a pasted screenshot can be several megabytes.
            return await Task.detached { (try? data.write(to: url, options: .atomic)) == nil ? nil : url }.value
        }
        downloads[url.path] = task
        defer { downloads[url.path] = nil }
        return await task.value
    }

    func thumbnail(goalID: String, path: String, fetch: @escaping @Sendable () async throws -> Data) async -> UIImage? {
        let key = file(goalID: goalID, path: path).lastPathComponent as NSString
        if let image = thumbnails.object(forKey: key) { return image }
        guard let url = await local(goalID: goalID, path: path, fetch: fetch),
              let image = await Self.decode(url, longest: Self.thumbnailPixels) else { return nil }
        thumbnails.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        return image
    }

    func full(goalID: String, path: String, fetch: @escaping @Sendable () async throws -> Data) async -> UIImage? {
        guard let url = await local(goalID: goalID, path: path, fetch: fetch) else { return nil }
        return await Self.decode(url, longest: Self.fullPixels)
    }

    /// Decodes at most `longest` pixels on the longer side, upright, off the main thread,
    /// without first decoding the whole file.
    nonisolated static func decode(_ url: URL, longest: CGFloat) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: longest] as CFDictionary) else { return nil }
            return UIImage(cgImage: image)
        }.value
    }

    func clear() {
        thumbnails.removeAllObjects()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    nonisolated static func trim(_ directory: URL, to limit: Int) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        let sized = files.compactMap { url -> (URL, Int, Date)? in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 > $1.2 }
        var total = 0
        for (url, size, _) in sized { total += size; if total > limit { try? FileManager.default.removeItem(at: url) } }
    }
}

/// An entry's Markdown with its images shown. With a Mac that can't send images, the
/// text is shown as before (an image reads as its name, "Image").
struct DiscussionText: View {
    let markdown: String
    let goalID: String
    let model: AppModel?
    var body: some View {
        if let model, model.showsImages(goalID: goalID) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(DiscussionParts.split(markdown).enumerated()), id: \.offset) { _, part in
                    switch part {
                    // Tables and blocks as everywhere else (MarkdownView).
                    case .text(let text): MarkdownView(text, selectRanges: goalID != AttachmentImages.manager && goalID != AttachmentImages.quickChat)
                    case .image(let path): AttachmentThumbnail(model: model, goalID: goalID, path: path)
                    }
                }
            }
        } else {
            MarkdownView(markdown, selectRanges: goalID != AttachmentImages.manager && goalID != AttachmentImages.quickChat)
        }
    }
}

/// An image in the discussion: a fixed-height box, so loading doesn't move the page,
/// and a tap opens it full screen.
struct AttachmentThumbnail: View {
    let model: AppModel; let goalID: String; let path: String
    @State private var image: UIImage?
    @State private var failed = false
    @State private var viewing = false
    static let height: CGFloat = 180

    var body: some View {
        Group {
            if let image {
                Button { viewing = true } label: {
                    Image(uiImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: .infinity, maxHeight: Self.height, alignment: .leading)
                }
                .buttonStyle(.plain).accessibilityLabel("Image").accessibilityHint("Opens it full screen").accessibilityIdentifier("discussionImage")
            } else {
                RoundedRectangle(cornerRadius: 8).fill(.secondary.opacity(0.12)).frame(width: 220, height: Self.height)
                    .overlay {
                        if failed {
                            Label(model.connection == .connected ? "Image unavailable" : "Image: loads when your Mac is reachable", systemImage: "photo")
                                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(8)
                        } else { ProgressView() }
                    }
                    .accessibilityIdentifier("discussionImagePending")
            }
        }
        .frame(height: Self.height, alignment: .leading)
        // Tries again when the Mac becomes reachable.
        .task(id: model.connection == .connected) {
            guard image == nil else { return }
            image = await model.thumbnail(goalID: goalID, path: path)
            failed = image == nil
        }
        .fullScreenCover(isPresented: $viewing) { ImageViewer(model: model, goalID: goalID, path: path, preview: image) }
    }
}

/// The picture full screen: pinch or double-tap to zoom, Done to close. It shows the
/// thumbnail until the full picture is decoded.
struct ImageViewer: View {
    let model: AppModel; let goalID: String; let path: String; let preview: UIImage?
    @State private var image: UIImage?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let shown = image ?? preview { ZoomableImage(image: shown).ignoresSafeArea(edges: .bottom) }
                if image == nil { ProgressView().tint(.white) }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("closeImage") } }
            .toolbarBackground(.black, for: .navigationBar).toolbarColorScheme(.dark, for: .navigationBar)
            .accessibilityIdentifier("imageViewer")
        }
        .task { image = await model.fullImage(goalID: goalID, path: path) }
    }
}

/// UIScrollView's zooming, which SwiftUI doesn't have for an image.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1; scroll.maximumZoomScale = 8
        scroll.showsVerticalScrollIndicator = false; scroll.showsHorizontalScrollIndicator = false
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit; view.frame = scroll.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.isAccessibilityElement = true; view.accessibilityLabel = "Image"; view.accessibilityIdentifier = "zoomableImage"
        scroll.addSubview(view)
        context.coordinator.view = view
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        return scroll
    }
    func updateUIView(_ scroll: UIScrollView, context: Context) { context.coordinator.view?.image = image }
    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var view: UIImageView?
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { view }
        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard let scroll = gesture.view as? UIScrollView else { return }
            if scroll.zoomScale > 1 { scroll.setZoomScale(1, animated: true); return }
            let point = gesture.location(in: view), size = CGSize(width: scroll.bounds.width / 3, height: scroll.bounds.height / 3)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }
}

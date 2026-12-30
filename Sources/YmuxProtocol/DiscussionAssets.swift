import Foundation

/// Links to files pasted into a discussion or a prompt: `assets/<name>` beside it, shown through `ymux-asset:` URLs.
public enum DiscussionAssets {
    public static func imageURL(_ source: String) -> URL? {
        guard source.hasPrefix("assets/"), !source.contains("\\"), !source.contains("%"),
              !source.split(separator: "/").contains(".."), !source.contains("?"), !source.contains("#") else { return nil }
        var parts = URLComponents(); parts.scheme = "ymux-asset"; parts.host = "image"; parts.path = "/" + source
        return parts.url
    }
    public static func attachmentURL(_ source: String) -> URL? {
        guard source.hasPrefix("assets/"), let image = imageURL(source) else { return nil }
        var parts = URLComponents(url: image, resolvingAgainstBaseURL: false)!
        parts.host = "file"
        return parts.url
    }
    public static func attachmentFile(_ url: URL, directory: URL) -> URL? {
        guard url.scheme == "ymux-asset", url.host == "file", url.query == nil, url.fragment == nil,
              let expected = attachmentURL(String(url.path.dropFirst())), expected == url else { return nil }
        let root = directory.appendingPathComponent("assets").standardizedFileURL
        let file = directory.appendingPathComponent(String(url.path.dropFirst())).standardizedFileURL
        guard root == root.resolvingSymlinksInPath(), file == file.resolvingSymlinksInPath(),
              file.path.hasPrefix(root.path + "/"),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return file
    }
}

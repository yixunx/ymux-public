import Foundation

/// Resolves this Mac's settings to a desktop VS Code link. The connect command
/// is recognized as text, without running it or looking up the SSH configuration.
public enum VSCodeRemoteLocation: Equatable, Sendable {
    case ssh(host: String, user: String? = nil, port: Int? = nil)
    case template(String)

    public init?(host: RemoteHostConfig) {
        let override = host.vsCodeRemote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if override.isEmpty {
            guard let inferred = Self.infer(host.command) else { return nil }
            self = inferred
        } else if let destination = Self.sshDestination(override) {
            self = destination
        } else {
            let template = Self.template(override)
            guard template.url(for: "/path/to/checkout", directory: true) != nil else { return nil }
            self = template
        }
    }

    public static func infer(_ command: String) -> Self? {
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let words = literalWords(text), words.count >= 3 else { return nil }
        let commandTail = Array(words.suffix(2))
        let prefix: ArraySlice<String>
        let remote: [String]
        if commandTail.last == "connect" {
            prefix = words.dropLast(2)
            remote = commandTail
        } else if let tail = words.last.flatMap(literalWords) {
            prefix = words.dropLast()
            remote = tail
        } else {
            return nil
        }
        guard remote.count == 2, remote[1] == "connect",
              remote[0] == "ymuxd" || remote[0].hasSuffix("/ymuxd") else { return nil }

        if prefix.first == "ssh" {
            switch prefix.count {
            case 2:
                let target = prefix[1]
                return sshDestination(target.hasPrefix("ssh://") ? String(target.dropFirst(6)) : target)
            case 3 where prefix[1] == "--": return sshDestination(prefix[2])
            case 3 where prefix[1].hasPrefix("-p"):
                guard let port = sshPort(String(prefix[1].dropFirst(2))) else { return nil }
                return sshDestination(prefix[2], port: port)
            case 4 where prefix[1] == "-p":
                guard let port = sshPort(prefix[2]) else { return nil }
                return sshDestination(prefix[3], port: port)
            default: return nil
            }
        }
        guard prefix.starts(with: ["coder", "ssh"]),
              prefix.count == 3 || (prefix.count == 4 && prefix[3] == "--"),
              prefix[2].wholeMatch(of: #/[a-zA-Z0-9_][a-zA-Z0-9_.-]*(?:\/[a-zA-Z0-9_][a-zA-Z0-9_.-]*)?/#) != nil else { return nil }
        // Coder's SSH proxy parses owner--workspace as owner/workspace.
        return .ssh(host: "coder." + prefix[2].replacingOccurrences(of: "/", with: "--"))
    }

    public func url(for path: String, directory: Bool = false, line: Int? = nil) -> URL? {
        guard path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !path.split(separator: "/").contains("..") else { return nil }
        switch self {
        case let .ssh(host, user, port):
            var target = host
            if user != nil || port != nil || host.hasPrefix("[") {
                // Remote - SSH uses hex-encoded JSON for explicit login details.
                let destination = SSHLogin(hostName: host, user: user, port: port)
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                guard let data = try? encoder.encode(destination) else { return nil }
                target = data.map { String(format: "%02x", $0) }.joined()
            }
            var url = URLComponents()
            url.scheme = "vscode"
            url.host = "vscode-remote"
            url.path = "/ssh-remote+" + target + Self.remotePath(path, directory: directory, line: line)
            return url.url
        case .template(let template):
            let marker = "{path}"
            let pieces = template.components(separatedBy: marker)
            guard pieces.count == 2, let prefix = pieces.first,
                  let components = URLComponents(string: template.replacingOccurrences(of: marker, with: "ymuxPath")),
                  components.scheme?.lowercased() == "vscode", let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil,
                  let beforePath = URLComponents(string: prefix), beforePath.host == host,
                  !beforePath.path.isEmpty else { return nil }
            let inPath = beforePath.query == nil && beforePath.fragment == nil
            let value = host == "vscode-remote" && inPath ? Self.remotePath(path, directory: directory, line: line) : path
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
                                       + (inPath ? "/:" : ""))
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
            return URL(string: template.replacingOccurrences(of: marker, with: encoded))
        }
    }

    private struct SSHLogin: Encodable {
        let hostName: String
        let user: String?
        let port: Int?
    }

    private static func remotePath(_ path: String, directory: Bool, line: Int?) -> String {
        if directory { return path.hasSuffix("/") ? path : path + "/" }
        // The desktop protocol recognizes a remote resource as a file by the
        // :line suffix, so include :1 when the link has no requested line.
        return path + ":\(max(1, line ?? 1))"
    }

    private static func sshDestination(_ text: String, port: Int? = nil) -> Self? {
        guard let match = text.wholeMatch(of: #/(?:(?<user>[a-zA-Z0-9_.-]+(?:@[a-zA-Z0-9_.-]+)*)@)?(?<host>[a-zA-Z0-9_][a-zA-Z0-9_.-]*|\[[a-fA-F0-9:]+\])(?::(?<port>[0-9]+))?/#) else { return nil }
        let host = String(match.host)
        let user = match.user.map(String.init)
        if let spelling = match.port {
            guard port == nil, let number = sshPort(String(spelling)) else { return nil }
            return .ssh(host: host, user: user, port: number)
        }
        return .ssh(host: host, user: user, port: port)
    }

    private static func sshPort(_ text: String) -> Int? {
        guard text.wholeMatch(of: #/[0-9]+/#) != nil, let number = Int(text), (1...65535).contains(number) else { return nil }
        return number
    }

    /// Consume complete literal shell words. Quoting may surround a word, while
    /// substitutions, flags outside the supported forms and wrappers require an override.
    private static func literalWords(_ text: String) -> [String]? {
        var rest = text[...]
        var words: [String] = []
        while true {
            rest = rest.drop(while: { $0 == " " || $0 == "\t" })
            if rest.isEmpty { return words }
            guard let match = rest.prefixMatch(of: #/(?:'(?<single>[^'\r\n]*)'|"(?<double>[^"\\$`\r\n]*)"|(?<bare>[a-zA-Z0-9_.~\/@:%+\[\]-]+))(?=[ \t]|$)/#),
                  let word = match.single ?? match.double ?? match.bare else { return nil }
            words.append(String(word))
            rest = rest[match.range.upperBound...]
        }
    }
}

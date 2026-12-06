import Foundation

/// The identity selected for new threads in a ymux-owned Codex app-server.
public enum CodexClientIdentity: Codable, Equatable, Sendable {
    case codexDefault
    case ymux
    case custom(String)

    // DEFAULT_ORIGINATOR in Codex's login/src/auth/default_client.rs (0.173–0.174).
    // Sending it as an ordinary client also preserves gateway browser sign-in.
    private static let codexOriginator = "codex_cli_rs"
    private static let reservedNames = ["codex-backend", "codex_app_server_daemon", "codex-tui"]

    private static let customNameCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-".utf8)

    public static func validCustomName(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(name.utf8.count),
              name.utf8.allSatisfy(customNameCharacters.contains),
              !reservedNames.contains(name) else { return nil }
        return name
    }

    var initializeName: String {
        switch self {
        case .codexDefault: Self.codexOriginator
        case .ymux: "ymux"
        case .custom(let name): Self.validCustomName(name) ?? Self.codexOriginator
        }
    }
}

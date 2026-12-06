import Foundation
import Security
import YmuxPairing
import YmuxProtocol

/// The pairing with the Mac, in the Keychain: it holds the token that lets this
/// phone in, so it stays on this device and isn't backed up.
struct PairingStore {
    var service = "dev.yixunx.ymux.ios.pairing"
    private var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "mac"] }

    func load() -> HostPairing? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(HostPairing.self, from: data)
    }
    @discardableResult func save(_ pairing: HostPairing) -> Bool {
        guard let data = try? JSONEncoder().encode(pairing) else { return false }
        SecItemDelete(query as CFDictionary)
        var q = query; q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
    func delete() { SecItemDelete(query as CFDictionary) }
}

/// What the app keeps between launches: the client's cache and unsent queue, and
/// the commands sent recently, so a refused one can still show what it said.
struct AppCache: Codable, Equatable {
    var client: HostClient.Snapshot
    var sent: [String: HostClient.Command] = [:]
    var hostName: String?
}

/// `AppCache` as one JSON file in Application Support, written atomically.
final class CacheStore: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "ymux.cache-store", qos: .utility)

    init(url: URL) { self.url = url }
    static var standard: CacheStore {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return CacheStore(url: folder.appendingPathComponent("ymux-cache.json"))
    }

    func load() -> AppCache? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? HostJSON.decoder().decode(AppCache.self, from: data)
    }
    /// Writes off the main thread; `wait` blocks until it's on disk (going to the background).
    func save(_ cache: AppCache, wait: Bool = false) {
        let work = { [url] in
            guard let data = try? HostJSON.encoder().encode(cache) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }
    func delete() { queue.sync { try? FileManager.default.removeItem(at: url) } }
}

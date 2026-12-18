import Foundation

/// Google refresh tokens, one per account, in
/// ~/Library/Application Support/Ledge/google-tokens.json.
///
/// Replaces the Keychain, whose access check is tied to the exact build of an
/// app without a paid developer signature, so every rebuild asked for the Mac
/// password again. The file is readable only by this user (0600, in a 0700
/// folder) and excluded from Time Machine. Tokens only allow reading calendars.
enum TokenFile {
    enum Lookup { case found(String), missing, blocked }

    private static let lock = NSLock()
    private static var url: URL { LedgeStorage.directory.appendingPathComponent("google-tokens.json") }

    private static func load() -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return dict
    }

    private static func save(_ dict: [String: String]) {
        let fm = FileManager.default
        let dir = LedgeStorage.directory
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        if dict.isEmpty {
            try? fm.removeItem(at: url)
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else { return }
        // Create with 0600 before any bytes are written, so it is never readable by others.
        let tmp = dir.appendingPathComponent(".google-tokens.tmp")
        try? fm.removeItem(at: tmp)
        guard fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let h = try? FileHandle(forWritingTo: tmp) else { return }
        h.write(data)
        try? h.close()
        _ = try? fm.replaceItemAt(url, withItemAt: tmp)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }

    static func set(_ token: String, account: String) {
        lock.lock(); defer { lock.unlock() }
        var d = load(); d[account] = token; save(d)
    }

    static func get(account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return load()[account]
    }

    static func delete(account: String) {
        lock.lock(); defer { lock.unlock() }
        var d = load(); d[account] = nil; save(d)
    }

    /// The token, moving it out of the Keychain the first time (that read may show
    /// one last macOS prompt). Can block on that prompt: call off the main thread.
    static func lookup(account: String, keychainService: String) -> Lookup {
        if let t = get(account: account) { return .found(t) }
        switch Keychain.lookup(service: keychainService, account: account) {
        case .found(let t):
            set(t, account: account)
            Keychain.delete(service: keychainService, account: account)
            return .found(t)
        case .missing: return .missing
        case .blocked: return .blocked
        }
    }
}

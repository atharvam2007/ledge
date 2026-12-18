import Foundation

/// Ledge's own files (notes, tray list) live in ~/Library/Application Support/Ledge.
public enum LedgeStorage {
    public static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Ledge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// A single scratch note, saved as plain text a moment after typing stops.
public final class NoteStore {
    public static let shared = NoteStore()
    private let url = LedgeStorage.directory.appendingPathComponent("notes.txt")
    private var pending: DispatchWorkItem?

    public var text: String {
        get { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    }

    public func save(_ text: String, immediately: Bool = false) {
        pending?.cancel()
        let url = self.url
        let work = DispatchWorkItem { try? text.write(to: url, atomically: true, encoding: .utf8) }
        pending = work
        if immediately {
            work.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        }
    }
}

/// Files parked on the notch. Items are references to the files where they are
/// (nothing is copied); files that move away or get deleted drop off the list.
public final class TrayStore {
    public static let shared = TrayStore()
    public static let limit = 24
    public var onChange: (([URL]) -> Void)?
    private let key = "TrayItems"

    public private(set) var items: [URL]

    private init() {
        let paths = UserDefaults.standard.stringArray(forKey: key) ?? []
        items = paths.map { URL(fileURLWithPath: $0) }
        prune()
    }

    public func add(_ urls: [URL]) {
        for u in urls where u.isFileURL {
            let std = u.standardizedFileURL
            items.removeAll { $0 == std }
            items.append(std)
        }
        if items.count > Self.limit { items.removeFirst(items.count - Self.limit) }
        persist()
    }

    public func remove(_ url: URL) {
        items.removeAll { $0 == url }
        persist()
    }

    public func clear() {
        items.removeAll()
        persist()
    }

    /// Drops files that no longer exist at their path (moved out by a drag, deleted).
    public func prune() {
        let before = items.count
        items.removeAll { !FileManager.default.fileExists(atPath: $0.path) }
        if items.count != before { persist() }
    }

    private func persist() {
        UserDefaults.standard.set(items.map(\.path), forKey: key)
        onChange?(items)
    }
}

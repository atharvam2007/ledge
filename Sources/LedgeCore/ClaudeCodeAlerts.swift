import AppKit

/// Claude Code hooks -> notch alerts.
///
/// A small hook script (bundled in Ledge.app) runs on Claude Code's Stop and
/// Notification events and posts a distributed notification with the hook's JSON.
/// Ledge listens for it; nothing polls.
public final class ClaudeCodeAlerts {
    public struct Alert: Sendable {
        public enum Kind: Sendable { case finished, needsYou }
        public var kind: Kind
        public var project: String
        public var message: String
        /// App the session runs in (Terminal, VS Code, Claude), to bring forward on click.
        public var sourceBundleID: String?

        public init(kind: Kind, project: String, message: String, sourceBundleID: String?) {
            self.kind = kind
            self.project = project
            self.message = message
            self.sourceBundleID = sourceBundleID
        }
    }

    public static let notificationName = Notification.Name("local.ledge.claude")
    public var onAlert: ((Alert) -> Void)?

    public init() {}

    public func start() {
        DistributedNotificationCenter.default().addObserver(forName: Self.notificationName, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.object as? String else { return }
            self?.handle(raw)
        }
    }

    private func handle(_ raw: String) {
        guard let outer = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let payloadText = outer["payload"] as? String,
              let payload = try? JSONSerialization.jsonObject(with: Data(payloadText.utf8)) as? [String: Any] else { return }
        let event = payload["hook_event_name"] as? String ?? ""
        let cwd = payload["cwd"] as? String ?? ""
        let project = cwd.isEmpty ? "Claude Code" : (cwd as NSString).lastPathComponent
        var bundle = (outer["bundle"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if bundle == nil, let term = outer["term"] as? String {
            bundle = ["Apple_Terminal": "com.apple.Terminal", "vscode": "com.microsoft.VSCode",
                      "iTerm.app": "com.googlecode.iterm2", "WarpTerminal": "dev.warp.Warp-Stable"][term]
        }
        let kind: Alert.Kind
        switch event {
        case "Stop": kind = .finished
        case "Notification": kind = .needsYou
        default: return
        }
        onAlert?(Alert(kind: kind, project: project, message: payload["message"] as? String ?? "", sourceBundleID: bundle))
    }

    // MARK: Hook installation (~/.claude/settings.json)

    public static var settingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    public static var hookScriptPath: String {
        Bundle.main.bundlePath + "/Contents/Resources/ledge-claude-hook.sh"
    }

    private static let events = ["Stop", "Notification"]

    /// True when every event has a Ledge hook pointing at this app's script.
    public static var isInstalled: Bool {
        guard let hooks = readSettings()["hooks"] as? [String: Any] else { return false }
        return events.allSatisfy { event in
            ((hooks[event] as? [[String: Any]]) ?? []).contains { group in
                ((group["hooks"] as? [[String: Any]]) ?? []).contains { ($0["command"] as? String) == hookScriptPath }
            }
        }
    }

    private static func readSettings() -> [String: Any] {
        guard let data = try? Data(contentsOf: settingsURL), !data.isEmpty else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Adds (or removes) Ledge's hooks, keeping everything else in the file.
    /// Writes a backup next to it first. Refuses to touch a file it cannot parse.
    @discardableResult
    public static func setInstalled(_ on: Bool) -> Bool {
        let url = settingsURL
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            settings = parsed
            try? data.write(to: url.appendingPathExtension("ledge-backup"))
        }
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        for event in events {
            var groups = (hooks[event] as? [[String: Any]]) ?? []
            // Drop any earlier Ledge entries (e.g. from an older install path).
            groups = groups.compactMap { group in
                var g = group
                let kept = ((g["hooks"] as? [[String: Any]]) ?? []).filter {
                    !(($0["command"] as? String) ?? "").hasSuffix("ledge-claude-hook.sh")
                }
                if kept.isEmpty { return nil }
                g["hooks"] = kept
                return g
            }
            if on { groups.append(["hooks": [["type": "command", "command": hookScriptPath]]]) }
            hooks[event] = groups.isEmpty ? nil : groups
        }
        settings["hooks"] = hooks.isEmpty ? nil : hooks
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let out = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return false }
        return (try? out.write(to: url, options: .atomic)) != nil
    }
}

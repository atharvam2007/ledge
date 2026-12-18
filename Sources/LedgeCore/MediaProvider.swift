import Foundation

/// What is playing right now, as reported by the media helper.
public struct NowPlaying: Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String
    public var isPlaying: Bool
    public var duration: Double?
    /// Elapsed seconds at `timestamp`. Use `position(at:)` for the live value.
    public var elapsed: Double?
    public var timestamp: Date?
    public var rate: Double
    public var pid: Int32?
    /// Small JPEG (max 128 px), or nil when the track has no artwork.
    public var artwork: Data?
    /// Changes whenever `artwork` changes, so UI decodes it only once.
    public var artworkVersion: Int

    /// Playback position computed from the last report; no polling needed.
    public func position(at now: Date = Date()) -> Double? {
        guard let elapsed else { return nil }
        guard isPlaying, let timestamp else { return elapsed }
        let p = elapsed + now.timeIntervalSince(timestamp) * (rate > 0 ? rate : 1)
        if let duration { return min(max(p, 0), duration) }
        return max(p, 0)
    }
}

public enum MediaCommand: String, Sendable {
    case toggle, play, pause, next, previous
}

/// Now-playing provider. Runs the helper (`/usr/bin/perl ledge-media.pl libledgemedia.dylib`),
/// which pushes JSON lines only when playback changes. Nothing here polls.
///
/// Activity rules (spec, "Music"): glanceable while playing and for 2 minutes
/// after pausing; then only in the expanded panel until the player goes away.
public final class MediaProvider: ActivityProvider {
    public var onUpdate: (([Activity]) -> Void)?
    public var onNowPlaying: ((NowPlaying?) -> Void)?
    public private(set) var nowPlaying: NowPlaying?

    public var pausedGlanceSeconds: TimeInterval = 120

    private let perlPath: String
    private let scriptPath: String
    private let libraryPath: String

    private var process: Process?
    private var stdinPipe: Pipe?
    private var buffer = Data()
    private var restartDelay: TimeInterval = 2
    private var stopped = true
    private var pausedSince: Date?
    private var pauseWork: DispatchWorkItem?

    public init(perlPath: String = "/usr/bin/perl", scriptPath: String, libraryPath: String) {
        self.perlPath = perlPath
        self.scriptPath = scriptPath
        self.libraryPath = libraryPath
    }

    public func start() {
        stopped = false
        launch()
        publish()
    }

    public func stop() {
        stopped = true
        pauseWork?.cancel()
        try? stdinPipe?.fileHandleForWriting.close()   // helper exits on EOF
        process?.terminate()
        process = nil
    }

    public func send(_ command: MediaCommand) {
        guard let handle = stdinPipe?.fileHandleForWriting else { return }
        try? handle.write(contentsOf: Data((command.rawValue + "\n").utf8))
    }

    // MARK: Helper process

    private func launch() {
        guard !stopped, FileManager.default.fileExists(atPath: libraryPath) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: perlPath)
        p.arguments = [scriptPath, libraryPath]
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardInput = inp
        p.standardError = FileHandle.nullDevice

        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async { self?.consume(data) }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.helperExited() }
        }
        do {
            try p.run()
            process = p
            stdinPipe = inp
        } catch {
            NSLog("Ledge: media helper failed to start: \(error)")
            scheduleRestart()
        }
    }

    private func helperExited() {
        process = nil
        stdinPipe = nil
        buffer.removeAll()
        guard !stopped else { return }
        scheduleRestart()
    }

    private func scheduleRestart() {
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, 60)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.launch() }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                restartDelay = 2
                handle(obj)
            }
        }
    }

    private func handle(_ o: [String: Any]) {
        if o["error"] != nil {
            NSLog("Ledge: media helper error: \(o["error"] ?? "")")
            return
        }
        if o["empty"] as? Bool == true {
            update(nil)
            return
        }
        var np = nowPlaying ?? NowPlaying(
            title: "", artist: "", album: "", isPlaying: false, duration: nil,
            elapsed: nil, timestamp: nil, rate: 0, pid: nil, artwork: nil, artworkVersion: 0
        )
        np.title = o["title"] as? String ?? ""
        np.artist = o["artist"] as? String ?? ""
        np.album = o["album"] as? String ?? ""
        np.isPlaying = (o["playing"] as? NSNumber)?.boolValue ?? false
        np.duration = (o["duration"] as? NSNumber)?.doubleValue
        np.elapsed = (o["elapsed"] as? NSNumber)?.doubleValue
        np.rate = (o["rate"] as? NSNumber)?.doubleValue ?? 0
        np.timestamp = (o["timestamp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        np.pid = (o["pid"] as? NSNumber)?.int32Value
        if let art = o["artwork"] as? String {
            np.artwork = art.isEmpty ? nil : Data(base64Encoded: art)
            np.artworkVersion += 1
        }
        update(np)
    }

    private func update(_ np: NowPlaying?) {
        let wasPlaying = nowPlaying?.isPlaying ?? false
        nowPlaying = np

        let playing = np?.isPlaying ?? false
        if playing {
            pausedSince = nil
            pauseWork?.cancel()
        } else if np != nil, wasPlaying {
            pausedSince = Date()
            schedulePauseExpiry()
        }
        onNowPlaying?(np)
        publish()
    }

    private func schedulePauseExpiry() {
        pauseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.publish() }
        pauseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + pausedGlanceSeconds + 0.1, execute: work)
    }

    private func publish() {
        guard let np = nowPlaying else {
            onUpdate?([])
            return
        }
        let glanceable: Bool
        if np.isPlaying {
            glanceable = true
        } else if let since = pausedSince {
            glanceable = Date().timeIntervalSince(since) < pausedGlanceSeconds
        } else {
            glanceable = false
        }
        onUpdate?([Activity(id: "media", kind: .nowPlaying, priority: 4, title: np.title, glanceable: glanceable)])
    }
}

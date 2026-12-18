import Foundation

public struct FocusState: Equatable, Sendable {
    public var duration: TimeInterval
    /// Set while running.
    public var endDate: Date?
    /// Set while paused.
    public var pausedRemaining: TimeInterval?

    public var isPaused: Bool { pausedRemaining != nil }

    public func remaining(at now: Date = Date()) -> TimeInterval {
        if let pausedRemaining { return pausedRemaining }
        guard let endDate else { return 0 }
        return max(endDate.timeIntervalSince(now), 0)
    }

    /// Whole minutes left, rounded up (what the collapsed view shows).
    public func minutesLeft(at now: Date = Date()) -> Int {
        Int((remaining(at: now) / 60).rounded(.up))
    }
}

public enum FocusCommand: Sendable {
    case start(minutes: Int), pause, resume, stop
}

/// Focus timer. Wakes once per minute boundary (so the collapsed "24m" stays
/// right) and once at the end; nothing else runs. Uses wall-clock deadlines so
/// it stays correct across sleep.
public final class FocusTimerProvider: ActivityProvider {
    public var onUpdate: (([Activity]) -> Void)?
    public var onState: ((FocusState?) -> Void)?
    public var onFinished: (() -> Void)?
    public private(set) var state: FocusState?

    private var wake: DispatchWorkItem?

    public init() {}

    public func start() { publish() }
    public func stop() { wake?.cancel() }

    public func handle(_ command: FocusCommand) {
        switch command {
        case .start(let minutes):
            let d = TimeInterval(minutes * 60)
            state = FocusState(duration: d, endDate: Date().addingTimeInterval(d), pausedRemaining: nil)
        case .pause:
            guard var s = state, !s.isPaused else { return }
            s.pausedRemaining = s.remaining()
            s.endDate = nil
            state = s
        case .resume:
            guard var s = state, let r = s.pausedRemaining else { return }
            s.endDate = Date().addingTimeInterval(r)
            s.pausedRemaining = nil
            state = s
        case .stop:
            state = nil
        }
        tick()
    }

    private func tick() {
        wake?.cancel()
        guard let s = state else { publish(); return }
        let remaining = s.remaining()
        if !s.isPaused, remaining <= 0.5 {
            state = nil
            publish()
            onFinished?()
            return
        }
        publish()
        guard !s.isPaused else { return }
        // Next minute boundary of the remaining time (e.g. 24:13 left -> wake in 13 s).
        let toBoundary = remaining - floor((remaining - 0.001) / 60) * 60
        let work = DispatchWorkItem { [weak self] in self?.tick() }
        wake = work
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(min(toBoundary, remaining), 0.5), execute: work)
    }

    private func publish() {
        onState?(state)
        if let s = state {
            onUpdate?([Activity(id: "focus", kind: .timer, priority: 3, title: s.isPaused ? "Focus (paused)" : "Focus")])
        } else {
            onUpdate?([])
        }
    }
}

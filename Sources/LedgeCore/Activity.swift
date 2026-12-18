import Foundation

/// Something Ledge can show in the notch. Priority 1 is the most important (see spec, "States and live activities").
public struct Activity: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case alert, nextUp, timer, nowPlaying, taskResult, demo
    }

    public let id: String
    public var kind: Kind
    public var priority: Int
    public var title: String
    /// Whether it may take the collapsed slot. Non-glanceable activities only
    /// appear in the expanded panel (e.g. media paused for over 2 minutes).
    public var glanceable: Bool

    public init(id: String, kind: Kind, priority: Int, title: String, glanceable: Bool = true) {
        self.id = id
        self.kind = kind
        self.priority = priority
        self.title = title
        self.glanceable = glanceable
    }
}

/// A source of activities. Providers must be event-driven: they call `onUpdate`
/// only when something changes, and never poll.
public protocol ActivityProvider: AnyObject {
    var onUpdate: (([Activity]) -> Void)? { get set }
    func start()
    func stop()
}

/// Collects activities from all providers and reports the highest-priority one.
/// Main-thread only.
public final class ActivityCoordinator {
    public private(set) var top: Activity?
    public var onTopChange: ((Activity?) -> Void)?
    /// Every update, with all current activities (highest priority first).
    public var onChange: (([Activity]) -> Void)?

    private var providers: [ActivityProvider] = []
    private var current: [ObjectIdentifier: [Activity]] = [:]

    public init() {}

    public var all: [Activity] {
        current.values.flatMap { $0 }.sorted { $0.priority < $1.priority }
    }

    public func add(_ provider: ActivityProvider) {
        providers.append(provider)
        let key = ObjectIdentifier(provider)
        provider.onUpdate = { [weak self] activities in
            guard let self else { return }
            self.current[key] = activities
            self.recompute()
        }
        provider.start()
    }

    private func recompute() {
        let newTop = all.first(where: { $0.glanceable })
        if newTop != top {
            top = newTop
            onTopChange?(newTop)
        }
        onChange?(all)
    }
}

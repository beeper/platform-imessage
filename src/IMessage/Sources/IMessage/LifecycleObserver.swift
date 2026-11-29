import OSLog
import AccessibilityControl
import Logging
import IMessageCore

private let log = Logger(imessageLabel: "lifecycle.observer")

// this class is only intended to be used from a thread with an available
// `RunLoop` (e.g. via `RunLoopConveyor`)
final class LifecycleObserver {
    private(set) var events = Topic<Event>()
    private(set) var lastLayoutChange = Protected<Date?>()
    private(set) var lastFocusedUIElementChange = Protected<Date?>()

    private var appTokens: [Accessibility.Observer.Token] = []
    // replaced whenever a new window is observed
    private var windowTokens: [Accessibility.Observer.Token] = []

    init() {}
}

extension LifecycleObserver {
    /// Observations are registered on the current `RunLoop`, so this method
    /// should only be called from a thread with a valid `RunLoop`.
    func beginObserving(app: Accessibility.Element) throws {
        log.debug("going to observe app AX events for element: \(app)")
        appTokens = []

        appTokens.append(try app.observe(.applicationActivated) { [weak events] _ in
            // (this can be called even if the app is already activated, e.g.
            // when you click the dock)
            events?.broadcast(.appActivated)
        })
        appTokens.append(try app.observe(.applicationDeactivated) { [weak events] _ in
            events?.broadcast(.appDeactivated)
        })
        appTokens.append(try app.observe(.applicationShown) { [weak events] _ in
            events?.broadcast(.appShown)
        })
        appTokens.append(try app.observe(.applicationHidden) { [weak events] _ in
            events?.broadcast(.appHidden)
        })
        appTokens.append(try app.observe(.windowCreated) { [weak events] _ in
            events?.broadcast(.windowCreated)
        })
        appTokens.append(try app.observe(.layoutChanged) { [weak lastLayoutChange] _ in
            #if DEBUG
            log.debug("@@ AX: layoutChanged")
            #endif
            lastLayoutChange?.withLock { $0 = Date() }
        })
        appTokens.append(try app.observe(.focusedUIElementChanged) { [weak lastFocusedUIElementChange, weak events] _ in
            events?.broadcast(.focusedUIElementChanged)
            lastFocusedUIElementChange?.withLock { $0 = Date() }
        })
        #if DEBUG
        appTokens.append(try app.observe(.titleChanged) { info in
            do {
                let windows = try app.appWindows().compactMap { try? $0.title() }
                log.info("@@ AX: window titles changed, now: \(windows)")
            } catch {
                log.error("failed to check windows after title changed: \(error)")
            }
        })
        #endif
    }

    /// Observations are registered on the current `RunLoop`, so this method
    /// should only be called from a thread with a valid `RunLoop`.
    func beginObserving(window: Accessibility.Element) throws {
        log.debug("going to observe window AX events for window: \(window)")

        windowTokens = [
            try window.observe(.windowMoved) { [weak events] _ in
                events?.broadcast(.anyObservedWindowMoved)
            },
            try window.observe(.windowResized) { [weak events] _ in
                events?.broadcast(.anyObservedWindowResized)
            },
        ]
    }
}

extension LifecycleObserver {
    enum Event {
        case appActivated
        case appDeactivated
        case appHidden
        case appShown
        case windowCreated
        case focusedUIElementChanged
        case anyObservedWindowMoved
        case anyObservedWindowResized
    }
}

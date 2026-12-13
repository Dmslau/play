import SwiftUI
#if os(macOS)
import AppKit

/// Tracks wheel, trackpad and live scroll activity without publishing anything,
/// so hover handlers can consult it without re-rendering the views that read it.
@MainActor
enum ScrollActivity {
    /// Hover entries are ignored for this long after the last scroll event,
    /// which also covers the gaps between momentum events.
    private static let settleInterval: TimeInterval = 0.2
    private static var lastScrollTime: TimeInterval = -.infinity
    private static var liveScrollDepth = 0
    private static var monitor: Any?
    private static var observers: [NSObjectProtocol] = []

    static var isScrolling: Bool {
        installIfNeeded()
        return liveScrollDepth > 0
            || ProcessInfo.processInfo.systemUptime - lastScrollTime < settleInterval
    }

    static func installIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            // Event timestamps share the system uptime clock.
            ScrollActivity.lastScrollTime = event.timestamp
            return event
        }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ScrollActivity.liveScrollDepth += 1 }
            },
            center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    ScrollActivity.liveScrollDepth = max(0, ScrollActivity.liveScrollDepth - 1)
                    ScrollActivity.lastScrollTime = ProcessInfo.processInfo.systemUptime
                }
            },
        ]
    }
}

private struct ScrollAwareHoverModifier: ViewModifier {
    let action: (Bool) -> Void
    @State private var tracker = HoverTracker()

    private final class HoverTracker {
        var isActive = false
    }

    init(action: @escaping (Bool) -> Void) {
        self.action = action
        ScrollActivity.installIfNeeded()
    }

    func body(content: Content) -> some View {
        content.onHover { hovering in
            if hovering {
                guard !ScrollActivity.isScrolling, !tracker.isActive else { return }
                tracker.isActive = true
                action(true)
            } else {
                // Ignore exits for views whose entry was suppressed during scroll,
                // avoiding redundant state writes and animations on every crossed row.
                guard tracker.isActive else { return }
                tracker.isActive = false
                action(false)
            }
        }
    }
}
#endif

extension View {
    /// `onHover` that ignores pointer entries while content scrolls beneath a
    /// stationary pointer. Otherwise every card and row crossed during a
    /// scroll starts its own hover animation and shadow pass. Exits still
    /// arrive for previously hovered views, so nothing stays highlighted.
    func scrollAwareHover(perform action: @escaping (Bool) -> Void) -> some View {
        #if os(macOS)
        modifier(ScrollAwareHoverModifier(action: action))
        #else
        onHover(perform: action)
        #endif
    }
}

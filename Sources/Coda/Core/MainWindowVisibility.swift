import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

/// Whether the main window is actually on screen.
///
/// The now-playing page runs several per-frame animations — the spinning
/// vinyl, the tonearm's wobble, the karaoke wipe. SwiftUI keeps their
/// `TimelineView`s ticking while the window is miniaturised, hidden by the
/// close interceptor or fully occluded, burning CPU on frames nobody can see.
/// `MainWindowConfigurator`'s coordinator feeds this from the live `NSWindow`
/// and the page's timelines pause while it reads `false`. On iOS it follows
/// the background state: Control Center, Notification Center and the app
/// switcher only resign the app while its window stays on screen, so the
/// karaoke wipe and the background keep moving there and pause once the app
/// is actually backgrounded.
final class MainWindowVisibility: ObservableObject {
    static let shared = MainWindowVisibility()

    /// On screen — not miniaturised, not ordered out, not covered. Focus does
    /// not matter: a visible window that lost key status keeps animating. The
    /// page's per-frame animations pause while this reads `false`.
    @Published private(set) var isVisible = true
    /// The same idea without the occlusion clause: `false` only while the
    /// window is miniaturised or ordered out. Page identity is retained during
    /// native window transitions so Dock snapshots match the restored surface.
    @Published private(set) var isOnScreen = true
    /// Visible and frontmost. On iOS this drops as soon as the app resigns
    /// (Control Center, the app switcher), before it is backgrounded: the
    /// system scales and snapshots the window then, so offscreen effects such
    /// as the lyric blur step aside while per-frame animation continues.
    @Published private(set) var isActive = true

    #if os(iOS)
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.setActive(false)
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.update(isVisible: false, isOnScreen: false)
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.update(isVisible: true, isOnScreen: true)
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.update(isVisible: true, isOnScreen: true)
                self?.setActive(true)
            },
        ]
    }
    #endif

    func update(isVisible: Bool, isOnScreen: Bool) {
        if isVisible != self.isVisible {
            self.isVisible = isVisible
        }
        if isOnScreen != self.isOnScreen {
            self.isOnScreen = isOnScreen
        }
        #if os(macOS)
        // A Mac window that stays visible keeps every effect while unfocused.
        setActive(isVisible)
        #endif
    }

    private func setActive(_ active: Bool) {
        if active != isActive { isActive = active }
    }
}

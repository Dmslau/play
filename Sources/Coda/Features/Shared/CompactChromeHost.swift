#if os(iOS)
import SwiftUI

/// iPadOS 16 can route touches to NavigationStack's UIKit content underneath
/// SwiftUI overlays. Give the shared bottom controls their own native sibling
/// above that navigation host, with a boundary limited to the chrome's height.
struct CompactChromeHost<Content: View, Chrome: View>: UIViewControllerRepresentable {
    let chromeHeight: CGFloat
    var onPageBackgroundChange: (Color?) -> Void = { _ in }
    @ViewBuilder var content: () -> Content
    @ViewBuilder var chrome: () -> Chrome
    @Environment(\.self) private var environment

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(
            content: AnyView(content().environment(\.self, environment)
                .onPreferenceChange(AppPageBackgroundKey.self, perform: onPageBackgroundChange)),
            chrome: AnyView(chrome().environment(\.self, environment).ignoresSafeArea()),
            height: chromeHeight
        )
    }

    final class Controller: UIViewController {
        private let contentHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let chromeHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let touchBoundary = ChromeTouchBoundary()
        private var chromeHeight: NSLayoutConstraint!

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            attach(contentHost, to: view)

            touchBoundary.backgroundColor = .clear
            touchBoundary.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(touchBoundary)
            chromeHeight = touchBoundary.heightAnchor.constraint(equalToConstant: 0)
            NSLayoutConstraint.activate([
                touchBoundary.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                touchBoundary.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                touchBoundary.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                chromeHeight
            ])
            attach(chromeHost, to: touchBoundary)
        }

        private func attach(_ child: UIViewController, to container: UIView) {
            addChild(child)
            child.view.backgroundColor = .clear
            child.view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child.view)
            NSLayoutConstraint.activate([
                child.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                child.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                child.view.topAnchor.constraint(equalTo: container.topAnchor),
                child.view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            child.didMove(toParent: self)
        }

        func update(content: AnyView, chrome: AnyView, height: CGFloat) {
            loadViewIfNeeded()
            contentHost.rootView = content
            chromeHost.rootView = chrome
            chromeHeight.constant = height
            view.bringSubviewToFront(touchBoundary)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            view.bringSubviewToFront(touchBoundary)
        }
    }
}

/// Child controls get first refusal. Padding and gaps consume touches here
/// even when SwiftUI's transparent hosting view returns no hit-tested child.
private final class ChromeTouchBoundary: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
              self.point(inside: point, with: event) else { return nil }
        return super.hitTest(point, with: event) ?? self
    }
}

/// Hosts wide iPad floating chrome (top-leading, top-trailing, and bottom bar)
/// as native sibling UIHostingControllers on iPadOS 16–25 so touches on floating
/// controls never leak to UIKit scroll views underneath, while the open center
/// top area remains completely transparent to hits.
struct WideChromeHost<Content: View, TopLeading: View, TopTrailing: View, BottomChrome: View>: UIViewControllerRepresentable {
    let showsTopChrome: Bool
    let topInset: CGFloat
    let sideInset: CGFloat
    let bottomHeight: CGFloat
    let bottomOffset: CGFloat
    var onPageBackgroundChange: (Color?) -> Void = { _ in }
    @ViewBuilder var content: () -> Content
    @ViewBuilder var topLeading: () -> TopLeading
    @ViewBuilder var topTrailing: () -> TopTrailing
    @ViewBuilder var bottom: () -> BottomChrome
    @Environment(\.self) private var environment

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(
            content: AnyView(content().environment(\.self, environment)
                .onPreferenceChange(AppPageBackgroundKey.self, perform: onPageBackgroundChange)),
            topLeading: AnyView(topLeading().environment(\.self, environment)),
            topTrailing: AnyView(topTrailing().environment(\.self, environment)),
            bottom: AnyView(bottom().environment(\.self, environment).ignoresSafeArea()),
            showsTopChrome: showsTopChrome,
            topInset: topInset,
            sideInset: sideInset,
            bottomHeight: bottomHeight,
            bottomOffset: bottomOffset
        )
    }

    final class Controller: UIViewController {
        private let contentHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let topLeadingHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let topTrailingHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let bottomHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let topLeadingBoundary = ChromeTouchBoundary()
        private let topTrailingBoundary = ChromeTouchBoundary()
        private let bottomBoundary = ChromeTouchBoundary()
        private var topLeadingTop: NSLayoutConstraint!
        private var topLeadingLeft: NSLayoutConstraint!
        private var topTrailingTop: NSLayoutConstraint!
        private var topTrailingRight: NSLayoutConstraint!
        private var bottomHeight: NSLayoutConstraint!
        private var bottomConstraint: NSLayoutConstraint!

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            attach(contentHost, to: view)

            for host in [topLeadingHost, topTrailingHost] {
                if #available(iOS 16.0, *) {
                    host.sizingOptions = .intrinsicContentSize
                }
            }

            topLeadingBoundary.backgroundColor = .clear
            topLeadingBoundary.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(topLeadingBoundary)
            topLeadingTop = topLeadingBoundary.topAnchor.constraint(equalTo: view.topAnchor)
            topLeadingLeft = topLeadingBoundary.leadingAnchor.constraint(equalTo: view.leadingAnchor)
            NSLayoutConstraint.activate([topLeadingTop, topLeadingLeft])
            attach(topLeadingHost, to: topLeadingBoundary)

            topTrailingBoundary.backgroundColor = .clear
            topTrailingBoundary.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(topTrailingBoundary)
            topTrailingTop = topTrailingBoundary.topAnchor.constraint(equalTo: view.topAnchor)
            topTrailingRight = topTrailingBoundary.trailingAnchor.constraint(equalTo: view.trailingAnchor)
            NSLayoutConstraint.activate([topTrailingTop, topTrailingRight])
            attach(topTrailingHost, to: topTrailingBoundary)

            bottomBoundary.backgroundColor = .clear
            bottomBoundary.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bottomBoundary)
            bottomHeight = bottomBoundary.heightAnchor.constraint(equalToConstant: 0)
            bottomConstraint = bottomBoundary.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            NSLayoutConstraint.activate([
                bottomBoundary.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                bottomBoundary.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                bottomConstraint,
                bottomHeight
            ])
            attach(bottomHost, to: bottomBoundary)
        }

        private func attach(_ child: UIViewController, to container: UIView) {
            addChild(child)
            child.view.backgroundColor = .clear
            child.view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child.view)
            NSLayoutConstraint.activate([
                child.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                child.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                child.view.topAnchor.constraint(equalTo: container.topAnchor),
                child.view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            child.didMove(toParent: self)
        }

        func update(content: AnyView, topLeading: AnyView, topTrailing: AnyView, bottom: AnyView,
                    showsTopChrome: Bool, topInset: CGFloat, sideInset: CGFloat, bottomHeight: CGFloat, bottomOffset: CGFloat) {
            loadViewIfNeeded()
            contentHost.rootView = content
            topLeadingHost.rootView = topLeading
            topTrailingHost.rootView = topTrailing
            bottomHost.rootView = bottom
            topLeadingBoundary.isHidden = !showsTopChrome
            topLeadingBoundary.isUserInteractionEnabled = showsTopChrome
            topTrailingBoundary.isHidden = !showsTopChrome
            topTrailingBoundary.isUserInteractionEnabled = showsTopChrome
            topLeadingTop.constant = topInset
            topLeadingLeft.constant = sideInset
            topTrailingTop.constant = topInset
            topTrailingRight.constant = -sideInset
            self.bottomHeight.constant = bottomHeight
            bottomConstraint.constant = -bottomOffset
            topLeadingHost.view.invalidateIntrinsicContentSize()
            topTrailingHost.view.invalidateIntrinsicContentSize()
            bringChromeToFront()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            bringChromeToFront()
        }

        private func bringChromeToFront() {
            view.bringSubviewToFront(topLeadingBoundary)
            view.bringSubviewToFront(topTrailingBoundary)
            view.bringSubviewToFront(bottomBoundary)
        }
    }
}
#endif

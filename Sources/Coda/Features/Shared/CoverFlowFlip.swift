import CoreText
import QuartzCore
import SwiftUI

/// The turn from one row of covers to another, drawn by Core Animation alone.
///
/// Opening a page keeps the main thread busy for many frames. Once committed, these
/// animations run in the render server, so that work cannot hold them up.
@MainActor
final class CoverFlowFlip {
    enum Timing {
        static let flip: CFTimeInterval = 0.62
        static let leave: CFTimeInterval = 0.34
        static let arrive: CFTimeInterval = 0.46
        static let blend: CFTimeInterval = 0.28
        /// The push from one row to the next, the same as switching tabs (a fade on Mac).
        static let slide: CFTimeInterval = AppAnimation.PageSwitch.duration
    }

    let root = CALayer()
    private(set) var isActive = false
    /// The face the turning cover comes to rest on.
    private(set) var resting: CoverFlowItem?
    private(set) var startedAt: CFTimeInterval = 0
    private var geometry: CoverFlowGeometry?
    private var restingCard: CoverFlowCardLayer?
    private var leaving: [CALayer] = []
    /// The row being left, held in place until the next one is ready.
    private var outgoing: CALayer?
    private var loads: [Task<Void, Never>] = []
    private var marks: [[MusicProvider]: CGImage] = [:]
    private var scale: CGFloat = 2
    /// The floor's gray: black in dark mode, white in light.
    private var floor: CGFloat = 0
    /// 1 when a slide moves on to the right, -1 to the left.
    private var slideDirection: CGFloat = 1

    init() {
        root.isHidden = true
        root.masksToBounds = true
        root.backgroundColor = CGColor(gray: 0, alpha: 1)
        root.actions = CoverFlowCardLayer.stillActions
    }

    /// Covers the row with its own picture and turns the centered cover over.
    func begin(row: [CoverFlowItem], index: Int, back: CoverFlowItem, forward: Bool,
               size: CGSize, bottomInset: CGFloat, scale: CGFloat, floor: CGFloat = 0) {
        guard row.indices.contains(index) else { return }
        self.floor = floor
        cancelLoads()
        let geometry = CoverFlowGeometry(size: CGSize(width: size.width, height: max(1, size.height - bottomInset)))
        self.geometry = geometry
        self.scale = scale
        isActive = true
        resting = back
        startedAt = CACurrentMediaTime()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        root.frame = CGRect(origin: .zero, size: size)
        // Inside the still transaction: a fresh root is black, and would fade to the floor.
        root.backgroundColor = CGColor(gray: floor, alpha: 1)
        root.isHidden = false
        leaving = []
        addSides(of: row, index: index, geometry: geometry) { card, distance in
            let away = geometry.spread(distance, flip: 1)
            self.animate(card, "position.x", to: card.position.x + away, duration: Timing.leave, timing: .init(name: .easeIn))
            self.animate(card.shade, "opacity", to: 1, duration: Timing.leave, timing: .init(name: .easeIn))
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 1, 0]
            fade.keyTimes = [0, 0.6, 1]
            fade.duration = Timing.leave
            card.opacity = 0
            card.add(fade, forKey: "leave")
            self.leaving.append(card)
        }
        let direction: CGFloat = forward ? 1 : -1
        let front = card(row[index], at: 0, geometry: geometry)
        let behind = card(back, at: 0, geometry: geometry)
        // Two one-sided cards back to back: the turn never stops to change them.
        for card in [front, behind] {
            card.isDoubleSided = false
            root.addSublayer(card)
        }
        turn(front, from: 0, to: 2 * direction, geometry: geometry)
        turn(behind, from: -2 * direction, to: 0, geometry: geometry)
        restingCard = behind
        addCaption(row[index], geometry: geometry, size: size)
        CATransaction.commit()
        // On screen before the page starts to open.
        CATransaction.flush()
    }

    /// Brings the next row in around the turning cover.
    func arrive(row: [CoverFlowItem], index: Int) {
        guard isActive, let geometry, row.indices.contains(index) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        addSides(of: row, index: index, geometry: geometry, above: leaving.count) { card, distance in
            let away = geometry.spread(distance, flip: 1)
            self.animate(card, "position.x", from: card.position.x + away, to: card.position.x,
                         duration: Timing.arrive, timing: .init(controlPoints: 0.16, 0.84, 0.3, 1))
            self.animate(card.shade, "opacity", from: 1, to: Float(geometry.dimming(distance)),
                         duration: Timing.arrive, timing: .init(name: .easeOut))
        }
        let item = row[index]
        if let restingCard, let resting, resting.coverURL != item.coverURL || resting.providers != item.providers {
            // The list's cover gives way to the song's, riding on the same turn.
            let face = CALayer()
            face.actions = CoverFlowCardLayer.stillActions
            face.frame = restingCard.bounds
            let content = card(item, at: 0, geometry: geometry)
            content.transform = CATransform3DIdentity
            content.anchorPoint = .zero
            content.position = .zero
            face.addSublayer(content)
            restingCard.addSublayer(face)
            animate(face, "opacity", from: 0, to: 1, duration: Timing.blend, timing: .init(name: .easeOut))
        }
        resting = item
        CATransaction.commit()
        CATransaction.flush()
    }

    // MARK: - Sliding

    /// Covers the row with its own picture, still in place, while the next row is made
    /// ready underneath. `pushOut` then sends it off, together with `slideIn`.
    func holdOut(row: [CoverFlowItem], index: Int, forward: Bool,
                 size: CGSize, bottomInset: CGFloat, scale: CGFloat, floor: CGFloat) {
        cancelLoads()
        let geometry = CoverFlowGeometry(size: CGSize(width: size.width, height: max(1, size.height - bottomInset)))
        self.geometry = geometry
        self.scale = scale
        self.floor = floor
        slideDirection = forward ? 1 : -1
        isActive = true
        resting = nil
        restingCard = nil
        leaving = []
        outgoing = nil
        startedAt = CACurrentMediaTime()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        root.frame = CGRect(origin: .zero, size: size)
        root.backgroundColor = CGColor(gray: floor, alpha: 1)
        root.isHidden = false
        if row.indices.contains(index) {
            let layer = rowLayer(row, index: index, geometry: geometry, size: size)
            root.addSublayer(layer)
            outgoing = layer
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Pushes the held row off to one side. With no row coming in beside it, it fades as
    /// it goes, so its last strip does not linger at the far edge on its own.
    func pushOut(fades: Bool) {
        guard isActive else { return }
        startedAt = CACurrentMediaTime()
        guard let layer = outgoing else { return }
        let width = root.bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if AppAnimation.PageSwitch.fades {
            // Mac: the row fades where it is while the next fades in over it.
            animate(layer, "opacity", to: 0, duration: Timing.slide, timing: AppAnimation.PageSwitch.timing)
        } else {
            animate(layer, "position.x", to: layer.position.x - slideDirection * width,
                    duration: Timing.slide, timing: AppAnimation.PageSwitch.timing)
        }
        if fades && !AppAnimation.PageSwitch.fades {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 1, 0]
            fade.keyTimes = [0, 0.4, 1]
            fade.duration = Timing.slide
            layer.opacity = 0
            layer.add(fade, forKey: "opacity")
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Cover Flow coming in over an ordinary page: its floor and row, as one picture,
    /// pushed in from one side by Core Animation, so the pages being built meanwhile
    /// cannot hold it up. Covers still loading fill in as they arrive.
    func enter(row: [CoverFlowItem], index: Int, forward: Bool,
               size: CGSize, bottomInset: CGFloat, scale: CGFloat, floor: CGFloat) {
        cancelLoads()
        let geometry = CoverFlowGeometry(size: CGSize(width: size.width, height: max(1, size.height - bottomInset)))
        self.geometry = geometry
        self.scale = scale
        self.floor = floor
        isActive = true
        resting = nil
        restingCard = nil
        leaving = []
        startedAt = CACurrentMediaTime()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        root.frame = CGRect(origin: .zero, size: size)
        root.backgroundColor = CGColor(gray: floor, alpha: 1)
        root.isHidden = false
        if row.indices.contains(index) {
            root.addSublayer(rowLayer(row, index: index, geometry: geometry, size: size))
        }
        let animation: CABasicAnimation
        if AppAnimation.PageSwitch.fades {
            animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 0
            animation.toValue = 1
        } else {
            animation = CABasicAnimation(keyPath: "position.x")
            animation.fromValue = root.position.x + (forward ? 1 : -1) * size.width
            animation.toValue = root.position.x
        }
        animation.duration = Timing.slide
        animation.timingFunction = AppAnimation.PageSwitch.timing
        animation.fillMode = .backwards
        root.add(animation, forKey: "enter")
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Cover Flow leaving for an ordinary page: the held picture, floor and all, is pushed
    /// off a screen's width to one side by Core Animation, so the page being rebuilt
    /// underneath cannot hold it up. It stays off screen until `end`.
    func slideAway(forward: Bool) {
        guard isActive else { return }
        let width = root.bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let animation: CABasicAnimation
        if AppAnimation.PageSwitch.fades {
            animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 1
            animation.toValue = 0
        } else {
            animation = CABasicAnimation(keyPath: "position.x")
            animation.fromValue = root.position.x
            animation.toValue = root.position.x + (forward ? -1 : 1) * width
        }
        animation.duration = Timing.slide
        animation.timingFunction = AppAnimation.PageSwitch.timing
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        root.add(animation, forKey: "exit")
        CATransaction.commit()
    }

    /// Lets the live row, already drawn beneath, show through.
    func fadeOut(duration: CFTimeInterval) {
        guard isActive else { return }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 1
        animation.toValue = 0
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        root.add(animation, forKey: "fade")
    }

    /// Pushes the next row in from the other side. Ready in time, it keeps step with the
    /// row leaving, as one push; later, it makes a push of its own. Returns how long it runs on.
    @discardableResult
    func slideIn(row: [CoverFlowItem], index: Int) -> CFTimeInterval {
        guard isActive, let geometry, row.indices.contains(index) else { return 0 }
        let size = root.bounds.size
        let now = CACurrentMediaTime()
        let inStep = now - startedAt < Timing.slide * 0.5
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let layer = rowLayer(row, index: index, geometry: geometry, size: size)
        root.addSublayer(layer)
        let animation: CABasicAnimation
        if AppAnimation.PageSwitch.fades {
            animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 0
            animation.toValue = 1
        } else {
            let rest = layer.position.x
            animation = CABasicAnimation(keyPath: "position.x")
            animation.fromValue = rest + slideDirection * size.width
            animation.toValue = rest
        }
        animation.duration = Timing.slide
        animation.timingFunction = AppAnimation.PageSwitch.timing
        if inStep {
            animation.beginTime = layer.convertTime(startedAt, from: nil)
            animation.fillMode = .backwards
        }
        layer.add(animation, forKey: animation.keyPath)
        CATransaction.commit()
        CATransaction.flush()
        return inStep ? max(0, startedAt + Timing.slide - now) : Timing.slide
    }

    /// A whole row and its caption as one layer, laid out as the live row lays out.
    private func rowLayer(_ row: [CoverFlowItem], index: Int, geometry: CoverFlowGeometry, size: CGSize) -> CALayer {
        let layer = CALayer()
        layer.actions = CoverFlowCardLayer.stillActions
        layer.frame = CGRect(origin: .zero, size: size)
        // The row reaches past the screen's edges; pushed a screen's width aside, those
        // covers would land on screen on the far side and stay there.
        layer.masksToBounds = true
        let indices = geometry.visible(around: CGFloat(index), count: row.count)
            .sorted { abs($0 - index) > abs($1 - index) }
        for other in indices {
            layer.addSublayer(card(row[other], at: CGFloat(other - index), geometry: geometry))
        }
        for caption in captionLayers(row[index], geometry: geometry, size: size) { layer.addSublayer(caption) }
        if let button = playButtonLayer(row[index], geometry: geometry) { layer.addSublayer(button) }
        return layer
    }

    func end() {
        cancelLoads()
        isActive = false
        resting = nil
        restingCard = nil
        leaving = []
        outgoing = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.isHidden = true
        root.removeAnimation(forKey: "enter")
        root.removeAnimation(forKey: "fade")
        root.removeAnimation(forKey: "exit")
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        CATransaction.commit()
    }

    private func cancelLoads() {
        loads.forEach { $0.cancel() }
        loads = []
    }

    // MARK: - Layers

    private func addSides(of row: [CoverFlowItem], index: Int, geometry: CoverFlowGeometry, above: Int? = nil,
                          configure: (CoverFlowCardLayer, CGFloat) -> Void) {
        let indices = geometry.visible(around: CGFloat(index), count: row.count).filter { $0 != index }
            .sorted { abs($0 - index) > abs($1 - index) }
        for (order, other) in indices.enumerated() {
            let distance = CGFloat(other - index)
            let card = card(row[other], at: distance, geometry: geometry)
            if let above { root.insertSublayer(card, at: UInt32(above + order)) } else { root.addSublayer(card) }
            configure(card, distance)
        }
    }

    private func card(_ item: CoverFlowItem, at distance: CGFloat, geometry: CoverFlowGeometry) -> CoverFlowCardLayer {
        let card = CoverFlowCardLayer(side: geometry.side, scale: scale, floor: floor)
        card.position = CGPoint(x: geometry.center.x + geometry.x(distance), y: geometry.center.y)
        card.transform = geometry.pose(distance)
        // Apart enough that a turning cover never cuts through its neighbours.
        card.zPosition = -abs(distance) * geometry.side * 2
        card.shade.opacity = Float(geometry.dimming(distance))
        card.setMarks(marks(of: item.providers, side: geometry.side))
        if let url = item.coverURL {
            if let image = ImageCache.shared.cachedImage(for: url)?.flipImage {
                card.setCover(image)
            } else {
                loads.append(Task { [weak card] in
                    let image = await ImageCache.shared.image(for: url)?.flipImage
                    if !Task.isCancelled, let image { card?.setCover(image) }
                })
            }
        }
        return card
    }

    private func marks(of providers: [MusicProvider], side: CGFloat) -> CGImage? {
        guard !providers.isEmpty else { return nil }
        if let known = marks[providers] { return known }
        let image = CoverPlatformMarks.image(of: providers, side: side, scale: scale)
        marks[providers] = image
        return image
    }

    private func addCaption(_ item: CoverFlowItem, geometry: CoverFlowGeometry, size: CGSize) {
        for layer in captionLayers(item, geometry: geometry, size: size) {
            root.addSublayer(layer)
            animate(layer, "opacity", from: 1, to: 0, duration: 0.18, timing: .init(name: .easeOut))
        }
    }

    /// The caption, drawn by the same SwiftUI view the live row uses, so that handing over
    /// to the live row changes nothing. Padded for its shadow.
    private func captionLayers(_ item: CoverFlowItem, geometry: CoverFlowGeometry, size: CGSize) -> [CALayer] {
        let width = max(1, size.width - 160)
        let pad: CGFloat = 8
        let view = CoverFlowCaption(title: item.title, subtitle: item.subtitle)
            .frame(width: width)
            .padding(pad)
            .environment(\.colorScheme, floor < 0.5 ? .dark : .light)
        guard let image = render(view) else { return [] }
        let layer = CALayer()
        layer.actions = CoverFlowCardLayer.stillActions
        layer.contents = image
        let shown = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        layer.frame = CGRect(x: (size.width - shown.width) / 2, y: geometry.center.y + geometry.side / 2 + 14 - pad,
                             width: shown.width, height: shown.height)
        layer.zPosition = geometry.side * 4
        return [layer]
    }

    /// The centered cover's play button, as the live row draws it at the cover's corner.
    private func playButtonLayer(_ item: CoverFlowItem, geometry: CoverFlowGeometry) -> CALayer? {
        let view = CoverFlowPlayButton(target: item.target, side: geometry.side) {}
            .environment(\.colorScheme, floor < 0.5 ? .dark : .light)
        guard let image = render(view) else { return nil }
        let layer = CALayer()
        layer.actions = CoverFlowCardLayer.stillActions
        layer.contents = image
        let shown = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        layer.frame = CGRect(x: geometry.center.x + geometry.side / 2 - shown.width,
                             y: geometry.center.y - geometry.side / 2,
                             width: shown.width, height: shown.height)
        layer.zPosition = geometry.side * 4
        return layer
    }

    private func render<V: View>(_ view: V) -> CGImage? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        return renderer.cgImage
    }

    // MARK: - Motion

    /// Sampled, since Core Animation's own in-between of two perspectives bends the cover.
    private func turn(_ card: CoverFlowCardLayer, from start: CGFloat, to end: CGFloat, geometry: CoverFlowGeometry) {
        let steps = 48
        let values = (0...steps).map { step -> CATransform3D in
            let progress = CGFloat(step) / CGFloat(steps)
            return geometry.pose(0, flip: start + (end - start) * Self.eased(progress))
        }
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = values.map { NSValue(caTransform3D: $0) }
        animation.duration = Timing.flip
        animation.calculationMode = .linear
        card.transform = values[steps]
        card.add(animation, forKey: "turn")
    }

    /// Leaves at once and comes to rest slowly, without pausing edge-on.
    static func eased(_ t: CGFloat) -> CGFloat {
        t < 0.4 ? 0.5 * pow(t / 0.4, 1.7) : 1 - 0.5 * pow((1 - t) / 0.6, 2.55)
    }

    private func animate(_ layer: CALayer, _ key: String, from: Any? = nil, to: Any, duration: CFTimeInterval,
                         timing: CAMediaTimingFunction) {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from ?? layer.value(forKeyPath: key)
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = timing
        layer.setValue(to, forKeyPath: key)
        layer.add(animation, forKey: key)
    }
}

/// One cover with its reflection, turning about the cover's center.
final class CoverFlowCardLayer: CALayer {
    static let stillActions: [String: CAAction] = Dictionary(uniqueKeysWithValues:
        ["position", "bounds", "transform", "opacity", "contents", "hidden", "sublayers", "backgroundColor", "onOrderIn", "onOrderOut"].map { ($0, NSNull()) })

    let shade = CALayer()
    private let face = CALayer()
    private let markLayer = CALayer()
    private let mirror = CALayer()

    init(side: CGFloat, scale: CGFloat, floor: CGFloat = 0) {
        super.init()
        // `floor` is the floor's gray; the reflection's height is kept apart so dark mode stays black.
        let reflection = side * CoverFlowGeometry.reflectionRatio
        let height = side + 1 + reflection
        bounds = CGRect(x: 0, y: 0, width: side, height: height)
        anchorPoint = CGPoint(x: 0.5, y: side / 2 / height)
        backgroundColor = CGColor(gray: floor, alpha: 1)
        allowsEdgeAntialiasing = true

        face.frame = CGRect(x: 0, y: 0, width: side, height: side)
        markLayer.frame = face.frame
        markLayer.contentsScale = scale
        let ground = CALayer()
        ground.frame = CGRect(x: 0, y: side + 1, width: side, height: reflection)
        ground.masksToBounds = true
        mirror.frame = CGRect(x: 0, y: 0, width: side, height: side)
        mirror.transform = CATransform3DMakeScale(1, -1, 1)
        for layer in [face, mirror] {
            layer.backgroundColor = CGColor(gray: CoverFlowReflection.placeholder(floor: floor), alpha: 1)
            layer.contentsGravity = .resizeAspectFill
            layer.masksToBounds = true
        }
        let fade = CAGradientLayer()
        fade.frame = ground.bounds
        fade.colors = CoverFlowReflection.stops.map { CGColor(gray: floor, alpha: $0.opacity) }
        fade.locations = CoverFlowReflection.stops.map { NSNumber(value: $0.location) }
        shade.frame = bounds
        shade.backgroundColor = CGColor(gray: floor, alpha: 1)

        ground.addSublayer(mirror)
        ground.addSublayer(fade)
        for layer in [face, markLayer, ground, shade] { addSublayer(layer) }
        for layer in [self, face, markLayer, ground, mirror, fade, shade] { layer.actions = Self.stillActions }
    }

    /// Core Animation copies layers for presentation.
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setCover(_ image: CGImage) {
        face.contents = image
        mirror.contents = image
    }

    func setMarks(_ image: CGImage?) { markLayer.contents = image }
}

/// The floor's shading, shared by the live row and its turning picture.
enum CoverFlowReflection {
    static let stops: [(opacity: Double, location: Double)] = [(0.55, 0), (0.9, 0.55), (1, 1)]

    /// Black in dark mode, white in light.
    static func floor(_ scheme: ColorScheme) -> CGFloat { scheme == .dark ? 0 : 1 }

    /// A cover still loading, a step off the floor.
    static func placeholder(floor: CGFloat) -> CGFloat { floor < 0.5 ? 0.14 : 0.88 }
}

struct CoverFlowCaption: View {
    let title: String
    let subtitle: String
    @Environment(\.colorScheme) private var colorScheme

    /// The captions' grays on a floor of the given gray.
    static func ink(floor: CGFloat) -> (title: Double, subtitle: Double) {
        floor < 0.5 ? (1, 0.65) : (0, 0.4)
    }

    var body: some View {
        let floor = CoverFlowReflection.floor(colorScheme)
        let ink = Self.ink(floor: floor)
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color(white: ink.title))
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(Color(white: ink.subtitle))
        }
        .lineLimit(1)
        .shadow(color: Color(white: floor).opacity(0.8), radius: 4)
    }
}

private extension PlatformImage {
    var flipImage: CGImage? {
        #if os(macOS)
        cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        cgImage
        #endif
    }
}

#if os(iOS)
/// Hosts the turn above the live row.
struct CoverFlowFlipHost: UIViewRepresentable {
    let flip: CoverFlowFlip

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.layer.addSublayer(flip.root)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
#elseif os(macOS)
/// Hosts the Core Animation turn above the live row on macOS.
/// Uses a flipped view so its hosting layer flips coordinates once for all
/// child layers, matching UIKit's top-left origin and reflection gradients.
struct CoverFlowFlipHost: NSViewRepresentable {
    let flip: CoverFlowFlip

    func makeNSView(context: Context) -> FlippedHostView {
        let view = FlippedHostView()
        view.wantsLayer = true
        view.layer?.addSublayer(flip.root)
        return view
    }

    func updateNSView(_ view: FlippedHostView, context: Context) {
        if flip.root.superlayer !== view.layer {
            view.layer?.addSublayer(flip.root)
        }
    }

    final class FlippedHostView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif

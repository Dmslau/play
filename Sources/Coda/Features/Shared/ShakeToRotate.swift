#if os(iOS)
import Combine
import CoreMotion
import SwiftUI
import UIKit
import os

/// Shake the device to flip Coda between portrait and landscape.
///
/// Portrait Orientation Lock stops the system from following the device, but
/// an app may still ask its scene for a new geometry. The controller reads the
/// accelerometer through Core Motion, and on a shake requests the other axis;
/// once the scene has turned, the app delegate's `supportedOrientations` pins
/// it there, so autorotation cannot undo the switch.
@MainActor
public final class ShakeOrientationController {
    public static let shared = ShakeOrientationController()

    /// Orientations the app delegate reports. Matches Info.plist until a
    /// shake pins one axis.
    public static var supportedOrientations: UIInterfaceOrientationMask {
        shared.forcedMask ?? defaultMask
    }

    private static var defaultMask: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    /// Quiet period after a switch, covering the rotation and the hand settling.
    nonisolated fileprivate static let cooldown: TimeInterval = 1.2

    private let motion = CMMotionManager()
    /// Samples are analysed here, so the 50 Hz stream never touches the main
    /// thread and cannot compete with the rotation animation.
    private let motionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Coda.ShakeToRotate"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        return queue
    }()
    private let detector = ShakeDetector()
    private let haptics = UIImpactFeedbackGenerator(style: .medium)
    private var forcedMask: UIInterfaceOrientationMask?
    /// Watches a requested rotation until it lands, then pins it.
    private var geometryObservation: NSKeyValueObservation?
    /// How the phone was held at the last shake; turning it away from that
    /// (only reported with orientation lock off) hands control back to the system.
    private var deviceOrientationAtSwitch: UIDeviceOrientation = .unknown
    private var generatesOrientationNotifications = false
    private var lastSwitch: TimeInterval = 0
    private var savedShakeToEdit: Bool?
    private let log = Logger(subsystem: "wow.caicai.coda", category: "ShakeToRotate")

    private var observers: [AnyCancellable] = []

    private init() {}

    /// Called once at launch. Follows the setting and the app's foreground
    /// state directly, independent of any SwiftUI view being on screen.
    public func activate() {
        // iPhone only: iPad supports multitasking and follows the system orientation.
        guard UIDevice.current.userInterfaceIdiom == .phone, observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            SettingsManager.shared.$shakeToRotate
                .removeDuplicates()
                .sink { [weak self] isOn in
                    // @Published emits before the stored value changes.
                    if !isOn { self?.releaseOrientation() }
                    self?.updateListening(settingOn: isOn)
                },
            center.publisher(for: UIApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in self?.updateListening() },
            center.publisher(for: UIApplication.willResignActiveNotification)
                .sink { [weak self] _ in self?.setListening(false) },
            center.publisher(for: UIDevice.orientationDidChangeNotification)
                .sink { [weak self] _ in self?.deviceOrientationDidChange() },
        ]
    }

    private func updateListening(settingOn: Bool? = nil) {
        let isOn = settingOn ?? SettingsManager.shared.shakeToRotate
        setListening(isOn && UIApplication.shared.applicationState == .active)
    }

    private func setListening(_ listening: Bool) {
        if listening { start() } else { stop() }
    }

    /// UIKit's own shake gesture, delivered to the key window. Backs up the
    /// accelerometer path and is the only one the Simulator can send.
    func systemShakeDetected() {
        guard !observers.isEmpty, SettingsManager.shared.shakeToRotate else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSwitch > Self.cooldown else { return }
        toggleOrientation(gravityX: detector.gravityX, at: now)
    }

    /// With Portrait Orientation Lock on, the system stops reporting device
    /// orientation changes; with it off, turning the phone reports one. A change
    /// away from where the phone was held at the last shake therefore means
    /// autorotation is available and wanted, so the pin is released and the
    /// system rotates as usual.
    private func deviceOrientationDidChange() {
        guard forcedMask != nil || geometryObservation != nil else { return }
        let orientation = UIDevice.current.orientation
        // Face up/down and upside down (unsupported on iPhone) say nothing about intent.
        guard [.portrait, .landscapeLeft, .landscapeRight].contains(orientation),
              orientation != deviceOrientationAtSwitch,
              // The shake itself can jiggle the reported orientation.
              ProcessInfo.processInfo.systemUptime - lastSwitch > Self.cooldown else { return }
        releaseOrientation()
    }

    /// Turning the setting off hands orientation back to the system.
    func releaseOrientation() {
        guard forcedMask != nil || geometryObservation != nil else { return }
        geometryObservation = nil
        forcedMask = nil
        if let scene = activeScene { updateSupportedOrientations(in: scene) }
    }

    private func start() {
        // Shake would otherwise also raise the system "Undo Typing" alert.
        if savedShakeToEdit == nil {
            savedShakeToEdit = UIApplication.shared.applicationSupportsShakeToEdit
            UIApplication.shared.applicationSupportsShakeToEdit = false
        }
        if !generatesOrientationNotifications {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            generatesOrientationNotifications = true
        }
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        haptics.prepare()
        let detector = detector
        motionQueue.addOperation { detector.reset() }
        motion.deviceMotionUpdateInterval = 1.0 / 50.0
        motion.startDeviceMotionUpdates(to: motionQueue) { data, _ in
            guard let data, detector.isShake(data) else { return }
            let gravityX = data.gravity.x, time = data.timestamp
            DispatchQueue.main.async {
                ShakeOrientationController.shared.toggleOrientation(gravityX: gravityX, at: time)
            }
        }
    }

    private func stop() {
        if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
        if generatesOrientationNotifications {
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            generatesOrientationNotifications = false
        }
        if let savedShakeToEdit {
            UIApplication.shared.applicationSupportsShakeToEdit = savedShakeToEdit
            self.savedShakeToEdit = nil
        }
    }

    private func toggleOrientation(gravityX: Double, at time: TimeInterval) {
        // The accelerometer and UIKit's shake event can both report one shake.
        guard time - lastSwitch > Self.cooldown else { return }
        lastSwitch = time
        guard let scene = activeScene else {
            log.error("No window scene to rotate")
            return
        }
        let target: UIInterfaceOrientationMask
        if scene.interfaceOrientation.isLandscape {
            target = .portrait
        } else {
            // Turn toward the side the device is tilted to; gravity.x < 0 means
            // the left edge is lower, i.e. device landscapeLeft, interface landscapeRight.
            target = gravityX > 0 ? .landscapeLeft : .landscapeRight
        }
        deviceOrientationAtSwitch = UIDevice.current.orientation
        haptics.impactOccurred()
        haptics.prepare()
        rotate(scene, to: target)
    }

    /// Turns the scene the way the system's own autorotation does.
    ///
    /// Narrowing the supported orientations first would make UIKit force the
    /// rotation itself, with a different, abrupt animation. Instead the scene
    /// briefly allows every orientation (the current one included, so nothing
    /// moves yet), the system rotates it through `requestGeometryUpdate`, and
    /// only once it has arrived is the orientation pinned, so autorotation
    /// cannot turn it back.
    private func rotate(_ scene: UIWindowScene, to target: UIInterfaceOrientationMask) {
        guard #available(iOS 16.0, *) else { return }
        geometryObservation = nil
        forcedMask = nil
        updateSupportedOrientations(in: scene)
        geometryObservation = scene.observe(\.effectiveGeometry, options: [.new]) { scene, _ in
            DispatchQueue.main.async {
                ShakeOrientationController.shared.pinIfArrived(scene, at: target)
            }
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { [log] error in
            log.error("Geometry update failed: \(error.localizedDescription, privacy: .public)")
            DispatchQueue.main.async { ShakeOrientationController.shared.geometryObservation = nil }
        }
        // Already there (e.g. the device was turned meanwhile): pin right away.
        pinIfArrived(scene, at: target)
    }

    private func pinIfArrived(_ scene: UIWindowScene, at target: UIInterfaceOrientationMask) {
        let current = UIInterfaceOrientationMask(scene.interfaceOrientation)
        guard geometryObservation != nil, !current.isEmpty, target.contains(current) else { return }
        geometryObservation = nil
        forcedMask = target
        updateSupportedOrientations(in: scene)
    }

    private func updateSupportedOrientations(in scene: UIWindowScene) {
        guard #available(iOS 16.0, *) else { return }
        for window in scene.windows {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
    }

    private var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

/// Counts jolts in the motion stream. Used only on the controller's serial
/// motion queue, so its state needs no further synchronisation.
private final class ShakeDetector: @unchecked Sendable {
    /// Peak user acceleration, in g, that counts as one jolt of a shake.
    private static let joltThreshold = 1.1
    /// Jolts needed inside `shakeWindow` to count as a shake.
    private static let joltsPerShake = 2
    private static let shakeWindow: TimeInterval = 0.6
    /// Minimum gap between jolts, so one spike over several samples counts once.
    private static let joltSpacing: TimeInterval = 0.08

    private var jolts: [TimeInterval] = []
    private var lastShake: TimeInterval = 0
    private let lock = NSLock()
    private var latestGravityX: Double = 0

    /// Latest sideways gravity, read on the main thread for the system shake path.
    var gravityX: Double {
        lock.lock(); defer { lock.unlock() }
        return latestGravityX
    }

    func reset() { jolts.removeAll() }

    func isShake(_ data: CMDeviceMotion) -> Bool {
        lock.lock(); latestGravityX = data.gravity.x; lock.unlock()
        let a = data.userAcceleration
        let magnitude = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
        let now = data.timestamp
        guard now - lastShake > ShakeOrientationController.cooldown,
              magnitude > Self.joltThreshold else { return false }
        if let last = jolts.last, now - last < Self.joltSpacing { return false }
        jolts.append(now)
        jolts.removeAll { now - $0 > Self.shakeWindow }
        guard jolts.count >= Self.joltsPerShake else { return false }
        jolts.removeAll()
        lastShake = now
        return true
    }
}

extension UIWindow {
    override open func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            ShakeOrientationController.shared.systemShakeDetected()
        }
        super.motionEnded(motion, with: event)
    }
}
#endif

#if os(iOS)
private extension UIInterfaceOrientationMask {
    init(_ orientation: UIInterfaceOrientation) {
        switch orientation {
        case .portrait: self = .portrait
        case .portraitUpsideDown: self = .portraitUpsideDown
        case .landscapeLeft: self = .landscapeLeft
        case .landscapeRight: self = .landscapeRight
        default: self = []
        }
    }
}
#endif

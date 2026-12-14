#if os(macOS)
import CoreAudio
import Foundation
import SwiftUI

/// The macOS output model behind the player's route button: the devices, and
/// which one the Mac is using.
///
/// Coda plays to the Mac's own output (`UnitDescriptions.output`), so there is
/// no separate choice to keep: picking a device here changes the system output
/// as Control Centre does, a change made there shows up here, and the system
/// moves the sound itself in either case.
@MainActor
final class AudioOutputController: ObservableObject {
    static let shared = AudioOutputController()

    /// Output devices CoreAudio publishes, in menu order.
    @Published private(set) var devices: [AudioOutputDevice] = []
    @Published private(set) var currentDeviceID: AudioDeviceID?

    private init() {
        refresh()
        installListeners()
    }

    var currentDevice: AudioOutputDevice? {
        AudioOutputDevices.device(currentDeviceID, in: devices)
    }

    /// The name shown on the button and read by VoiceOver.
    var currentDisplayName: String {
        currentDevice?.name ?? String(localized: "系统默认")
    }

    /// Re-read the device list and the system output. The listeners keep both
    /// current; the picker also calls this when it opens.
    func refresh() {
        let next = AudioOutputDevices.current()
        if next != devices { devices = next }
        let current = AudioOutputDevices.defaultDeviceID()
        if current != currentDeviceID { currentDeviceID = current }
    }

    /// The user picked a menu row.
    func select(_ device: AudioOutputDevice) {
        guard device.id != currentDeviceID else { return }
        if !AudioOutputDevices.setDefaultDevice(device.id) {
            PlaybackDiagnostics.note("system output device change refused")
            refresh()
        }
    }

    private func installListeners() {
        for selector in [kAudioHardwarePropertyDevices,
                         kAudioHardwarePropertyDefaultOutputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main
            ) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }
}
#endif

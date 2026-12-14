#if os(macOS)
import CoreAudio
import Foundation

/// The Mac's output devices, read from and written to CoreAudio.
///
/// `AVRoutePickerView` routes AVFoundation playback objects (`AVPlayer`);
/// playback here is an `AVAudioEngine` graph feeding an output unit, so on
/// macOS that picker has nothing to route. Coda's own picker lists the devices
/// and sets the system output instead.
///
/// AirPlay receivers are *not* discovered by this enumeration: CoreAudio only
/// publishes one once macOS itself has materialised it (the user picked it in
/// Sound settings or Control Centre). It then is an ordinary device whose
/// transport type is `kAudioDeviceTransportTypeAirPlay` ('airp').
enum AudioOutputDevices {

    // MARK: - Enumeration

    /// Every device with at least one output channel, in menu order.
    static func current() -> [AudioOutputDevice] {
        ordered(rawDevices().compactMap(describe))
    }

    /// The system default output device, or nil if CoreAudio has none.
    static func defaultDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    /// Makes `deviceID` the Mac's output, as Control Centre and System
    /// Settings do. CoreAudio applies it asynchronously; the default-output
    /// listener reports when it has. False when the system refused.
    @discardableResult
    static func setDefaultDevice(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = deviceID
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &deviceID) == noErr
    }

    private static func rawDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
            size > 0 else { return [] }
        var ids = [AudioDeviceID](
            repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids
    }

    /// Nil for anything the user could not actually pick: input-only devices
    /// (no output channels), hidden devices, devices that refuse to be a
    /// default output (the same rule System Settings › Sound lists by), and
    /// anything whose name or UID CoreAudio will not hand over.
    private static func describe(_ id: AudioDeviceID) -> AudioOutputDevice? {
        guard isOfferable(
            outputChannels: outputChannelCount(id),
            isHidden: uint32Property(id, kAudioDevicePropertyIsHidden).map { $0 != 0 },
            canBeDefault: uint32Property(
                id, kAudioDevicePropertyDeviceCanBeDefaultDevice,
                scope: kAudioDevicePropertyScopeOutput).map { $0 != 0 })
        else { return nil }
        guard let name = stringProperty(id, kAudioObjectPropertyName),
              let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
              !name.isEmpty, !uid.isEmpty
        else { return nil }
        return AudioOutputDevice(
            id: id, uid: uid, name: name, transport: transportType(id),
            dataSource: uint32Property(
                id, kAudioDevicePropertyDataSource,
                scope: kAudioDevicePropertyScopeOutput) ?? 0)
    }

    /// Whether a device belongs in the picker at all. A property CoreAudio
    /// does not report (nil) is not held against the device — plenty of
    /// drivers skip the optional ones.
    static func isOfferable(outputChannels: Int, isHidden: Bool?, canBeDefault: Bool?) -> Bool {
        outputChannels > 0 && isHidden != true && canBeDefault != false
    }

    private static func uint32Property(
        _ id: AudioDeviceID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value
    }

    private static func outputChannelCount(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size)
        else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, storage) == noErr
        else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(
            storage.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(
        _ id: AudioDeviceID, _ selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        guard status == noErr else { return nil }
        return value as String?
    }

    private static func transportType(_ id: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr
        else { return kAudioDeviceTransportTypeUnknown }
        return transport
    }

    // MARK: - Menu order (pure — this is what the tests exercise)

    /// Deduplicated by UID and sorted into the order the menu shows.
    ///
    /// AirPlay endpoints sort last as a group: they come and go, and a device
    /// that appears mid-session must not shove the entry the user is aiming
    /// at somewhere else in the list.
    static func ordered(_ devices: [AudioOutputDevice]) -> [AudioOutputDevice] {
        var seen = Set<String>()
        let unique = devices.filter { seen.insert($0.uid).inserted }
        return unique.sorted { lhs, rhs in
            let (l, r) = (rank(lhs), rank(rhs))
            if l != r { return l < r }
            let byName = lhs.name.localizedStandardCompare(rhs.name)
            if byName != .orderedSame { return byName == .orderedAscending }
            return lhs.uid < rhs.uid
        }
    }

    /// Built-in, then wired, then Bluetooth, then virtual, then AirPlay —
    /// i.e. the picker's section order, with Bluetooth after wired inside
    /// the external section.
    static func rank(_ device: AudioOutputDevice) -> Int {
        switch device.group {
        case .thisMac: return 0
        case .external: return device.kind == .bluetooth ? 2 : 1
        case .virtual: return 3
        case .airPlay: return 4
        }
    }

    // MARK: - Picker model (pure)

    /// The picker's sections, in display order. Empty sections are dropped,
    /// except AirPlay: it is always present so the picker has somewhere to
    /// explain why no receivers are listed (CoreAudio does no discovery).
    static func sections(_ devices: [AudioOutputDevice]) -> [AudioOutputSection] {
        let sorted = ordered(devices)
        return AudioOutputGroup.allCases.compactMap { group in
            let members = sorted.filter { $0.group == group }
            guard !members.isEmpty || group == .airPlay else { return nil }
            return AudioOutputSection(group: group, devices: members)
        }
    }

    /// The device with this ID, or nil while the list does not know it (yet).
    static func device(_ id: AudioDeviceID?, in devices: [AudioOutputDevice]) -> AudioOutputDevice? {
        guard let id else { return nil }
        return devices.first { $0.id == id }
    }
}

/// The picker's sections.
enum AudioOutputGroup: Int, CaseIterable, Sendable {
    /// Built-in speakers and the headphone jack.
    case thisMac
    /// Wired (USB, HDMI, DisplayPort, Thunderbolt, …) and Bluetooth.
    case external
    /// Virtual and aggregate devices (loopback drivers, multi-output).
    case virtual
    /// AirPlay receivers macOS has materialised. Last, because they come and
    /// go and must not shove the row the user is aiming at.
    case airPlay
}

struct AudioOutputSection: Equatable, Sendable {
    let group: AudioOutputGroup
    let devices: [AudioOutputDevice]
}

/// What a device is, as far as the picker's icon and secondary line care.
enum AudioOutputKind: Equatable, Sendable {
    case builtInSpeakers
    case builtInHeadphones
    case bluetooth
    case usb
    case hdmi
    case displayPort
    case thunderbolt
    case airPlay
    case virtual
    case aggregate
    case other

    var group: AudioOutputGroup {
        switch self {
        case .builtInSpeakers, .builtInHeadphones: return .thisMac
        case .airPlay: return .airPlay
        case .virtual, .aggregate: return .virtual
        case .bluetooth, .usb, .hdmi, .displayPort, .thunderbolt, .other: return .external
        }
    }
}

/// One CoreAudio output device, reduced to what the menu and the engine need.
struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    let id: AudioDeviceID
    /// Stable across replug and across launches, unlike the numeric `id`.
    let uid: String
    let name: String
    /// `kAudioDevicePropertyTransportType` — 'airp' for AirPlay endpoints.
    let transport: UInt32
    /// Output-scope `kAudioDevicePropertyDataSource`, 0 when not reported.
    /// On Apple silicon the built-in device reports 'ispk' for the speakers
    /// and 'hdpn' for the headphone jack ("External Headphones").
    var dataSource: UInt32 = 0

    /// `kIOAudioOutputPortSubTypeHeadphones` ('hdpn'); IOKit's constant, so
    /// spelled out rather than importing IOKit for one four-char code.
    static let headphonesDataSource: UInt32 = 0x6864_706E

    var isAirPlay: Bool { transport == kAudioDeviceTransportTypeAirPlay }

    var kind: AudioOutputKind {
        switch transport {
        case kAudioDeviceTransportTypeAirPlay: return .airPlay
        case kAudioDeviceTransportTypeBuiltIn:
            return dataSource == Self.headphonesDataSource ? .builtInHeadphones : .builtInSpeakers
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeUSB: return .usb
        case kAudioDeviceTransportTypeHDMI: return .hdmi
        case kAudioDeviceTransportTypeDisplayPort: return .displayPort
        case kAudioDeviceTransportTypeThunderbolt: return .thunderbolt
        case kAudioDeviceTransportTypeVirtual: return .virtual
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate:
            return .aggregate
        default: return .other
        }
    }

    var group: AudioOutputGroup { kind.group }

    /// SF Symbol for the picker row. Transport decides the family; for the
    /// few products whose default names are recognisable (the Mac's own
    /// speakers, AirPods, HomePod, Apple TV) the name refines it the way
    /// Control Centre's Sound module does. A renamed device just gets the
    /// family glyph.
    var symbolName: String {
        let lower = name.lowercased()
        switch kind {
        case .builtInSpeakers:
            if lower.contains("macbook") { return "laptopcomputer" }
            if lower.contains("imac") { return "desktopcomputer" }
            if lower.contains("mac mini") { return "macmini" }
            if lower.contains("mac studio") { return "macstudio" }
            return "speaker.wave.2"
        case .builtInHeadphones:
            return "headphones"
        case .bluetooth:
            if lower.contains("airpods max") { return "airpodsmax" }
            if lower.contains("airpods pro") { return "airpodspro" }
            if lower.contains("airpods") { return "airpods" }
            return "headphones"
        case .airPlay:
            if lower.contains("homepod mini") { return "homepodmini" }
            if lower.contains("homepod") { return "homepod" }
            if lower.contains("apple tv") { return "appletv" }
            return "airplayaudio"
        case .hdmi, .displayPort:
            return "display"
        case .virtual:
            return "waveform"
        case .aggregate:
            return "square.stack.3d.up"
        case .usb, .thunderbolt, .other:
            return "hifispeaker"
        }
    }
}
#endif

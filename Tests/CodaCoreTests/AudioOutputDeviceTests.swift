#if os(macOS)
import CoreAudio
import Foundation
import Testing
@testable import CodaCore

// macOS output routing. The CoreAudio enumeration itself needs real hardware
// (and an AirPlay endpoint that may not exist on any given machine), so what
// is pinned here is everything downstream of it: how a device list becomes a menu.
@Suite struct AudioOutputDeviceTests {

    // MARK: - Fixtures

    private func device(
        _ name: String, uid: String? = nil, id: AudioDeviceID = 1,
        transport: UInt32 = kAudioDeviceTransportTypeUSB
    ) -> AudioOutputDevice {
        AudioOutputDevice(
            id: id, uid: uid ?? "uid:\(name)", name: name, transport: transport)
    }

    private var builtIn: AudioOutputDevice {
        device("Mac mini Speakers", id: 72, transport: kAudioDeviceTransportTypeBuiltIn)
    }
    private var hdmi: AudioOutputDevice {
        device("OF27UT Pro", id: 90, transport: kAudioDeviceTransportTypeHDMI)
    }
    private var airPlay: AudioOutputDevice {
        device("客厅 HomePod", id: 200, transport: kAudioDeviceTransportTypeAirPlay)
    }

    // MARK: - Menu order

    @Test func airPlayEndpointsSortLastSoTheListDoesNotShiftUnderTheCursor() {
        let ordered = AudioOutputDevices.ordered([airPlay, hdmi, builtIn])
        #expect(ordered.map(\.name) == ["Mac mini Speakers", "OF27UT Pro", "客厅 HomePod"])
    }

    @Test func bluetoothSitsBetweenWiredAndAirPlay() {
        let bt = device("AirPods Pro", id: 5, transport: kAudioDeviceTransportTypeBluetooth)
        let ordered = AudioOutputDevices.ordered([airPlay, bt, hdmi, builtIn])
        #expect(ordered.map(\.name)
            == ["Mac mini Speakers", "OF27UT Pro", "AirPods Pro", "客厅 HomePod"])
    }

    @Test func sameRankSortsByNameAndTheListIsDedupedByUID() {
        let a = device("Zeta", uid: "u1", id: 1)
        let b = device("Alpha", uid: "u2", id: 2)
        // Same UID surfacing twice (a device seen through two enumerations)
        // must not produce two menu rows.
        let duplicate = device("Zeta", uid: "u1", id: 3)
        let ordered = AudioOutputDevices.ordered([a, b, duplicate])
        #expect(ordered.map(\.name) == ["Alpha", "Zeta"])
    }

    @Test func airPlayDevicesAreLabelledAndGetTheAirPlayGlyph() {
        #expect(airPlay.isAirPlay)
        #expect(airPlay.kind == .airPlay && airPlay.group == .airPlay)
        #expect(airPlay.symbolName == "homepod")
        #expect(!builtIn.isAirPlay)
        #expect(builtIn.symbolName == "macmini")
    }

    // MARK: - Picker model

    private var headphoneJack: AudioOutputDevice {
        AudioOutputDevice(
            id: 77, uid: "uid:jack", name: "External Headphones",
            transport: kAudioDeviceTransportTypeBuiltIn,
            dataSource: AudioOutputDevice.headphonesDataSource)
    }

    @Test func theHeadphoneJackIsTheBuiltInDeviceReportingTheHeadphoneDataSource() {
        #expect(headphoneJack.kind == .builtInHeadphones)
        #expect(headphoneJack.symbolName == "headphones")
        #expect(headphoneJack.group == .thisMac)
        // 'ispk', or no data source at all, is the speakers.
        let speakers = AudioOutputDevice(
            id: 71, uid: "s", name: "Speakers",
            transport: kAudioDeviceTransportTypeBuiltIn, dataSource: 0x6973_706B)
        #expect(speakers.kind == .builtInSpeakers)
        #expect(speakers.symbolName == "speaker.wave.2")
    }

    @Test func eachTransportGetsItsOwnFamilyGlyph() {
        let cases: [(UInt32, String, String)] = [
            (kAudioDeviceTransportTypeBuiltIn, "MacBook Pro扬声器", "laptopcomputer"),
            (kAudioDeviceTransportTypeBuiltIn, "iMac Speakers", "desktopcomputer"),
            (kAudioDeviceTransportTypeBuiltIn, "Mac Studio Speakers", "macstudio"),
            (kAudioDeviceTransportTypeBluetooth, "小明的AirPods Pro", "airpodspro"),
            (kAudioDeviceTransportTypeBluetoothLE, "AirPods Max", "airpodsmax"),
            (kAudioDeviceTransportTypeBluetooth, "AirPods", "airpods"),
            (kAudioDeviceTransportTypeBluetooth, "Sony WH-1000XM5", "headphones"),
            (kAudioDeviceTransportTypeAirPlay, "卧室 HomePod mini", "homepodmini"),
            (kAudioDeviceTransportTypeAirPlay, "客厅 HomePod", "homepod"),
            (kAudioDeviceTransportTypeAirPlay, "Living Room Apple TV", "appletv"),
            (kAudioDeviceTransportTypeAirPlay, "Sonos Five", "airplayaudio"),
            (kAudioDeviceTransportTypeHDMI, "LG TV", "display"),
            (kAudioDeviceTransportTypeDisplayPort, "DELL U2723QE", "display"),
            (kAudioDeviceTransportTypeUSB, "Scarlett 2i2", "hifispeaker"),
            (kAudioDeviceTransportTypeThunderbolt, "Apollo Twin", "hifispeaker"),
            (kAudioDeviceTransportTypeVirtual, "BlackHole 2ch", "waveform"),
            (kAudioDeviceTransportTypeAggregate, "多输出设备", "square.stack.3d.up"),
            (kAudioDeviceTransportTypeUnknown, "Mystery", "hifispeaker"),
        ]
        for (transport, name, symbol) in cases {
            #expect(device(name, transport: transport).symbolName == symbol, "\(name)")
        }
    }

    @Test func sectionsFollowTheSoundModuleOrderAndDropEmptyOnesExceptAirPlay() {
        let bt = device("AirPods Pro", id: 5, transport: kAudioDeviceTransportTypeBluetooth)
        let virtual = device("BlackHole 2ch", id: 6, transport: kAudioDeviceTransportTypeVirtual)
        let sections = AudioOutputDevices.sections([airPlay, virtual, bt, hdmi, headphoneJack, builtIn])
        #expect(sections.map(\.group) == [.thisMac, .external, .virtual, .airPlay])
        #expect(sections[0].devices.map(\.name) == ["External Headphones", "Mac mini Speakers"])
        // Wired before Bluetooth inside the external section.
        #expect(sections[1].devices.map(\.name) == ["OF27UT Pro", "AirPods Pro"])
        #expect(sections[3].devices == [airPlay])
    }

    @Test func theAirPlaySectionIsKeptEvenEmptySoThePickerCanExplainWhy() {
        let sections = AudioOutputDevices.sections([builtIn, hdmi])
        #expect(sections.map(\.group) == [.thisMac, .external, .airPlay])
        #expect(sections.last?.devices.isEmpty == true)
    }

    @Test func virtualDevicesSortBeforeAirPlaySoReceiversStillComeLast() {
        let virtual = device("BlackHole 2ch", id: 6, transport: kAudioDeviceTransportTypeVirtual)
        #expect(AudioOutputDevices.ordered([airPlay, virtual, builtIn]).map(\.name)
            == ["Mac mini Speakers", "BlackHole 2ch", "客厅 HomePod"])
    }

    @Test func onlyDevicesThatCanActuallyBeSelectedAreOffered() {
        #expect(AudioOutputDevices.isOfferable(outputChannels: 2, isHidden: false, canBeDefault: true))
        // Properties a driver does not report are not held against it.
        #expect(AudioOutputDevices.isOfferable(outputChannels: 2, isHidden: nil, canBeDefault: nil))
        #expect(!AudioOutputDevices.isOfferable(outputChannels: 0, isHidden: false, canBeDefault: true))
        #expect(!AudioOutputDevices.isOfferable(outputChannels: 2, isHidden: true, canBeDefault: true))
        #expect(!AudioOutputDevices.isOfferable(outputChannels: 2, isHidden: false, canBeDefault: false))
    }

    @Test func theCurrentDeviceIsFoundByIDOrLeftUnknown() {
        let devices = [builtIn, hdmi]
        #expect(AudioOutputDevices.device(hdmi.id, in: devices) == hdmi)
        #expect(AudioOutputDevices.device(nil, in: devices) == nil)
        // An output the list does not know (yet) says nothing rather than guessing.
        #expect(AudioOutputDevices.device(999, in: devices) == nil)
    }
}
#endif

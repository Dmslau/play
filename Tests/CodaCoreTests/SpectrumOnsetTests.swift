import AVFoundation
import Foundation
import Testing
@testable import CodaCore

@Suite struct SpectrumOnsetTests {
    private static func sineBuffer(frequency: Float, frames: AVAudioFrameCount = 2048,
                                   sampleRate: Double = 44_100) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let left = buffer.floatChannelData![0]
        let right = buffer.floatChannelData![1]
        for i in 0..<Int(frames) {
            let sample = 0.4 * sinf(2 * .pi * frequency * Float(i) / Float(sampleRate))
            left[i] = sample
            right[i] = sample
        }
        return buffer
    }

    @Test func silenceAndRefractoryPeriodRejectFalseAttacks() {
        var detector = SpectrumOnsetDetector()
        #expect(detector.advance(flux: 0, audible: false, delta: 0.012) == 0)
        #expect(detector.advance(flux: 0.4, audible: true, delta: 0.012) > 0)
        #expect(detector.advance(flux: 1, audible: true, delta: 0.012) == 0)
        for _ in 0..<100 { _ = detector.advance(flux: 0, audible: true, delta: 0.012) }
        #expect(detector.advance(flux: 1, audible: false, delta: 0.012) == 0)
    }

    @Test func peaksSurviveDisplayGapsButExpireAndAreConsumedOnce() {
        let mailbox = SpectrumOnsetMailbox()
        #expect(mailbox.publish(bass: 0.9, melody: 0.2, now: 1))
        #expect(mailbox.publish(bass: 0.1, melody: 0.8, now: 1.01))
        let peaks = mailbox.take(now: 1.03)
        #expect(peaks.bass == 0.9 && peaks.melody == 0.8)
        #expect(mailbox.take(now: 1.04).bass == 0)
        #expect(mailbox.publish(bass: 1, melody: 1, now: 2))
        for i in 1...20 {
            #expect(mailbox.publish(bass: 0, melody: 0, now: 2 + Double(i) * 0.01))
        }
        #expect(mailbox.take(now: 2.21).bass == 0)
    }

    @MainActor
    @Test func detachedChannelKeepsActiveSpectrumLiveUntilActivated() {
        let spectrum = AudioSpectrum()
        let activeSink = spectrum.makeStreamingSink()
        let bassTone = Self.sineBuffer(frequency: 100)
        let trebleTone = Self.sineBuffer(frequency: 4_000)

        for _ in 0..<4 { activeSink(bassTone) }
        #expect(spectrum.tapState == .tapped)
        #expect(spectrum.isLive)
        let activeBassBefore = spectrum.backgroundLevel(at: 0)
        let activeTrebleBefore = spectrum.backgroundLevel(at: 4)
        #expect(activeBassBefore > 0.5)

        // Preloading AutoMix creates a detached channel: active track must stay live and isolated.
        let standby = spectrum.makeDetachedChannel()
        #expect(spectrum.tapState == .tapped)
        #expect(spectrum.isLive)
        #expect(spectrum.backgroundLevel(at: 0) == activeBassBefore)
        #expect(spectrum.backgroundLevel(at: 4) == activeTrebleBefore)

        // Incoming deck begins decoding during crossfade before handoff.
        for _ in 0..<4 { standby.sink(trebleTone) }
        #expect(spectrum.backgroundLevel(at: 0) == activeBassBefore)
        #expect(spectrum.backgroundLevel(at: 4) == activeTrebleBefore)

        // At AutoMix handoff, activating the channel switches cleanly to the incoming track.
        spectrum.activate(standby)
        #expect(spectrum.tapState == .tapped)
        #expect(spectrum.isLive)
        #expect(spectrum.backgroundLevel(at: 4) > activeTrebleBefore)
        #expect(spectrum.backgroundLevel(at: 0) < activeBassBefore)
    }
}

import CoreML
import Foundation
import Testing

@testable import CodaCore

@Suite @MainActor struct AutoMixPreferencesTests {
    private func makeDefaults() -> UserDefaults {
        let name = "automix-preferences-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func startsFromMeloXDefaults() {
        let configuration = AutoMixPreferences(defaults: makeDefaults()).configuration
        #expect(configuration.mode == .smart)
        #expect(configuration.transitionBars == 8)
        #expect(configuration.tailCutBars == 4)
        #expect(configuration.fixedDuration == 8)
        #expect(configuration.preloadLeadTime == 90)
        #expect(configuration.fadeCurve == .equalPower)
        #expect(configuration.tempoMatchingEnabled)
        #expect(configuration.maximumTempoAdjustmentPercent == 5)
        #expect(configuration.skipsQuietOpening)
        #expect(configuration.minimumAnalysisConfidence == 0.42)
        #expect(configuration.analyzesStreamingTracks)
        #expect(configuration.fallbackBehavior == .crossfade)
    }

    @Test func persistsAndClampsChoices() {
        let defaults = makeDefaults()
        let preferences = AutoMixPreferences(defaults: defaults)
        preferences.mode = .fixed
        preferences.tailCutBars = .none
        preferences.fixedDuration = 60
        preferences.minimumAnalysisConfidence = 0
        #expect(preferences.fixedDuration == AutoMixPreferences.fixedDurationRange.upperBound)
        #expect(preferences.minimumAnalysisConfidence == AutoMixPreferences.minimumAnalysisConfidenceRange.lowerBound)

        let reloaded = AutoMixPreferences(defaults: defaults)
        #expect(reloaded.mode == .fixed)
        #expect(reloaded.tailCutBars == .none)
        #expect(reloaded.fixedDuration == AutoMixPreferences.fixedDurationRange.upperBound)

        reloaded.reset()
        #expect(AutoMixPreferences(defaults: defaults).configuration == AutoMixPreferences(defaults: makeDefaults()).configuration)
    }

    /// The analyzer looks the compiled model up in the package's resource bundle.
    @Test func bundlesTheBeatNetModel() throws {
        let url = try #require(AutoMixAudioAnalyzer.bundledModelURL)
        let model = try MLModel(contentsOf: url)
        #expect(!model.modelDescription.inputDescriptionsByName.isEmpty)
    }
}

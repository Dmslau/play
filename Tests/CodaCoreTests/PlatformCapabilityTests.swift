import Testing
@testable import CodaCore

@Suite("Platform capabilities match registered endpoints")
@MainActor
struct PlatformCapabilityTests {
    private var adapters: [MusicProvider] {
        MusicProvider.allCases.filter { !($0.platform is StubMusicPlatform) }
    }

    @Test func registeredFeaturesHaveTheirCapability() {
        for provider in adapters {
            for requirement in PlatformCapabilityContract.requirements {
                for feature in requirement.features where provider.supports(feature) {
                    #expect(requirement.isAdopted(provider.platform),
                            "\(provider) registers \(feature) but does not adopt \(requirement.name)")
                }
            }
        }
    }

    @Test func adoptedCapabilitiesHaveARegisteredFeature() {
        // A plugin platform adopts every capability and registers what its plugin
        // serves; other suites register such platforms while this one runs.
        for provider in adapters where !(provider.platform is ScriptPlatform) {
            for requirement in PlatformCapabilityContract.requirements where requirement.isAdopted(provider.platform) {
                #expect(requirement.features.contains(where: provider.supports),
                        "\(provider) adopts \(requirement.name) but registers none of its features")
            }
        }
    }

    @Test func homeModulesUseDeclaredFeedBlocks() {
        for provider in adapters {
            for case .discovery(let slot) in provider.homeModules {
                #expect(provider.homeFeedBlock(slot) != nil, "\(provider) shows \(slot.rawValue) without declaring it")
            }
        }
        for provider in adapters where !provider.homeDiscoverySlots.isEmpty {
            #expect(provider.platform is any PlatformHomeFeed, "\(provider) declares a home feed it does not serve")
        }
    }
}

import Foundation

/// A plugin or a plugin index as it sits in the sync folder. The package
/// itself is a file of its own, named by its digest.
struct SyncedPlugin: SyncedItem {
    struct Package: Codable, Equatable, Sendable {
        var version: String
        var digest: String
        var origin: InstalledPlugin.Origin
        /// Whether the user enabled exactly this package on a device.
        var approved: Bool
        var states: [String: PluginSourceState]
    }

    var package: Package?
    /// The address of a plugin index.
    var index: String?

    static func indexID(_ url: String) -> String { "index:" + url }

    private struct Content: Encodable {
        let digest: String?
        let approved: Bool?
        let states: [String: PluginSourceState]?
        let index: String?
    }

    var contentDigest: String {
        Self.digest(of: Content(digest: package?.digest, approved: package?.approved, states: package?.states, index: index))
    }

    /// The newer version is kept; the same one takes the synced switches.
    func yields(to remote: SyncedPlugin) -> Bool {
        guard let own = package.flatMap({ SemanticVersion($0.version) }),
              let offered = remote.package.flatMap({ SemanticVersion($0.version) }) else { return true }
        return own <= offered
    }
}

extension SyncSource where Value == SyncedPlugin {
    /// The plugins and plugin indexes on this device.
    static func plugins(_ manager: @escaping @MainActor () -> PluginManager) -> Self {
        Self(prepare: { await manager().bootstrap() },
             items: { manager().syncedPlugins },
             apply: { id, value, transport in
                 try await manager().applySynced(id, value) { digest in
                     try await transport.repository.readPackage(digest, connectionID: transport.connectionID)
                 }
             },
             remove: { manager().removeSynced($0) },
             uploadFiles: { items, transport, force in
                 let digests = Set(items.values.compactMap(\.package?.digest))
                 for (id, value) in items {
                     guard let digest = value.package?.digest else { continue }
                     if !force, await transport.repository.hasPackage(digest, deviceID: transport.deviceID) { continue }
                     // An entry this device could not install has no files here.
                     guard let files = try manager().packageFiles(of: id, digest: digest) else { continue }
                     try await transport.repository.writePackage(files, digest: digest, deviceID: transport.deviceID,
                                                                 connectionID: transport.connectionID)
                 }
                 await transport.repository.prunePackages(keeping: digests, deviceID: transport.deviceID)
             })
    }
}

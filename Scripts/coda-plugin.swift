#!/usr/bin/env swift
// Packs and signs Coda plugins (PluginSDK). Usage:
//   swift Scripts/coda-plugin.swift digest <folder>
//   swift Scripts/coda-plugin.swift keygen <private-key-file>
//   swift Scripts/coda-plugin.swift sign <folder> <private-key-file>
//   swift Scripts/coda-plugin.swift pack <folder> [output.codaplugin]
// The digest matches PluginArchive.digest(of:): every file but coda.sig.json
// and dotfiles, as sorted "path\0sha256" lines, hashed with SHA-256.

import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func hex(_ data: some Sequence<UInt8>) -> String { data.map { String(format: "%02x", $0) }.joined() }

func digest(of folder: URL) throws -> String {
    let base = folder.standardizedFileURL.path
    guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else {
        fail("cannot read \(folder.path)")
    }
    var lines: [String] = []
    for case let url as URL in enumerator {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
        var relative = url.standardizedFileURL.path
        if relative.hasPrefix(base) { relative = String(relative.dropFirst(base.count)) }
        relative = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard relative != "coda.sig.json", !relative.hasPrefix("."), !relative.contains("/.") else { continue }
        lines.append(relative + "\u{0}" + hex(SHA256.hash(data: try Data(contentsOf: url))))
    }
    return hex(SHA256.hash(data: Data(lines.sorted().joined(separator: "\n").utf8)))
}

let arguments = CommandLine.arguments.dropFirst()
guard let command = arguments.first else { fail("usage: coda-plugin.swift digest|keygen|sign|pack …") }
let rest = Array(arguments.dropFirst())

switch command {
case "digest":
    guard let path = rest.first else { fail("usage: digest <folder>") }
    print(try digest(of: URL(fileURLWithPath: path)))

case "keygen":
    guard let path = rest.first else { fail("usage: keygen <private-key-file>") }
    guard !FileManager.default.fileExists(atPath: path) else { fail("\(path) exists") }
    let key = Curve25519.Signing.PrivateKey()
    try Data(key.rawRepresentation.base64EncodedString().utf8).write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    print("public key: \(key.publicKey.rawRepresentation.base64EncodedString())")
    print("Keep \(path) private; users pin this key at their first install.")

case "sign":
    guard rest.count == 2 else { fail("usage: sign <folder> <private-key-file>") }
    let folder = URL(fileURLWithPath: rest[0])
    let encoded = try String(contentsOfFile: rest[1], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let raw = Data(base64Encoded: encoded) else { fail("bad key file") }
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    let value = try digest(of: folder)
    let signature = try key.signature(for: Data(value.utf8))
    let json: [String: String] = ["publicKey": key.publicKey.rawRepresentation.base64EncodedString(),
                                  "signature": signature.base64EncodedString()]
    let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: folder.appendingPathComponent("coda.sig.json"))
    print("signed \(value)")

case "pack":
    guard let path = rest.first else { fail("usage: pack <folder> [output]") }
    let folder = URL(fileURLWithPath: path).standardizedFileURL
    let manifestData = try Data(contentsOf: folder.appendingPathComponent("plugin.json"))
    guard let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
          let id = manifest["id"] as? String, let version = manifest["version"] as? String else { fail("plugin.json needs id and version") }
    let output = URL(fileURLWithPath: rest.count > 1 ? rest[1] : "\(id)-\(version).codaplugin").standardizedFileURL
    try? FileManager.default.removeItem(at: output)
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.currentDirectoryURL = folder
    zip.arguments = ["-qrX", output.path, ".", "-x", ".*", "*/.*"]
    try zip.run()
    zip.waitUntilExit()
    guard zip.terminationStatus == 0 else { fail("zip failed") }
    let package = try Data(contentsOf: output)
    print(output.path)
    print("content digest: \(try digest(of: folder))")
    print("package sha256: \(hex(SHA256.hash(data: package)))")

default:
    fail("unknown command \(command)")
}

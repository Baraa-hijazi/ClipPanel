//
//  UpdateManifest.swift
//  ClipPanel
//
//  What a release says about itself, and the rules for believing it. Pure, no networking.
//

import CryptoKit
import Foundation

nonisolated struct SemanticVersion: Comparable, Equatable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    /// Accepts "1", "1.2", or "1.2.3", digits only. Anything else is not a version.
    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) })
        else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count else { return nil }
        major = numbers[0]
        minor = numbers.count > 1 ? numbers[1] : 0
        patch = numbers.count > 2 ? numbers[2] : 0
    }

    static func < (left: SemanticVersion, right: SemanticVersion) -> Bool {
        (left.major, left.minor, left.patch) < (right.major, right.minor, right.patch)
    }
}

nonisolated enum UpdateError: Error, Equatable {
    /// The release has no update information attached (releases before the updater existed).
    case nothingPublished
    case network(String)
    case badSignature
    case malformedManifest
    case wrongApp
    case hashMismatch
    case badPackage(String)
    case cannotInstallHere

    /// What the user is told. Plain words, and never a suggestion to bypass a failed check.
    var userMessage: String {
        switch self {
        case .nothingPublished:
            "No update information is published for the latest release yet."
        case .network(let detail):
            "Could not reach GitHub to check for updates. \(detail)"
        case .badSignature:
            "The update information was not signed by ClipPanel's developer, so it was ignored. Nothing was installed."
        case .malformedManifest:
            "The update information could not be read. Nothing was installed."
        case .wrongApp:
            "The update on offer is not for this app. Nothing was installed."
        case .hashMismatch:
            "The downloaded update does not match what the developer signed. Nothing was installed."
        case .badPackage(let detail):
            "The downloaded update is not a valid copy of ClipPanel (\(detail)). Nothing was installed."
        case .cannotInstallHere:
            "ClipPanel cannot replace itself where it is. Move it to your Applications folder and try again."
        }
    }
}

/// The signed description of a release, published next to it as `update.json`.
nonisolated struct UpdateManifest: Codable, Equatable, Sendable {
    let version: String
    let tag: String
    let asset: String
    let sha256: String
    let bundleIdentifier: String

    /// Structural checks that do not depend on trust: the fields are what the fetch script will
    /// accept, they agree with each other, and the update is for this app.
    func validate(forBundleIdentifier expected: String) throws {
        guard SemanticVersion(version) != nil,
              tag == "v\(version)",
              asset == "ClipPanel-\(version).zip" || asset == "ClipPanel-\(version)-unsigned.zip",
              sha256.count == 64,
              sha256.allSatisfy({ $0.isHexDigit })
        else { throw UpdateError.malformedManifest }
        guard bundleIdentifier == expected else { throw UpdateError.wrongApp }
    }
}

nonisolated enum UpdateVerifier {
    /// The developer's Ed25519 public key. The matching private key never leaves the developer's
    /// Mac (see Scripts/update-signing.swift). An update is believed only if its manifest carries a
    /// valid signature from that key, which is what stops anyone who gains access to the GitHub
    /// repository, or to the network path, from shipping code to installed copies.
    static let publicKeyBase64 = "dIAphxraAJ3HXF+pYjYAIQTfLA6DxxU1m7OLMoSk4g0="

    /// Verifies the signature over the manifest's exact bytes, then decodes it. Signature first:
    /// unsigned bytes are never parsed.
    static func manifest(
        from data: Data,
        signatureBase64: String,
        publicKeyBase64: String = publicKeyBase64
    ) throws -> UpdateManifest {
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signature = Data(base64Encoded: signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              key.isValidSignature(signature, for: data)
        else { throw UpdateError.badSignature }

        guard let manifest = try? JSONDecoder().decode(UpdateManifest.self, from: data) else {
            throw UpdateError.malformedManifest
        }
        return manifest
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

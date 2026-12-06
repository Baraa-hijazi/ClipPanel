//
//  UpdateTests.swift
//  ClipPanelTests
//
//  The updater's trust chain, tested with a throwaway signing key and fakes. Nothing here touches
//  the network or the real app bundle.
//

import CryptoKit
import Foundation
import Testing

@testable import ClipPanel

// MARK: - Fakes

final class FakeUpdateFetcher: UpdateFetching {
    var manifestResult: Result<(manifest: Data, signature: String), UpdateError> = .failure(.nothingPublished)
    /// The bytes served as the release zip.
    var assetData = Data()
    private(set) var manifestFetches = 0
    private(set) var assetFetches: [String] = []

    func fetchManifest() async throws -> (manifest: Data, signature: String) {
        manifestFetches += 1
        return try manifestResult.get()
    }

    func fetchAsset(tag: String, name: String, into directory: URL) async throws -> URL {
        assetFetches.append("\(tag)/\(name)")
        let url = directory.appendingPathComponent(name)
        try assetData.write(to: url)
        return url
    }
}

final class FakeUpdateInstaller: UpdateInstalling {
    var installError: UpdateError?
    private(set) var installs: [String] = []
    private(set) var relaunches = 0

    func makeStagingDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipPanelUpdateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func install(zip: URL, manifest: UpdateManifest, staging: URL) async throws {
        if let installError { throw installError }
        installs.append(manifest.version)
    }

    func relaunch() { relaunches += 1 }
}

// MARK: - Helpers

@MainActor
private struct Signer {
    let key = Curve25519.Signing.PrivateKey()
    var publicKeyBase64: String { key.publicKey.rawRepresentation.base64EncodedString() }

    func manifestJSON(
        version: String,
        sha256: String = String(repeating: "a", count: 64),
        bundleIdentifier: String = "com.baraahijazi.ClipPanel",
        tag: String? = nil,
        asset: String? = nil
    ) -> Data {
        let manifest = UpdateManifest(
            version: version,
            tag: tag ?? "v\(version)",
            asset: asset ?? "ClipPanel-\(version)-unsigned.zip",
            sha256: sha256,
            bundleIdentifier: bundleIdentifier
        )
        return try! JSONEncoder().encode(manifest)
    }

    func sign(_ data: Data) -> String {
        try! key.signature(for: data).base64EncodedString()
    }
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Versions

@Suite("Update versions")
struct SemanticVersionTests {
    @Test("Versions parse and compare numerically, not as text")
    func comparesNumerically() throws {
        let older = try #require(SemanticVersion("0.2.9"))
        let newer = try #require(SemanticVersion("0.2.10"))
        #expect(older < newer)
        #expect(try #require(SemanticVersion("1")) == (try #require(SemanticVersion("1.0.0"))))
        #expect(try #require(SemanticVersion("0.3")) > (try #require(SemanticVersion("0.2.99"))))
    }

    @Test("Anything that is not plain dotted digits is rejected", arguments: [
        "", "v0.2.3", "0.2.3-beta", "1.2.3.4", "1..2", "abc", "1.x", " 1.2", "1.2 ", "-1.0", "٣.٢",
    ])
    func rejectsJunk(text: String) {
        #expect(SemanticVersion(text) == nil)
    }
}

// MARK: - Signature and manifest

@Suite("Update signature and manifest")
@MainActor
struct UpdateVerifierTests {
    private let signer = Signer()

    @Test("The key embedded in the app is a well-formed Ed25519 public key")
    func embeddedKeyIsValid() throws {
        let raw = try #require(Data(base64Encoded: UpdateVerifier.publicKeyBase64))
        #expect(raw.count == 32)
        #expect((try? Curve25519.Signing.PublicKey(rawRepresentation: raw)) != nil)
    }

    @Test("A manifest signed by the developer key is accepted")
    func acceptsValidSignature() throws {
        let data = signer.manifestJSON(version: "0.3.0")
        let manifest = try UpdateVerifier.manifest(
            from: data, signatureBase64: signer.sign(data), publicKeyBase64: signer.publicKeyBase64)
        #expect(manifest.version == "0.3.0")
    }

    @Test("Changing a single byte after signing is rejected")
    func rejectsTampering() {
        let data = signer.manifestJSON(version: "0.3.0")
        let signature = signer.sign(data)
        var tampered = data
        tampered[tampered.count / 2] ^= 0x01

        #expect(throws: UpdateError.badSignature) {
            try UpdateVerifier.manifest(from: tampered, signatureBase64: signature, publicKeyBase64: signer.publicKeyBase64)
        }
    }

    @Test("A manifest signed by anyone else is rejected, including against the real embedded key")
    func rejectsOtherSigners() {
        let impostor = Signer()
        let data = impostor.manifestJSON(version: "9.9.9")

        #expect(throws: UpdateError.badSignature) {
            try UpdateVerifier.manifest(from: data, signatureBase64: impostor.sign(data), publicKeyBase64: signer.publicKeyBase64)
        }
        #expect(throws: UpdateError.badSignature) {
            try UpdateVerifier.manifest(from: data, signatureBase64: impostor.sign(data))
        }
    }

    @Test("A missing or garbage signature is rejected", arguments: ["", "not base64 !!", "AAAA"])
    func rejectsGarbageSignature(signature: String) {
        let data = signer.manifestJSON(version: "0.3.0")
        #expect(throws: UpdateError.badSignature) {
            try UpdateVerifier.manifest(from: data, signatureBase64: signature, publicKeyBase64: signer.publicKeyBase64)
        }
    }

    @Test("Correctly signed nonsense is reported as unreadable, not trusted")
    func signedNonsenseIsMalformed() {
        let data = Data("this is signed but is not a manifest".utf8)
        #expect(throws: UpdateError.malformedManifest) {
            try UpdateVerifier.manifest(from: data, signatureBase64: signer.sign(data), publicKeyBase64: signer.publicKeyBase64)
        }
    }

    @Test("A manifest must be internally consistent and for this app")
    func validation() throws {
        func manifest(_ data: Data) throws -> UpdateManifest {
            try JSONDecoder().decode(UpdateManifest.self, from: data)
        }
        let id = "com.baraahijazi.ClipPanel"

        try manifest(signer.manifestJSON(version: "0.3.0")).validate(forBundleIdentifier: id)
        try manifest(signer.manifestJSON(version: "0.3.0", asset: "ClipPanel-0.3.0.zip")).validate(forBundleIdentifier: id)

        #expect(throws: UpdateError.malformedManifest) {
            try manifest(signer.manifestJSON(version: "0.3.0", tag: "v9.9.9")).validate(forBundleIdentifier: id)
        }
        #expect(throws: UpdateError.malformedManifest) {
            try manifest(signer.manifestJSON(version: "0.3.0", asset: "../../evil.zip")).validate(forBundleIdentifier: id)
        }
        #expect(throws: UpdateError.malformedManifest) {
            try manifest(signer.manifestJSON(version: "0.3.0", sha256: "abc")).validate(forBundleIdentifier: id)
        }
        #expect(throws: UpdateError.malformedManifest) {
            try manifest(signer.manifestJSON(version: "not-a-version")).validate(forBundleIdentifier: id)
        }
        #expect(throws: UpdateError.wrongApp) {
            try manifest(signer.manifestJSON(version: "0.3.0", bundleIdentifier: "com.example.other")).validate(forBundleIdentifier: id)
        }
    }

    @Test("File hashing matches a known SHA-256")
    func fileHash() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ClipPanelHash-\(UUID().uuidString)")
        try Data("abc".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(try UpdateVerifier.sha256Hex(of: url)
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}

// MARK: - The flow

@Suite("Update flow")
@MainActor
struct UpdateControllerTests {
    private let signer = Signer()

    private func makeController(
        current: String = "0.2.2",
        fetcher: FakeUpdateFetcher,
        installer: FakeUpdateInstaller
    ) -> UpdateController {
        UpdateController(
            fetcher: fetcher,
            installer: installer,
            currentVersion: current,
            bundleIdentifier: "com.baraahijazi.ClipPanel",
            publicKeyBase64: signer.publicKeyBase64
        )
    }

    private func publish(_ version: String, zip: Data = Data("zip bytes".utf8), to fetcher: FakeUpdateFetcher) {
        let data = signer.manifestJSON(version: version, sha256: sha256Hex(zip))
        fetcher.manifestResult = .success((data, signer.sign(data)))
        fetcher.assetData = zip
    }

    @Test("A newer signed release is offered")
    func newerIsAvailable() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        publish("0.3.0", to: fetcher)
        let controller = makeController(fetcher: fetcher, installer: installer)

        await controller.check()

        guard case .available(let manifest) = controller.state else {
            Issue.record("expected available, got \(controller.state)")
            return
        }
        #expect(manifest.version == "0.3.0")
        // Checking never downloads the app or installs anything.
        #expect(fetcher.assetFetches.isEmpty)
        #expect(installer.installs.isEmpty)
    }

    @Test("The same version means up to date")
    func sameIsUpToDate() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        publish("0.2.2", to: fetcher)
        let controller = makeController(fetcher: fetcher, installer: installer)

        await controller.check()
        #expect(controller.state == .upToDate)
    }

    @Test("A validly signed OLDER release is never offered: no downgrades")
    func olderIsNeverOffered() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        publish("0.1.0", to: fetcher)
        let controller = makeController(fetcher: fetcher, installer: installer)

        await controller.check()
        #expect(controller.state == .upToDate)

        await controller.installAvailable()
        #expect(installer.installs.isEmpty)
        #expect(fetcher.assetFetches.isEmpty)
    }

    @Test("An update signed by someone else is refused and nothing is downloaded")
    func impostorIsRefused() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        let impostor = Signer()
        let data = impostor.manifestJSON(version: "9.9.9")
        fetcher.manifestResult = .success((data, impostor.sign(data)))
        let controller = makeController(fetcher: fetcher, installer: installer)

        await controller.check()
        #expect(controller.state == .failed(.badSignature))

        await controller.installAvailable()
        #expect(fetcher.assetFetches.isEmpty)
        #expect(installer.installs.isEmpty)
    }

    @Test("An update for a different app is refused")
    func wrongAppIsRefused() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        let data = signer.manifestJSON(version: "0.3.0", bundleIdentifier: "com.example.other")
        fetcher.manifestResult = .success((data, signer.sign(data)))
        let controller = makeController(fetcher: fetcher, installer: installer)

        await controller.check()
        #expect(controller.state == .failed(.wrongApp))
    }

    @Test("A release with no update information reports that plainly")
    func nothingPublished() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        let controller = makeController(fetcher: fetcher, installer: installer)

        await controller.check()
        #expect(controller.state == .failed(.nothingPublished))
    }

    @Test("Installing downloads the named asset, installs it, and relaunches")
    func installHappyPath() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        publish("0.3.0", to: fetcher)
        let controller = makeController(fetcher: fetcher, installer: installer)
        await controller.check()

        await controller.installAvailable()

        #expect(fetcher.assetFetches == ["v0.3.0/ClipPanel-0.3.0-unsigned.zip"])
        #expect(installer.installs == ["0.3.0"])
        #expect(installer.relaunches == 1)
        #expect(controller.state == .installed(version: "0.3.0"))
    }

    @Test("A download that does not match the signed hash is never installed")
    func hashMismatchIsRefused() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        publish("0.3.0", to: fetcher)
        // The manifest was signed for other bytes; this is what a swapped or corrupted zip looks like.
        fetcher.assetData = Data("something else entirely".utf8)
        let controller = makeController(fetcher: fetcher, installer: installer)
        await controller.check()

        await controller.installAvailable()

        #expect(controller.state == .failed(.hashMismatch))
        #expect(installer.installs.isEmpty)
        #expect(installer.relaunches == 0)
    }

    @Test("If installing fails, the app is not relaunched")
    func installFailureDoesNotRelaunch() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        installer.installError = .badPackage("its version is not 0.3.0")
        publish("0.3.0", to: fetcher)
        let controller = makeController(fetcher: fetcher, installer: installer)
        await controller.check()

        await controller.installAvailable()

        #expect(controller.state == .failed(.badPackage("its version is not 0.3.0")))
        #expect(installer.relaunches == 0)
    }

    @Test("Install does nothing unless a check found an update")
    func installNeedsACheck() async {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        let controller = makeController(fetcher: fetcher, installer: installer)

        await controller.installAvailable()

        #expect(controller.state == .idle)
        #expect(fetcher.manifestFetches == 0)
        #expect(fetcher.assetFetches.isEmpty)
    }

    @Test("Nothing is fetched until a check is asked for")
    func noNetworkWithoutACheck() {
        let fetcher = FakeUpdateFetcher(), installer = FakeUpdateInstaller()
        _ = makeController(fetcher: fetcher, installer: installer)
        #expect(fetcher.manifestFetches == 0)
    }
}

// MARK: - Reading curl's failures

@Suite("Update fetch failures")
struct UpdateFetchFailureTests {
    @Test("A 404 means nothing is published, whichever exit status curl uses for it", arguments: [22, 56])
    func notFoundIsNothingPublished(status: Int32) {
        let result = ProcessRunner.Result(
            status: status, errorOutput: "curl: (\(status)) The requested URL returned error: 404\n")
        #expect(ScriptUpdateFetcher.manifestFailure(for: result) == .nothingPublished)
    }

    @Test("Being offline is a network problem, with curl's own words and no jargon prefix")
    func offlineIsNetwork() {
        let result = ProcessRunner.Result(status: 6, errorOutput: "curl: (6) Could not resolve host: github.com\n")
        #expect(ScriptUpdateFetcher.manifestFailure(for: result) == .network("Could not resolve host: github.com"))
    }

    @Test("A server error is a network problem, not 'nothing published'")
    func serverErrorIsNetwork() {
        let result = ProcessRunner.Result(status: 56, errorOutput: "curl: (56) The requested URL returned error: 503\n")
        #expect(ScriptUpdateFetcher.manifestFailure(for: result) == .network("The requested URL returned error: 503"))
    }
}

// MARK: - The package on disk

@Suite("Update package")
@MainActor
struct UpdatePackageTests {
    /// Builds a minimal fake app bundle and zips it the way a release is zipped.
    private func makeZippedApp(version: String, bundleIdentifier: String = "com.baraahijazi.ClipPanel") async throws -> (zip: URL, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipPanelPackage-\(UUID().uuidString)", isDirectory: true)
        let app = root.appendingPathComponent("source/ClipPanel.app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)

        let info: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleShortVersionString": version,
            "CFBundleExecutable": "ClipPanel",
        ]
        try (info as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let executable = macOS.appendingPathComponent("ClipPanel")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let zip = root.appendingPathComponent("ClipPanel-\(version)-unsigned.zip")
        let result = try await ProcessRunner.run("/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", app.path, zip.path])
        #expect(result.status == 0)
        return (zip, root)
    }

    private func manifest(version: String) -> UpdateManifest {
        UpdateManifest(
            version: version, tag: "v\(version)", asset: "ClipPanel-\(version)-unsigned.zip",
            sha256: String(repeating: "a", count: 64), bundleIdentifier: "com.baraahijazi.ClipPanel")
    }

    @Test("A real zip unpacks, validates, and replaces an installed bundle")
    func roundTrip() async throws {
        let (zip, root) = try await makeZippedApp(version: "0.3.0")
        defer { try? FileManager.default.removeItem(at: root) }

        // The "installed" copy being replaced, at the older version.
        let installedDirectory = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = installedDirectory.appendingPathComponent("ClipPanel.app", isDirectory: true)
        try FileManager.default.createDirectory(at: installed.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try (["CFBundleShortVersionString": "0.2.2"] as NSDictionary).write(to: installed.appendingPathComponent("Contents/Info.plist"))

        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let unpacked = try await UpdatePackage.unpack(zip: zip, into: staging)
        try UpdatePackage.validate(appAt: unpacked, against: manifest(version: "0.3.0"))
        try UpdatePackage.replaceBundle(at: installed, with: unpacked)

        let info = NSDictionary(contentsOf: installed.appendingPathComponent("Contents/Info.plist"))
        #expect(info?["CFBundleShortVersionString"] as? String == "0.3.0")
        #expect(FileManager.default.isExecutableFile(atPath: installed.appendingPathComponent("Contents/MacOS/ClipPanel").path))
    }

    @Test("A package whose version differs from the manifest is refused")
    func wrongVersionRefused() async throws {
        let (zip, root) = try await makeZippedApp(version: "0.2.9")
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let unpacked = try await UpdatePackage.unpack(zip: zip, into: staging)
        #expect(throws: UpdateError.badPackage("its version is not 0.3.0")) {
            try UpdatePackage.validate(appAt: unpacked, against: manifest(version: "0.3.0"))
        }
    }

    @Test("A package that is a different app is refused")
    func differentAppRefused() async throws {
        let (zip, root) = try await makeZippedApp(version: "0.3.0", bundleIdentifier: "com.example.other")
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let unpacked = try await UpdatePackage.unpack(zip: zip, into: staging)
        #expect(throws: UpdateError.badPackage("it is a different app")) {
            try UpdatePackage.validate(appAt: unpacked, against: manifest(version: "0.3.0"))
        }
    }

    @Test("Something that is not a zip is refused")
    func notAZipRefused() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipPanelPackage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bogus = root.appendingPathComponent("bogus.zip")
        try Data("not a zip".utf8).write(to: bogus)

        await #expect(throws: UpdateError.self) {
            _ = try await UpdatePackage.unpack(zip: bogus, into: root)
        }
    }
}

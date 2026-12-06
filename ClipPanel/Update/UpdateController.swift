//
//  UpdateController.swift
//  ClipPanel
//
//  The update flow, and the order that makes it safe:
//
//    1. fetch the manifest and its signature        (untrusted bytes)
//    2. verify the signature against the embedded developer key
//    3. only then read the manifest, and require a NEWER version (no downgrades, no replays)
//    4. fetch the zip the manifest names             (untrusted bytes)
//    5. require its SHA-256 to equal the signed one
//    6. unpack, check it is this app at that version, swap, relaunch
//
//  Nothing here runs unless the user clicks Check for Updates. There is no timer and no launch check.
//

import Foundation
import Observation
import OSLog

@Observable
final class UpdateController {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateManifest)
        case installing(version: String)
        case installed(version: String)
        case failed(UpdateError)
    }

    private(set) var state: State = .idle

    var isBusy: Bool {
        switch state {
        case .checking, .installing: true
        default: false
        }
    }

    let currentVersion: String

    @ObservationIgnored private let fetcher: any UpdateFetching
    @ObservationIgnored private let installer: any UpdateInstalling
    @ObservationIgnored private let bundleIdentifier: String
    @ObservationIgnored private let publicKeyBase64: String

    init(
        fetcher: any UpdateFetching,
        installer: any UpdateInstalling,
        currentVersion: String,
        bundleIdentifier: String,
        publicKeyBase64: String = UpdateVerifier.publicKeyBase64
    ) {
        self.fetcher = fetcher
        self.installer = installer
        self.currentVersion = currentVersion
        self.bundleIdentifier = bundleIdentifier
        self.publicKeyBase64 = publicKeyBase64
    }

    func check() async {
        guard !isBusy else { return }
        state = .checking
        do {
            let fetched = try await fetcher.fetchManifest()
            let manifest = try UpdateVerifier.manifest(
                from: fetched.manifest,
                signatureBase64: fetched.signature,
                publicKeyBase64: publicKeyBase64
            )
            try manifest.validate(forBundleIdentifier: bundleIdentifier)

            guard let offered = SemanticVersion(manifest.version),
                  let current = SemanticVersion(currentVersion)
            else { throw UpdateError.malformedManifest }

            // Strictly newer. A validly signed OLD release must never be installable, or an attacker
            // could push users back onto a version with a known flaw.
            state = offered > current ? .available(manifest) : .upToDate
        } catch {
            fail(error)
        }
    }

    /// Downloads, verifies, and installs the update found by `check()`, then relaunches.
    func installAvailable(relaunch: Bool = true) async {
        guard case .available(let manifest) = state else { return }
        state = .installing(version: manifest.version)
        do {
            let staging = try installer.makeStagingDirectory()
            let zip = try await fetcher.fetchAsset(tag: manifest.tag, name: manifest.asset, into: staging)

            guard try UpdateVerifier.sha256Hex(of: zip) == manifest.sha256.lowercased() else {
                try? FileManager.default.removeItem(at: staging)
                throw UpdateError.hashMismatch
            }

            try await installer.install(zip: zip, manifest: manifest, staging: staging)
            state = .installed(version: manifest.version)
            if relaunch { installer.relaunch() }
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        let updateError = error as? UpdateError ?? .network("Something went wrong. Try again.")
        Log.app.error("Update failed: \(String(describing: updateError), privacy: .public)")
        state = .failed(updateError)
    }
}

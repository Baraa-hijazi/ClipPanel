//
//  UpdateInstaller.swift
//  ClipPanel
//
//  Unpacks a verified download, checks it really is the promised version of this app, swaps it in
//  for the running copy, and relaunches. No networking here.
//

import AppKit
import OSLog

@MainActor
protocol UpdateInstalling: AnyObject {
    /// A scratch folder on the same volume as the app, so the final swap is a rename, not a copy.
    func makeStagingDirectory() throws -> URL
    func install(zip: URL, manifest: UpdateManifest, staging: URL) async throws
    func relaunch()
}

nonisolated enum UpdatePackage {
    static let appName = "ClipPanel.app"

    /// Unpacks with ditto, the tool that made the zip, so permissions and signatures survive.
    static func unpack(zip: URL, into directory: URL) async throws -> URL {
        let result: ProcessRunner.Result
        do {
            result = try await ProcessRunner.run("/usr/bin/ditto", arguments: ["-x", "-k", zip.path, directory.path])
        } catch {
            throw UpdateError.badPackage("it could not be unpacked")
        }
        guard result.status == 0 else { throw UpdateError.badPackage("it could not be unpacked") }

        let app = directory.appendingPathComponent(appName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: app.path) else {
            throw UpdateError.badPackage("there is no \(appName) inside")
        }
        return app
    }

    /// The download already matched the signed hash. This is the last check before it replaces the
    /// running app: it must be this app, at exactly the version the manifest promised.
    static func validate(appAt app: URL, against manifest: UpdateManifest) throws {
        let infoURL = app.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: infoURL) as? [String: Any] else {
            throw UpdateError.badPackage("its Info.plist is unreadable")
        }
        guard info["CFBundleIdentifier"] as? String == manifest.bundleIdentifier else {
            throw UpdateError.badPackage("it is a different app")
        }
        guard info["CFBundleShortVersionString"] as? String == manifest.version else {
            throw UpdateError.badPackage("its version is not \(manifest.version)")
        }
        let executableName = info["CFBundleExecutable"] as? String ?? ""
        let executable = app.appendingPathComponent("Contents/MacOS/\(executableName)")
        guard !executableName.isEmpty, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw UpdateError.badPackage("it has no runnable program inside")
        }
    }

    /// Atomic on one volume: the old bundle is replaced in a single step, never left half copied.
    static func replaceBundle(at current: URL, with replacement: URL) throws {
        do {
            _ = try FileManager.default.replaceItemAt(current, withItemAt: replacement)
        } catch {
            throw UpdateError.cannotInstallHere
        }
    }
}

final class BundleUpdateInstaller: UpdateInstalling {
    private let bundleURL: URL

    init(bundleURL: URL = Bundle.main.bundleURL) {
        self.bundleURL = bundleURL
    }

    func makeStagingDirectory() throws -> URL {
        // A copy macOS is running from a randomised read-only path (a freshly downloaded app that
        // was never moved) cannot be replaced in place.
        guard !bundleURL.path.contains("/AppTranslocation/"),
              FileManager.default.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path)
        else { throw UpdateError.cannotInstallHere }

        do {
            return try FileManager.default.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: bundleURL,
                create: true
            )
        } catch {
            throw UpdateError.cannotInstallHere
        }
    }

    func install(zip: URL, manifest: UpdateManifest, staging: URL) async throws {
        let unpacked = try await UpdatePackage.unpack(zip: zip, into: staging)
        try UpdatePackage.validate(appAt: unpacked, against: manifest)
        try UpdatePackage.replaceBundle(at: bundleURL, with: unpacked)
        try? FileManager.default.removeItem(at: staging)
        Log.app.info("Installed update \(manifest.version, privacy: .public)")
    }

    /// Starts a tiny watcher that reopens the app once this process has exited, then quits.
    func relaunch() {
        let watcher = Process()
        watcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        watcher.arguments = [
            "-c",
            "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"",
            bundleURL.path,
            String(ProcessInfo.processInfo.processIdentifier),
        ]
        try? watcher.run()
        NSApp.terminate(nil)
    }
}

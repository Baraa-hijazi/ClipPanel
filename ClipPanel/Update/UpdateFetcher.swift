//
//  UpdateFetcher.swift
//  ClipPanel
//
//  Fetching is the one part of updating that needs the network, and none of that code is in this
//  binary: it runs the bundled `update-fetch.sh`, which uses macOS's own curl. The app decides what
//  to fetch and whether to believe it; the script only moves bytes from GitHub to a folder.
//

import Foundation

@MainActor
protocol UpdateFetching: AnyObject {
    /// The latest release's manifest and its signature, exactly as published. Not yet trusted.
    func fetchManifest() async throws -> (manifest: Data, signature: String)
    /// Downloads one release asset into `directory` and returns where it landed. Not yet trusted.
    func fetchAsset(tag: String, name: String, into directory: URL) async throws -> URL
}

nonisolated enum ProcessRunner {
    struct Result: Sendable {
        let status: Int32
        let errorOutput: String
    }

    /// Runs a tool to completion without blocking the caller, with a minimal environment.
    static func run(_ executable: String, arguments: [String]) async throws -> Result {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = ["PATH": "/usr/bin:/bin"]
            process.standardOutput = FileHandle.nullDevice
            let errorPipe = Pipe()
            process.standardError = errorPipe
            process.terminationHandler = { finished in
                let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: Result(
                    status: finished.terminationStatus,
                    errorOutput: String(decoding: data, as: UTF8.self)
                ))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

final class ScriptUpdateFetcher: UpdateFetching {
    private let scriptURL: URL?

    init(scriptURL: URL? = Bundle.main.url(forResource: "update-fetch", withExtension: "sh")) {
        self.scriptURL = scriptURL
    }

    func fetchManifest() async throws -> (manifest: Data, signature: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipPanelUpdateCheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await runScript(["manifest", directory.path])
        guard result.status == 0 else {
            throw Self.manifestFailure(for: result)
        }

        guard let manifest = FileManager.default.contents(atPath: directory.appendingPathComponent("update.json").path),
              let signature = try? String(contentsOf: directory.appendingPathComponent("update.json.sig"), encoding: .utf8)
        else { throw UpdateError.malformedManifest }
        return (manifest, signature)
    }

    func fetchAsset(tag: String, name: String, into directory: URL) async throws -> URL {
        let result = try await runScript(["asset", tag, name, directory.path])
        guard result.status == 0 else {
            throw UpdateError.network(Self.summary(of: result))
        }
        return directory.appendingPathComponent(name)
    }

    private func runScript(_ arguments: [String]) async throws -> ProcessRunner.Result {
        guard let scriptURL else {
            throw UpdateError.network("The updater is missing from this copy of the app.")
        }
        do {
            return try await ProcessRunner.run("/bin/sh", arguments: [scriptURL.path] + arguments)
        } catch {
            throw UpdateError.network("The updater could not be started.")
        }
    }

    /// A release from before the updater existed has no manifest attached, which is a 404 and not a
    /// network problem. Detected from curl's message, not its exit status: the documented status for
    /// an HTTP error is 22, but the curl shipping with macOS 27 was measured returning 56 for a 404.
    nonisolated static func manifestFailure(for result: ProcessRunner.Result) -> UpdateError {
        result.errorOutput.contains("returned error: 404")
            ? .nothingPublished
            : .network(summary(of: result))
    }

    /// One short line for the user: curl's own message, without the "curl: (6)" prefix.
    nonisolated private static func summary(of result: ProcessRunner.Result) -> String {
        let line = result.errorOutput
            .split(whereSeparator: \.isNewline)
            .last
            .map(String.init) ?? ""
        let cleaned = line.replacingOccurrences(of: #"^curl: \(\d+\) "#, with: "", options: .regularExpression)
        return cleaned.isEmpty ? "Check your internet connection and try again." : cleaned
    }
}

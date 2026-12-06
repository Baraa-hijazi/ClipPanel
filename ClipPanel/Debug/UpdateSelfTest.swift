//
//  UpdateSelfTest.swift
//  ClipPanel
//
//  Debug-only, compiled out of Release. Drives the real update path headlessly, against the real
//  GitHub releases, so the whole chain (fetch script, signature, hash, unpack, swap) can be checked
//  from a terminal on a scratch copy of the app:
//
//      CLIPPANEL_UPDATE_SELFTEST=check   ./ClipPanel.app/Contents/MacOS/ClipPanel
//      CLIPPANEL_UPDATE_SELFTEST=install ./ClipPanel.app/Contents/MacOS/ClipPanel
//
//  `install` replaces the bundle it was launched from and does not relaunch. Never point it at an
//  installed copy you care about.
//

#if DEBUG

import Foundation

enum UpdateSelfTest {
    static func runIfRequested(updates: UpdateController) {
        guard let mode = ProcessInfo.processInfo.environment["CLIPPANEL_UPDATE_SELFTEST"] else { return }

        Task { @MainActor in
            print("update self test: running as version \(updates.currentVersion)")
            await updates.check()
            print("after check: \(describe(updates.state))")

            if mode == "install", case .available = updates.state {
                await updates.installAvailable(relaunch: false)
                print("after install: \(describe(updates.state))")
            }

            switch updates.state {
            case .failed: exit(EXIT_FAILURE)
            default: exit(EXIT_SUCCESS)
            }
        }
    }

    private static func describe(_ state: UpdateController.State) -> String {
        switch state {
        case .idle: "idle"
        case .checking: "checking"
        case .upToDate: "up to date"
        case .available(let manifest): "available \(manifest.version) (\(manifest.asset))"
        case .installing(let version): "installing \(version)"
        case .installed(let version): "installed \(version)"
        case .failed(let error): "FAILED: \(error.userMessage)"
        }
    }
}

#endif

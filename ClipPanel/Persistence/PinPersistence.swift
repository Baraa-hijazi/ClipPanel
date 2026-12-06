//
//  PinPersistence.swift
//  ClipPanel
//
//  Decides when the keychain is touched at all (PLAN.md Item 8). The rule: never on the app's own
//  initiative unless saved pins actually depend on it, and never with a password dialog the user did
//  not ask for.
//
//  - No pins file: the keychain is not consulted at launch. On the first pin the old key, which by
//    definition protects nothing, is replaced with a fresh one. No dialog at any point.
//  - Pins file, key readable silently: pins load as before. No dialog.
//  - Pins file, key not readable silently (after an update of an unsigned build): pins are LOCKED.
//    No dialog at launch. The user chooses Unlock (the real keychain dialog, at a moment they picked)
//    or Start Fresh. While locked the file is never overwritten, so the old pins stay recoverable.
//

import CryptoKit
import Foundation
import Observation
import OSLog

/// The keychain operations persistence needs, injectable so the state machine is testable without
/// touching the real keychain.
@MainActor
protocol PinKeyProviding: AnyObject {
    /// Nil when the key is missing or reading it would need user interaction. Never raises a dialog.
    func loadWithoutPrompting() -> SymmetricKey?
    /// May raise the keychain password dialog. Nil when missing or denied.
    func loadAllowingPrompt() -> SymmetricKey?
    /// Discards any existing key and creates a fresh one. Never raises a dialog.
    func replace() throws -> SymmetricKey
}

final class SystemPinKeys: PinKeyProviding {
    func loadWithoutPrompting() -> SymmetricKey? { KeychainKey.loadWithoutPrompting() }
    func loadAllowingPrompt() -> SymmetricKey? { (try? KeychainKey.load()) ?? nil }
    func replace() throws -> SymmetricKey { try KeychainKey.replace() }
}

@Observable
final class PinPersistence {
    enum State: Equatable {
        /// Not started (the self test and the unit test host run this way).
        case disabled
        /// No pins saved yet; the keychain has not been touched and will not be until a pin exists.
        case waitingForFirstPin
        /// Pins are loaded and every pin change is saved.
        case active
        /// Saved pins exist but their key needs the user's approval. Nothing is written.
        case locked
        /// The file location or the keychain failed outright. Pins live in memory only.
        case unavailable
    }

    private(set) var state: State = .disabled

    @ObservationIgnored private let keys: any PinKeyProviding
    @ObservationIgnored private let resolveFileURL: () throws -> URL
    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var pinStore: PinStore?

    init(
        keys: any PinKeyProviding,
        fileURL: @escaping () throws -> URL,
        fileManager: FileManager = .default
    ) {
        self.keys = keys
        self.resolveFileURL = fileURL
        self.fileManager = fileManager
    }

    /// Call once at launch. Returns the pinned entries to restore, empty unless state is `.active`.
    func start() -> [ClipItem] {
        let url: URL
        do {
            url = try resolveFileURL()
        } catch {
            state = .unavailable
            Log.pins.error("No location for pinned entries: \(String(describing: error), privacy: .public)")
            return []
        }
        fileURL = url

        guard fileManager.fileExists(atPath: url.path) else {
            // Deliberately no keychain call here: with nothing saved there is nothing to unlock.
            state = .waitingForFirstPin
            return []
        }

        guard let key = keys.loadWithoutPrompting() else {
            state = .locked
            Log.pins.info("Saved pins need keychain approval; staying locked until the user unlocks")
            return []
        }

        let store = PinStore(fileURL: url, key: key, fileManager: fileManager)
        pinStore = store
        state = .active
        return store.load()
    }

    /// Call whenever the set of pinned entries changes.
    func pinnedItemsChanged(_ pinned: [ClipItem]) {
        switch state {
        case .active:
            pinStore?.save(pinned)

        case .waitingForFirstPin:
            guard !pinned.isEmpty, let fileURL else { return }
            do {
                // Safe to discard the old key: there is no pins file, so nothing depends on it.
                let key = try keys.replace()
                let store = PinStore(fileURL: fileURL, key: key, fileManager: fileManager)
                store.save(pinned)
                pinStore = store
                state = .active
            } catch {
                state = .unavailable
                Log.pins.error("Could not create a key for pinned entries: \(String(describing: error), privacy: .public)")
            }

        case .locked, .unavailable, .disabled:
            // Locked in particular: writing now would replace pins the user may still unlock.
            break
        }
    }

    /// Asks macOS for the key, which may raise the keychain dialog. Returns the saved pins on
    /// success, nil if still locked (denied, dismissed, or the key no longer exists).
    func unlock() -> [ClipItem]? {
        guard state == .locked, let fileURL else { return nil }
        guard let key = keys.loadAllowingPrompt() else { return nil }

        let store = PinStore(fileURL: fileURL, key: key, fileManager: fileManager)
        pinStore = store
        state = .active
        return store.load()
    }

    /// Gives up on the saved pins: deletes the file and returns to the no-pins state, where the next
    /// pin gets a fresh key. The caller is responsible for confirming with the user first.
    func startFresh() {
        guard state == .locked, let fileURL else { return }
        try? fileManager.removeItem(at: fileURL)
        pinStore = nil
        state = .waitingForFirstPin
        Log.pins.info("Discarded locked pins at the user's request")
    }
}

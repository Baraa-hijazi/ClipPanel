//
//  PinPersistenceTests.swift
//  ClipPanelTests
//
//  PLAN.md Item 8: the keychain is never touched unless saved pins depend on it, and never with a
//  dialog the user did not ask for. A fake key provider counts every keychain operation, so "no
//  keychain access" is asserted, not assumed. The real keychain is never touched here.
//

import CryptoKit
import Foundation
import Testing

@testable import ClipPanel

final class FakePinKeys: PinKeyProviding {
    /// What a silent read returns; nil models "missing, or reading would raise the dialog".
    var silentKey: SymmetricKey?
    /// What a prompting read returns; nil models the user denying the dialog.
    var promptKey: SymmetricKey?
    var replaceFails = false

    private(set) var silentReads = 0
    private(set) var promptReads = 0
    private(set) var replaces = 0
    private(set) var lastCreatedKey: SymmetricKey?

    var totalOperations: Int { silentReads + promptReads + replaces }

    func loadWithoutPrompting() -> SymmetricKey? {
        silentReads += 1
        return silentKey
    }

    func loadAllowingPrompt() -> SymmetricKey? {
        promptReads += 1
        return promptKey
    }

    func replace() throws -> SymmetricKey {
        replaces += 1
        if replaceFails { throw KeychainKey.Failure.keychainError(-1) }
        let key = SymmetricKey(size: .bits256)
        lastCreatedKey = key
        return key
    }
}

@Suite("Pin persistence and the keychain")
@MainActor
struct PinPersistenceTests {
    private let base = Date(timeIntervalSince1970: 1_000_000)

    private func makeFileURL() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipPanelPinPersistence-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("pins.enc")
    }

    private func pinned(_ text: String) -> ClipItem {
        textItem(text, at: base, pinned: true)
    }

    /// Writes a pins file the way an earlier launch would have, and returns its key.
    private func seedFile(at url: URL, with items: [ClipItem]) -> SymmetricKey {
        let key = SymmetricKey(size: .bits256)
        PinStore(fileURL: url, key: key).save(items)
        return key
    }

    // MARK: - No pins saved: the keychain is left alone

    @Test("With no pins file, launching performs no keychain operation at all")
    func noFileNoKeychain() {
        let keys = FakePinKeys()
        let persistence = PinPersistence(keys: keys, fileURL: { makeFileURL() })

        let restored = persistence.start()

        #expect(restored.isEmpty)
        #expect(persistence.state == .waitingForFirstPin)
        #expect(keys.totalOperations == 0)
    }

    @Test("Changes that leave nothing pinned still do not touch the keychain")
    func unpinnedChangesStayQuiet() {
        let keys = FakePinKeys()
        let url = makeFileURL()
        let persistence = PinPersistence(keys: keys, fileURL: { url })
        _ = persistence.start()

        persistence.pinnedItemsChanged([])

        #expect(keys.totalOperations == 0)
        #expect(FileManager.default.fileExists(atPath: url.path) == false)
    }

    @Test("The first pin replaces the stale key without reading it, and saves")
    func firstPinReplacesKey() throws {
        let keys = FakePinKeys()
        let url = makeFileURL()
        let persistence = PinPersistence(keys: keys, fileURL: { url })
        _ = persistence.start()

        persistence.pinnedItemsChanged([pinned("keep me")])

        #expect(persistence.state == .active)
        #expect(keys.replaces == 1)
        // Never read: a read is what raises the dialog for a key the build is not trusted for.
        #expect(keys.silentReads == 0)
        #expect(keys.promptReads == 0)

        let key = try #require(keys.lastCreatedKey)
        let saved = PinStore(fileURL: url, key: key).load()
        #expect(saved.map(\.preview) == [.text("keep me")])
    }

    @Test("If a fresh key cannot be created, pins fall back to memory only and say so")
    func replaceFailureIsReported() {
        let keys = FakePinKeys()
        keys.replaceFails = true
        let url = makeFileURL()
        let persistence = PinPersistence(keys: keys, fileURL: { url })
        _ = persistence.start()

        persistence.pinnedItemsChanged([pinned("keep me")])

        #expect(persistence.state == .unavailable)
        #expect(FileManager.default.fileExists(atPath: url.path) == false)
    }

    // MARK: - Pins saved, key readable

    @Test("With saved pins and a silently readable key, pins load with no dialog")
    func savedPinsLoadSilently() {
        let url = makeFileURL()
        let keys = FakePinKeys()
        keys.silentKey = seedFile(at: url, with: [pinned("from last time")])
        let persistence = PinPersistence(keys: keys, fileURL: { url })

        let restored = persistence.start()

        #expect(persistence.state == .active)
        #expect(restored.map(\.preview) == [.text("from last time")])
        #expect(keys.promptReads == 0)
        #expect(keys.replaces == 0)
    }

    // MARK: - Pins saved, key needs approval

    @Test("With saved pins and a key that would prompt, launch stays silent and locks")
    func lockedInsteadOfPrompting() {
        let url = makeFileURL()
        _ = seedFile(at: url, with: [pinned("from last time")])
        let keys = FakePinKeys()   // silent read returns nil
        let persistence = PinPersistence(keys: keys, fileURL: { url })

        let restored = persistence.start()

        #expect(persistence.state == .locked)
        #expect(restored.isEmpty)
        #expect(keys.silentReads == 1)
        #expect(keys.promptReads == 0, "the dialog must never be raised at launch")
    }

    @Test("While locked, pinning never overwrites the saved file")
    func lockedNeverOverwrites() throws {
        let url = makeFileURL()
        _ = seedFile(at: url, with: [pinned("irreplaceable")])
        let before = try Data(contentsOf: url)
        let keys = FakePinKeys()
        let persistence = PinPersistence(keys: keys, fileURL: { url })
        _ = persistence.start()

        persistence.pinnedItemsChanged([pinned("pinned while locked")])
        persistence.pinnedItemsChanged([])

        #expect(try Data(contentsOf: url) == before)
        #expect(keys.replaces == 0, "replacing the key would orphan the saved pins")
        #expect(persistence.state == .locked)
    }

    @Test("Unlock returns the saved pins when macOS releases the key")
    func unlockSucceeds() {
        let url = makeFileURL()
        let realKey = seedFile(at: url, with: [pinned("from last time")])
        let keys = FakePinKeys()
        let persistence = PinPersistence(keys: keys, fileURL: { url })
        _ = persistence.start()

        keys.promptKey = realKey
        let unlocked = persistence.unlock()

        #expect(unlocked?.map(\.preview) == [.text("from last time")])
        #expect(persistence.state == .active)
        #expect(keys.promptReads == 1)
    }

    @Test("A denied unlock leaves everything as it was")
    func unlockDenied() throws {
        let url = makeFileURL()
        _ = seedFile(at: url, with: [pinned("from last time")])
        let before = try Data(contentsOf: url)
        let keys = FakePinKeys()   // prompting read returns nil: the user clicked Deny
        let persistence = PinPersistence(keys: keys, fileURL: { url })
        _ = persistence.start()

        #expect(persistence.unlock() == nil)
        #expect(persistence.state == .locked)
        #expect(try Data(contentsOf: url) == before)
    }

    @Test("Start Fresh deletes the locked file, and the next pin gets a fresh key")
    func startFresh() throws {
        let url = makeFileURL()
        _ = seedFile(at: url, with: [pinned("abandoned")])
        let keys = FakePinKeys()
        let persistence = PinPersistence(keys: keys, fileURL: { url })
        _ = persistence.start()

        persistence.startFresh()
        #expect(persistence.state == .waitingForFirstPin)
        #expect(FileManager.default.fileExists(atPath: url.path) == false)

        persistence.pinnedItemsChanged([pinned("new beginning")])
        #expect(persistence.state == .active)
        let key = try #require(keys.lastCreatedKey)
        #expect(PinStore(fileURL: url, key: key).load().map(\.preview) == [.text("new beginning")])
    }

    @Test("Start Fresh does nothing unless pins are actually locked")
    func startFreshOnlyWhenLocked() {
        let url = makeFileURL()
        let keys = FakePinKeys()
        keys.silentKey = seedFile(at: url, with: [pinned("safe")])
        let persistence = PinPersistence(keys: keys, fileURL: { url })
        _ = persistence.start()

        persistence.startFresh()

        #expect(persistence.state == .active)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - Around the edges

    @Test("Before start, nothing is saved and the keychain is untouched")
    func disabledDoesNothing() {
        let keys = FakePinKeys()
        let url = makeFileURL()
        let persistence = PinPersistence(keys: keys, fileURL: { url })

        persistence.pinnedItemsChanged([pinned("ignored")])

        #expect(persistence.state == .disabled)
        #expect(keys.totalOperations == 0)
        #expect(FileManager.default.fileExists(atPath: url.path) == false)
    }

    @Test("Restoring pins skips content that is already pinned")
    func restoreDedupes() {
        let store = HistoryStore()
        store.record(pinned("same content"))

        store.restore(pinned: [pinned("same content"), pinned("different content")])

        #expect(store.pinnedCount == 2)
    }

    @Test("End to end through the coordinator: no pins file means no keychain use at launch")
    func coordinatorLaunchIsQuiet() {
        let keys = FakePinKeys()
        let url = makeFileURL()
        let coordinator = AppCoordinator(
            pasteboard: FakePasteboard(),
            keystrokes: FakeKeystrokeSender(),
            authenticator: FakeAuthenticator(),
            pinKeys: keys,
            pinsFileURL: { url }
        )

        #expect(coordinator.pinPersistence.start().isEmpty)
        #expect(coordinator.pinsPersist)
        #expect(coordinator.pinsLocked == false)
        #expect(keys.totalOperations == 0)
    }
}

//
//  KeychainKey.swift
//  ClipPanel
//
//  The AES key for the pinned-entry file, kept in the login keychain rather than in a file beside
//  the data it protects.
//
//  `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` is the important attribute: ThisDeviceOnly keeps
//  the key out of iCloud Keychain and out of any backup that would carry it to another machine, and
//  WhenUnlocked means a locked Mac cannot be made to hand it over. Consequence, by design: pinned
//  entries do not migrate between machines. That is the correct trade for a clipboard history.
//

import CryptoKit
import Foundation
import OSLog
import Security

nonisolated enum KeychainKey {
    private static let service = "com.baraahijazi.ClipPanel"
    private static let account = "pinned-entries-key"
    private static let keyByteCount = 32

    enum Failure: Error, Equatable {
        case keychainError(OSStatus)
        case unexpectedKeySize(Int)
    }

    /// Reads the key only if that needs no user interaction; nil when the key is missing or when
    /// reading it would raise the keychain password dialog.
    ///
    /// That dialog appears whenever the running build is not on the key's access list, which with
    /// ad-hoc signing is after every update. It must never appear at launch on the app's own
    /// initiative, least of all for a key that protects nothing (PLAN.md Item 8).
    ///
    /// Mechanism, measured rather than assumed: the login keychain ignores both per-query switches
    /// (`kSecUseAuthenticationUIFail` and an `LAContext` with `interactionNotAllowed`), and each
    /// raised the dialog in a probe. Only the older process-wide switch is honoured, so interaction
    /// is disabled for exactly the duration of this one read and then restored. Main actor only, so
    /// no other keychain call of ours can run inside that window.
    @MainActor
    static func loadWithoutPrompting() -> SymmetricKey? {
        let interaction: any LegacyKeychainInteraction = LegacyKeychainInteractionShim()
        let wasAllowed = interaction.isAllowed
        interaction.setAllowed(false)
        defer { interaction.setAllowed(wasAllowed) }
        return (try? load()) ?? nil
    }

    /// Discards any existing key and creates a fresh one owned by the running build. Neither step
    /// needs the keychain password (measured: deleting an item the app is not trusted for succeeds
    /// silently). Only correct when nothing is encrypted under the old key.
    @discardableResult
    static func replace() throws -> SymmetricKey {
        try delete()
        return try create()
    }

    /// Reads the key, letting macOS ask for the keychain password if it needs to.
    static func load() throws -> SymmetricKey? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)

        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { throw Failure.keychainError(status) }
            guard data.count == keyByteCount else { throw Failure.unexpectedKeySize(data.count) }
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            return nil
        default:
            throw Failure.keychainError(status)
        }
    }

    @discardableResult
    static func create() throws -> SymmetricKey {
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }

        var attributes = baseQuery
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure.keychainError(status) }

        Log.pins.info("Created a new pinned-entries key")
        return key
    }

    /// Used when the user asks to forget everything. Removing the key makes any surviving ciphertext
    /// permanently unreadable, which is the point.
    static func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure.keychainError(status)
        }
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// `SecKeychainSetUserInteractionAllowed` is deprecated, and is also the only thing the login
/// keychain honours for a silent read (see `loadWithoutPrompting`). Calling it through a protocol
/// keeps that one deliberate use from flooding the build with deprecation warnings.
private protocol LegacyKeychainInteraction {
    var isAllowed: Bool { get }
    func setAllowed(_ allowed: Bool)
}

private nonisolated struct LegacyKeychainInteractionShim: LegacyKeychainInteraction {
    @available(macOS, deprecated: 10.10)
    var isAllowed: Bool {
        var allowed: DarwinBoolean = true
        SecKeychainGetUserInteractionAllowed(&allowed)
        return allowed.boolValue
    }

    @available(macOS, deprecated: 10.10)
    func setAllowed(_ allowed: Bool) {
        SecKeychainSetUserInteractionAllowed(allowed)
    }
}

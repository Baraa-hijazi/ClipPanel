// Signs and verifies ClipPanel update manifests with Ed25519.
//
//   xcrun swift Scripts/update-signing.swift generate
//   xcrun swift Scripts/update-signing.swift public
//   xcrun swift Scripts/update-signing.swift sign <file>                 (prints the base64 signature)
//   xcrun swift Scripts/update-signing.swift verify <file> <sig-file> <public-key-base64>
//
// The private key lives at ~/.config/clippanel/update-signing.key, readable only by you, and never
// in this repository. Every installed copy of ClipPanel carries the matching PUBLIC key and refuses
// any update whose manifest this key did not sign. So: back the file up (lose it and existing
// installs can never auto-update again), and keep it private (with it, anyone who can publish a
// release on the repository can ship code to every user).

import CryptoKit
import Foundation

let keyURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/clippanel/update-signing.key")

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func loadPrivateKey() -> Curve25519.Signing.PrivateKey {
    guard let text = try? String(contentsOf: keyURL, encoding: .utf8),
          let raw = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    else { fail("No usable signing key at \(keyURL.path). Run: generate") }
    return key
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "generate":
    guard !FileManager.default.fileExists(atPath: keyURL.path) else {
        fail("A signing key already exists at \(keyURL.path). Refusing to overwrite it.")
    }
    let directory = keyURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let key = Curve25519.Signing.PrivateKey()
    FileManager.default.createFile(
        atPath: keyURL.path,
        contents: Data(key.rawRepresentation.base64EncodedString().utf8),
        attributes: [.posixPermissions: 0o600])
    print(key.publicKey.rawRepresentation.base64EncodedString())

case "public":
    print(loadPrivateKey().publicKey.rawRepresentation.base64EncodedString())

case "sign":
    guard arguments.count == 2, let data = FileManager.default.contents(atPath: arguments[1]) else {
        fail("usage: sign <file>")
    }
    print(try loadPrivateKey().signature(for: data).base64EncodedString())

case "verify":
    guard arguments.count == 4,
          let data = FileManager.default.contents(atPath: arguments[1]),
          let signatureText = try? String(contentsOfFile: arguments[2], encoding: .utf8),
          let signature = Data(base64Encoded: signatureText.trimmingCharacters(in: .whitespacesAndNewlines)),
          let publicRaw = Data(base64Encoded: arguments[3]),
          let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicRaw)
    else { fail("usage: verify <file> <sig-file> <public-key-base64>") }
    guard publicKey.isValidSignature(signature, for: data) else { fail("INVALID signature") }
    print("valid")

default:
    fail("usage: generate | public | sign <file> | verify <file> <sig-file> <public-key-base64>")
}

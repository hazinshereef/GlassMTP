// Makes the signature that GlassMTP checks before it installs an update.
//   swift Support/sign.swift key          prints the public key, and makes the private one the first time
//   swift Support/sign.swift sign <file>  prints the signature of a file
import CryptoKit
import Foundation

let folder = URL.applicationSupportDirectory.appending(path: "GlassMTP/Update key"), place = folder.appending(path: "private-key")
let files = FileManager.default, arguments = CommandLine.arguments.dropFirst()
let key: Curve25519.Signing.PrivateKey
if files.fileExists(atPath: place.path) {
    key = try .init(rawRepresentation: Data(contentsOf: place))
} else if arguments.first == "key" {
    key = .init()
    try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard files.createFile(atPath: place.path, contents: key.rawRepresentation, attributes: [.posixPermissions: 0o600]) else { fatalError("The key couldn't be saved") }
} else { fatalError("There is no key in \(place.path)") }

switch arguments.first {
case "key": print(key.publicKey.rawRepresentation.base64EncodedString())
case "sign" where arguments.count == 2: print(try key.signature(for: Data(contentsOf: URL(filePath: arguments.last!))).base64EncodedString())
default: fatalError("Use key, or sign <file>")
}

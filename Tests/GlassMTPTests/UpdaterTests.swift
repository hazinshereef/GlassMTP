import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import GlassMTP

/// Not on the main actor, because signing the sample apps would hold up tests that measure time.
@Suite struct UpdaterTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "GlassMTPTests-\(UUID().uuidString)")
    private let key = Curve25519.Signing.PrivateKey()

    private func run(_ tool: String, _ arguments: String...) throws {
        let process = Process()
        (process.executableURL, process.arguments, process.standardError) = (URL(filePath: tool), arguments, FileHandle.nullDevice)
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private func app(_ version: String, in place: String, id: String = "app.glassmtp", needs: String = "26.0") throws -> URL {
        let app = folder.appending(path: place).appending(path: "GlassMTP.app"), contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: contents.appending(path: "MacOS/GlassMTP").path)
        let info = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleExecutable": "GlassMTP", "CFBundlePackageType": "APPL", "LSMinimumSystemVersion": needs]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        try run("/usr/bin/codesign", "--force", "--sign", "-", app.path)
        return app
    }

    private func zip(_ app: URL) throws -> Data {
        let zip = app.deletingLastPathComponent().appending(path: "GlassMTP.zip")
        try run("/usr/bin/ditto", "-c", "-k", "--keepParent", app.path, zip.path)
        return try Data(contentsOf: zip)
    }
    private func sign(_ data: Data) throws -> Data { Data(try key.signature(for: data).base64EncodedString().utf8) }
    private func version(_ app: URL) throws -> String? {
        try (PropertyListSerialization.propertyList(from: Data(contentsOf: app.appending(path: "Contents/Info.plist")), format: nil) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }

    @Test func updatesFromARelease() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = try app("1.9", in: "old"), data = try zip(try app("1.10", in: "new"))
        let signature = folder.appending(path: "GlassMTP.zip.sig"), feed = folder.appending(path: "latest")
        try sign(data).write(to: signature)
        let answer: [String: Any] = ["tag_name": "v1.10", "body": "Better", "assets": [
            ["name": "GlassMTP.zip", "browser_download_url": folder.appending(path: "new/GlassMTP.zip").absoluteString],
            ["name": "GlassMTP.zip.sig", "browser_download_url": signature.absoluteString]]]
        try JSONSerialization.data(withJSONObject: answer).write(to: feed)
        nonisolated(unsafe) let store = try #require(UserDefaults(suiteName: folder.lastPathComponent))
        defer { store.removePersistentDomain(forName: folder.lastPathComponent) }

        let updater = await Updater(version: "1.9", feed: feed, key: key.publicKey.rawRepresentation, bundle: old, store: store)
        await updater.check()
        let release = await updater.release
        #expect(release?.version == "1.10" && release?.notes == "Better" && store.double(forKey: Updater.last) == 0)
        let restarted = Mutex<URL?>(nil)
        await updater.install { app in restarted.withLock { $0 = app } }
        #expect(try restarted.withLock { $0 } == old && version(old) == "1.10")

        let current = await Updater(version: "1.10", feed: feed, key: key.publicKey.rawRepresentation, bundle: old, store: store)
        await current.check()
        #expect(await current.state == .upToDate && store.double(forKey: Updater.last) > 0)
        let offline = await Updater(version: "1.10", feed: folder.appending(path: "none"), key: Data([1]), bundle: old, store: store)
        await offline.check(isAutomatic: true)
        #expect(await offline.state == .idle)
        await offline.check()
        #expect(await offline.state == .failed(Updater.Problem.offline.localizedDescription))
    }

    @Test func refusesWhatItCannotTrust() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = try app("1.5", in: "old"), good = try zip(try app("1.6", in: "good")), publicKey = key.publicKey.rawRepresentation
        func replace(_ data: Data, _ signature: Data) throws { try Updater.replace(old, with: data, signature: signature, key: publicKey, version: "1.5") }

        #expect(throws: Updater.Problem.badSignature) { try replace(good + Data([0]), try sign(good)) }
        #expect(throws: Updater.Problem.badSignature) { try replace(good, Data(try Curve25519.Signing.PrivateKey().signature(for: good).base64EncodedString().utf8)) }
        #expect(throws: Updater.Problem.badSignature) { try replace(good, Data()) }
        // Properly signed, but an older version, another app, changed after signing the code, or for a later macOS.
        let changed = try app("1.6", in: "changed")
        try Data("x".utf8).write(to: changed.appending(path: "Contents/MacOS/GlassMTP"))
        for wrong in [try app("1.5", in: "same"), try app("1.4", in: "older"), try app("1.6", in: "other", id: "app.other"), changed] {
            let data = try zip(wrong)
            #expect(throws: Updater.Problem.wrongApp) { try replace(data, try sign(data)) }
        }
        let later = try zip(try app("1.6", in: "later", needs: "99.0"))
        #expect(throws: Updater.Problem.needsNewerMacOS) { try replace(later, try sign(later)) }
        #expect(try version(old) == "1.5")
        try replace(good, try sign(good))
        #expect(try version(old) == "1.6")
    }

    @Test func installsThePhoneApp() async throws {
        #expect(PhoneApp.parse(package: "    versionCode=9 minSdk=34 targetSdk=36\n    versionName=1.6\n") == .init(code: 9, name: "1.6"))
        #expect(PhoneApp.parse(package: "Unable to find package: app.glassmtp.link") == nil)
        let app = URL(filePath: "/x/My App.apk")
        let good = try fakeAdb(#"[ "$*" = "-s A install -r --user current /x/My App.apk" ] && echo Success || exit 1"#)
        #expect(await PhoneApp.install(app, on: "A", with: good) == nil)
        for (answer, words) in [("Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: x]", "another source"), ("Failure [INSTALL_FAILED_USER_RESTRICTED: x]", "Install via USB"),
                                ("Failure [INSTALL_FAILED_NEW: x]", "INSTALL_FAILED_NEW"), ("error: device 'A' not found", "connection")] {
            let problem = await PhoneApp.install(app, on: "A", with: try fakeAdb("echo \"adb: failed to install: \(answer)\" >&2; exit 1"))
            #expect(problem?.contains(words) == true, "\(answer)")
        }
        for (devices, expected) in [("A\\tdevice", PhoneApp.Status.missing), ("A\\tunauthorized", .notAllowed), ("B\\tdevice", .noDebugging)] {
            let adb = try fakeAdb("case \"$*\" in devices) printf 'List\\n\(devices)\\n';; *) echo 'Unable to find package';; esac")
            #expect(await PhoneApp.status(of: "A", isPlugged: true, with: adb) == expected)
        }
        #expect(await PhoneApp.status(of: "A", isPlugged: false, with: nil) == .noCable)
    }
}

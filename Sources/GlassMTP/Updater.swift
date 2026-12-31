import CryptoKit
import Security
import SwiftUI

/// Finds new versions of GlassMTP on GitHub and puts them in place of this one.
///
/// Every download carries an Ed25519 signature made with a key that never leaves the developer's Mac. Its public half is in
/// this app, so neither GitHub nor anyone who gets into the account can hand out a changed app.
@Observable @MainActor final class Updater {
    struct Release: Equatable, Sendable { var version: String, notes: String, app: URL, signature: URL }
    enum State: Equatable { case idle, checking, upToDate, available(Release), installing(Release), failed(String) }

    enum Problem: LocalizedError, Equatable {
        case offline, noDownload, badSignature, wrongApp, needsNewerMacOS, notMovable
        var errorDescription: String? {
            switch self {
            case .offline: "GitHub can't be reached right now. Try again later."
            case .noDownload: "The newest release has no download for GlassMTP."
            case .badSignature: "The download isn't signed by GlassMTP's developer, so it wasn't installed."
            case .wrongApp: "The download isn't a newer GlassMTP, so it wasn't installed."
            case .needsNewerMacOS: "The new version needs a newer macOS."
            case .notMovable: "GlassMTP can't replace itself here. Move it to the Applications folder, open it there and try again."
            }
        }
    }

    nonisolated static let automatic = "checksForUpdates", last = "lastUpdateCheck", assetName = "GlassMTP.zip"

    private(set) var state = State.idle
    let version: String
    @ObservationIgnored private let feed: URL?
    @ObservationIgnored private let key: Data?
    @ObservationIgnored private let bundle: URL
    @ObservationIgnored private let store: UserDefaults

    /// False until the place for releases has been filled in.
    var isSetUp: Bool { feed != nil && key != nil }
    var release: Release? { if case .available(let release) = state { release } else { nil } }

    init(version: String, feed: URL?, key: Data?, bundle: URL, store: UserDefaults = .standard) {
        (self.version, self.feed, self.key, self.bundle, self.store) = (version, feed, key, bundle, store)
    }

    convenience init() {
        func info(_ name: String) -> String { Bundle.main.object(forInfoDictionaryKey: name) as? String ?? "" }
        let repository = info("GlassMTPRepository")
        var feed = repository.isEmpty ? nil : URL(string: "https://api.github.com/repos/\(repository)/releases/latest")
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["GLASSMTP_UPDATE_FEED"] { feed = URL(string: test) }
        #endif
        self.init(version: info("CFBundleShortVersionString"), feed: feed, key: Data(base64Encoded: info("GlassMTPUpdateKey")).flatMap { $0.isEmpty ? nil : $0 }, bundle: Bundle.main.bundleURL)
    }

    /// Looks once a day while the app is open.
    func watch() async {
        while !Task.isCancelled {
            if store.object(forKey: Self.automatic) as? Bool ?? true, Date.now.timeIntervalSince1970 - store.double(forKey: Self.last) > 86_400 { await check(isAutomatic: true) }
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    func check(isAutomatic: Bool = false) async {
        guard let feed, isSetUp else { return }
        switch state { case .checking, .installing: return; default: break }
        let before = state
        state = .checking
        do {
            let release = try Self.parse(try await Self.fetch(feed))
            let isNews = Self.isNewer(release.version, than: version)
            // A waiting update shows up again the next time the app is opened.
            store.set(isNews ? 0 : Date.now.timeIntervalSince1970, forKey: Self.last)
            state = isNews ? .available(release) : .upToDate
        } catch {
            // Nobody asked, so nobody has to hear about it.
            state = isAutomatic ? before : .failed(error.localizedDescription)
        }
    }

    /// Replaces the app and calls `restart`.
    func install(restart: (URL) -> Void) async {
        guard case .available(let release) = state, let key else { return }
        state = .installing(release)
        do {
            async let app = Self.fetch(release.app), signature = Self.fetch(release.signature)
            let (bundle, version) = (bundle, version), (data, signed) = try await (app, signature)
            try await Task.detached { try Self.replace(bundle, with: data, signature: signed, key: key, version: version) }.value
            restart(bundle)
        } catch { state = .failed(error.localizedDescription) }
    }

    // MARK: Steps

    private nonisolated static func fetch(_ url: URL) async throws -> Data {
        // Without cookies or a cache, and without saying more than that this is GlassMTP.
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("GlassMTP", forHTTPHeaderField: "User-Agent")
        guard let (data, answer) = try? await session.data(for: request), (answer as? HTTPURLResponse)?.statusCode ?? 200 == 200 else { throw Problem.offline }
        return data
    }

    nonisolated static func parse(_ data: Data) throws -> Release {
        struct Answer: Decodable {
            struct Asset: Decodable { var name: String, browser_download_url: URL }
            var tag_name: String, body: String?, assets: [Asset]
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw Problem.offline }
        func asset(_ name: String) -> URL? { answer.assets.first { $0.name == name }?.browser_download_url }
        guard let app = asset(assetName), let signature = asset(assetName + ".sig") else { throw Problem.noDownload }
        return Release(version: answer.tag_name.trimmingPrefix("v").description, notes: answer.body ?? "", app: app, signature: signature)
    }

    nonisolated static func isNewer(_ new: String, than old: String) -> Bool { old.compare(new, options: .numeric) == .orderedAscending }

    /// Nothing of the download is even unpacked before its signature fits.
    nonisolated static func replace(_ bundle: URL, with data: Data, signature: Data, key: Data, version: String) throws {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              let signature = Data(base64Encoded: signature, options: .ignoreUnknownCharacters), key.isValidSignature(signature, for: data) else { throw Problem.badSignature }
        let files = FileManager.default
        guard let folder = try? files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: bundle, create: true) else { throw Problem.notMovable }
        defer { try? files.removeItem(at: folder) }
        let zip = folder.appending(path: assetName), new = folder.appending(path: "GlassMTP.app")
        try data.write(to: zip)
        let unpack = Process()
        (unpack.executableURL, unpack.arguments) = (URL(filePath: "/usr/bin/ditto"), ["-x", "-k", zip.path, folder.path])
        try unpack.run()
        unpack.waitUntilExit()

        // Read from the file, because Bundle remembers what it saw at a path.
        guard unpack.terminationStatus == 0, let plist = try? Data(contentsOf: new.appending(path: "Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "app.glassmtp",
              // An old release has a good signature too.
              let newVersion = info["CFBundleShortVersionString"] as? String, isNewer(newVersion, than: version), isIntact(new) else { throw Problem.wrongApp }
        if let needed = info["LSMinimumSystemVersion"] as? String {
            let own = ProcessInfo.processInfo.operatingSystemVersion
            guard !isNewer(needed, than: "\(own.majorVersion).\(own.minorVersion).\(own.patchVersion)") else { throw Problem.needsNewerMacOS }
        }
        do { _ = try files.replaceItemAt(bundle, withItemAt: new) } catch { throw Problem.notMovable }
    }

    private nonisolated static func isIntact(_ app: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), nil) == errSecSuccess
    }

    /// Opens the new app once this one has ended.
    static func restart(_ app: URL) {
        let helper = Process()
        (helper.executableURL, helper.arguments) = (URL(filePath: "/bin/sh"), ["-c", "for i in $(seq 300); do kill -0 $0 2>/dev/null || exec /usr/bin/open \"$1\"; sleep 0.1; done", "\(ProcessInfo.processInfo.processIdentifier)", app.path])
        try? helper.run()
        // Straight from the run loop: inside a task it would block the main queue that stopping the phone's screen waits for.
        NSApp.perform(#selector(NSApplication.terminate), with: nil, afterDelay: 0)
    }
}

/// Checking for and installing a new GlassMTP.
struct UpdateRow: View {
    let updater: Updater
    let devices: Devices
    @AppStorage(Updater.automatic) private var isAutomatic = true

    private var text: String {
        switch updater.state {
        case _ where !updater.isSetUp: "This copy doesn't know yet where new versions come from."
        case .idle: "New versions come from GitHub. Nothing about you or your phone is sent."
        case .checking: "Checking…"
        case .upToDate: "You have the newest version."
        case .available(let release): "Version \(release.version) is ready to install."
        case .installing(let release): "Installing version \(release.version)… GlassMTP opens again by itself."
        case .failed(let problem): problem
        }
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("GlassMTP \(updater.version)")
                Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            switch updater.state {
            case .checking, .installing: ProgressView().controlSize(.small)
            case .available:
                Button("Install and Reopen") { Task { await updater.install(restart: Updater.restart) } }.buttonStyle(.glassProminent)
                    .disabled(devices.all.contains(where: \.isCopying)).help("Waits until nothing is being copied")
            default: Button("Check Now") { Task { await updater.check() } }.quietButton().disabled(!updater.isSetUp)
            }
        }
        if let notes = updater.release?.notes, !notes.isEmpty {
            ScrollView { Text(notes).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 140)
        }
        Divider()
        HStack {
            Text("Check for updates every day")
            Spacer(minLength: 0)
            Toggle("Check for updates every day", isOn: $isAutomatic).disabled(!updater.isSetUp)
        }
    }
}

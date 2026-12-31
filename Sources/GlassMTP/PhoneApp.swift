import SwiftUI

/// GlassMTP Link, which this app carries and puts on phones.
enum PhoneApp {
    static let id = "app.glassmtp.link"

    struct Version: Equatable, Sendable { var code: Int, name: String }

    static var file: URL? { Bundle.main.url(forResource: "GlassMTP-Link", withExtension: "apk") }
    /// Written by build.sh.
    static var packed: Version? {
        guard let info = Bundle.main.infoDictionary, let code = (info["GlassMTPLinkCode"] as? String).flatMap(Int.init), let name = info["GlassMTPLinkVersion"] as? String else { return nil }
        return Version(code: code, name: name)
    }

    enum Status: Equatable { case noTool, noCable, noDebugging, notAllowed, missing, installed(Version) }

    static func status(of serial: String?, isPlugged: Bool, with adb: Adb?) async -> Status {
        guard isPlugged, let serial else { return .noCable }
        guard let adb else { return .noTool }
        guard let device = try? await adb.devices().first(where: { $0.id == serial }) else { return .noDebugging }
        guard device.state == .ready, let answer = try? await adb.run(["-s", serial, "shell", "dumpsys package " + id]) else { return .notAllowed }
        return parse(package: answer).map(Status.installed) ?? .missing
    }

    static func parse(package: String) -> Version? {
        guard let code = package.firstMatch(of: /versionCode=(\d+)/).flatMap({ Int($0.1) }) else { return nil }
        return Version(code: code, name: package.firstMatch(of: /versionName=(\S+)/).map { String($0.1) } ?? "")
    }

    /// Nil if it worked. The phone app's settings and links stay when it is updated.
    static func install(_ app: URL, on serial: String, with adb: Adb) async -> String? {
        do {
            // The phone may ask its user first. Without a user, the app would also land in Samsung's Secure Folder or a work profile.
            let answer = try await adb.run(["-s", serial, "install", "-r", "--user", "current", app.path], timeout: 180)
            return answer.contains("Success") ? nil : explain(answer)
        } catch Adb.Problem.failed(let answer) { return explain(answer) } catch Adb.Problem.tooSlow {
            return "Your phone didn't finish installing. Look at its screen for a question, then try again."
        } catch { return "The connection to your phone was lost. Check the cable and that USB debugging is allowed for this Mac, then try again." }
    }

    static func explain(_ answer: String) -> String {
        let reasons = [
            ("UPDATE_INCOMPATIBLE", "Your phone has a GlassMTP Link from another source. Remove it on the phone, then try again."),
            ("VERSION_DOWNGRADE", "Your phone already has a newer version."),
            ("OLDER_SDK", "GlassMTP Link needs Android 14 or later."),
            ("USER_RESTRICTED", "Your phone refused. Some brands first need “Install via USB” in Developer options."),
            ("VERIFICATION_FAILURE", "Google Play Protect stopped the installation. Look at your phone's screen for its question."),
            ("ABORTED", "The installation was cancelled on your phone."),
            ("INSUFFICIENT_STORAGE", "Your phone doesn't have enough free storage."),
        ]
        if let reason = reasons.first(where: { answer.contains($0.0) }) { return reason.1 }
        let code = answer.firstMatch(of: /INSTALL_[A-Z_]+/).map { " (\($0.0))" } ?? ""
        return "Your phone didn't install the app\(code)."
    }
}

/// Installs or updates the phone app on the phone that is plugged in.
struct PhoneAppInstaller: View {
    let model: AppModel
    @State private var status: PhoneApp.Status?
    @State private var isInstalling = false
    @State private var problem: String?

    private var isUpToDate: Bool {
        guard case .installed(let version) = status, let packed = PhoneApp.packed else { return false }
        return version.code >= packed.code
    }

    private var text: String {
        if isInstalling { return "Installing… Look at your phone if it asks something." }
        if let problem { return problem }
        let packed = PhoneApp.packed?.name ?? ""
        return switch status {
        case nil: "Looking for your phone…"
        case .noCable: "Connect your phone with the USB cable to install or update it."
        case .noTool: "This needs Android's platform tools (adb), which Android Studio brings along."
        case .noDebugging: "On your phone, turn on USB debugging in Developer options."
        case .notAllowed: "Unlock your phone and allow USB debugging for this Mac."
        case .missing: "Version \(packed) is ready to install."
        case .installed(let version): isUpToDate ? "Version \(version.name) is on your phone, the newest one." : "Your phone has version \(version.name). Version \(packed) is ready."
        }
    }

    var body: some View {
        HStack(spacing: 16) {
            Text(text).font(.callout).foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if isInstalling { ProgressView().controlSize(.small) } else if let label {
                Button(label, action: install).buttonStyle(.glassProminent)
            }
        }
        .task(id: isInstalling) {
            while !Task.isCancelled, !isInstalling {
                status = await PhoneApp.status(of: model.cable.serial, isPlugged: model.isPluggedIn, with: Adb.find())
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var label: String? {
        switch status {
        case .missing: "Install on Phone"
        case .installed where !isUpToDate: "Update on Phone"
        default: nil
        }
    }

    private func install() {
        guard let app = PhoneApp.file, let adb = Adb.find(), let serial = model.cable.serial else { return }
        let isNew = status == .missing
        (isInstalling, problem) = (true, nil)
        Task {
            problem = await PhoneApp.install(app, on: serial, with: adb)
            // A new one still needs its permissions.
            if isNew, problem == nil { _ = try? await adb.run(["-s", serial, "shell", "am start -n \(PhoneApp.id)/.MainActivity"]) }
            isInstalling = false
        }
    }
}

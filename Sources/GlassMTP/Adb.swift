import Foundation
import Synchronization

/// Android's debugging tool, which other programs on this Mac may be using at the same time.
struct Adb: Sendable {
    struct Device: Equatable, Sendable {
        enum State { case ready, unauthorized, offline }
        var id: String, state: State
        var isWireless: Bool
    }

    enum Problem: Error, Equatable { case notAllowed, gone, tooSlow, failed(String) }

    let tool: URL
    /// Remembers the adb in the background if GlassMTP started it.
    nonisolated(unsafe) var store = UserDefaults.standard

    static func find() -> Adb? {
        [URL.homeDirectory.appending(path: "Library/Android/sdk/platform-tools/adb").path, "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
            .first(where: FileManager.default.isExecutableFile).map { Adb(tool: URL(filePath: $0)) }
    }

    func process(_ arguments: [String]) -> Process {
        let process = Process()
        (process.executableURL, process.arguments) = (tool, arguments)
        return process
    }

    @discardableResult func run(_ arguments: [String], input: String? = nil, timeout: Double = 15) async throws -> String {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(with: Result { try finish(arguments, input, timeout) }) }
        }
    }

    private func finish(_ arguments: [String], _ input: String?, _ timeout: Double) throws -> String {
        let process = process(arguments), pipe = Pipe(), output = Mutex(Data())
        let ended = DispatchSemaphore(value: 0), readAll = DispatchSemaphore(value: 0)
        (process.standardOutput, process.standardError, process.standardInput) = (pipe, pipe, FileHandle.nullDevice)
        process.terminationHandler = { _ in ended.signal() }
        let typed = input.map { _ in Pipe() }
        if let typed {
            process.standardInput = typed
            // Otherwise GlassMTP would end if adb ended before reading it.
            _ = fcntl(typed.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
        do { try process.run() } catch { throw Problem.failed(error.localizedDescription) }
        if let typed, let input {
            try? typed.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? typed.fileHandleForWriting.close()
        }
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                readAll.signal()
            } else { output.withLock { $0.append(data) } }
        }
        defer { pipe.fileHandleForReading.readabilityHandler = nil }
        guard ended.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            throw Problem.tooSlow
        }
        // The adb it may leave running in the background can keep the pipe open.
        _ = readAll.wait(timeout: .now() + 1)
        let text = String(decoding: output.withLock { $0 }, as: UTF8.self)
        // Any command starts one if there is none.
        if text.contains("daemon started successfully") {
            let listening = try? Adb(tool: URL(filePath: "/usr/sbin/lsof")).finish(["-nP", "-t", "-iTCP:5037", "-sTCP:LISTEN"], nil, 5)
            if let own = listening?.split(separator: "\n").first.flatMap({ Int($0) }) { store.set(own, forKey: "adbServer") }
        }
        guard process.terminationStatus == 0 else { throw Self.problem(text) }
        return text
    }

    /// For the phone's shell.
    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func problem(_ text: String) -> Problem {
        if text.contains("unauthorized") { return .notAllowed }
        if text.contains("not found") && text.contains("device") || text.contains("offline") || text.contains("no devices") { return .gone }
        return .failed(text.split(separator: "\n").last.map(String.init) ?? "")
    }

    func devices() async throws -> [Device] { Self.parse(devices: try await run(["devices"])) }

    static func parse(devices text: String) -> [Device] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            let state: Device.State = switch parts[1].trimmingCharacters(in: .whitespaces) {
            case "device": .ready
            case "unauthorized", "authorizing": .unauthorized
            default: .offline
            }
            return Device(id: parts[0], state: state, isWireless: parts[0].contains(":") || parts[0].contains("._adb"))
        }
    }

    // MARK: Over Wi-Fi

    /// Replaces the adb in the background, but only one that GlassMTP started. macOS keeps it off the network
    /// once the GlassMTP that started it has ended, and it can lose sight of phones when the Mac sleeps.
    func renew() async {
        let old = pid_t(store.integer(forKey: "adbServer"))
        if old > 0, Self.isAdb(old) {
            kill(old, SIGTERM)
            for _ in 0..<20 where Self.isAdb(old) { try? await Task.sleep(for: .milliseconds(100)) }
        }
        _ = try? await run(["start-server"])
    }

    private static func isAdb(_ pid: pid_t) -> Bool {
        var path = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &path, 4096) > 0 && String(cString: path).hasSuffix("/adb")
    }

    /// A phone on the network with Wireless debugging on, or one that shows a pairing code right now.
    struct Service: Equatable, Sendable {
        var name: String, isPairing: Bool, address: String
        var host: Substring { address[..<(address.lastIndex(of: ":") ?? address.endIndex)] }
    }

    func services() async throws -> [Service] { Self.parse(services: try await run(["mdns", "services"])) }

    static func parse(services text: String) -> [Service] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3, parts[2].contains(":") else { return nil }
            if parts[1].hasPrefix("_adb-tls-pairing") { return Service(name: parts[0], isPairing: true, address: parts[2]) }
            return parts[1].hasPrefix("_adb-tls-connect") ? Service(name: parts[0], isPairing: false, address: parts[2]) : nil
        }
    }

    /// The code is typed in, because other programs can read arguments.
    func pair(_ address: String, code: String) async throws {
        let answer = try await run(["pair", address], input: code + "\n", timeout: 20)
        guard answer.contains("Successfully paired") else { throw Problem.notAllowed }
    }

    /// Only works for a paired phone. adb also does it by itself after a while.
    func connect(_ address: String) async throws { try await run(["connect", address], timeout: 8) }

    func serial(of id: String) async throws -> String {
        try await run(["-s", id, "shell", "getprop", "ro.serialno"], timeout: 8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The Wi-Fi connection to the phone with this serial number.
    func wireless(_ serial: String) async throws -> String? {
        for device in try await devices() where device.isWireless && device.state == .ready {
            if (try? await self.serial(of: device.id)) == serial { return device.id }
        }
        return nil
    }

    /// Nil if the phone doesn't say.
    func isLocked(_ id: String) async throws -> Bool? { Self.parse(policy: try await run(["-s", id, "shell", "dumpsys", "window", "policy"])) }

    static func parse(policy: String) -> Bool? {
        policy.split(separator: "\n").lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("showing=") }.map { $0 == "showing=true" }
    }
}

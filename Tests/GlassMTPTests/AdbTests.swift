import Foundation
import Testing
@testable import GlassMTP

/// A stand-in for adb that runs `script`.
func fakeAdb(_ script: String) throws -> Adb {
    let tool = URL.temporaryDirectory.appending(path: "GlassMTPTests-adb-\(UUID().uuidString)")
    try Data("#!/bin/sh\n\(script)\n".utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    return Adb(tool: tool)
}

@Suite struct AdbTests {
    @Test func parsesDevices() {
        let text = """
            * daemon not running; starting now at tcp:5037
            * daemon started successfully
            List of devices attached
            A1\tdevice
            B2\tunauthorized
            C3\toffline
            D4\tno permissions (user in plugdev group); see [http://x]
            192.168.1.5:41234\tdevice
            adb-A1-x._adb-tls-connect._tcp\tdevice

            """
        let devices = Adb.parse(devices: text)
        #expect(devices.map(\.id) == ["A1", "B2", "C3", "D4", "192.168.1.5:41234", "adb-A1-x._adb-tls-connect._tcp"])
        #expect(devices.map(\.state) == [.ready, .unauthorized, .offline, .offline, .ready, .ready])
        #expect(devices.map(\.isWireless) == [false, false, false, false, true, true])
    }

    @Test func readsTheLock() {
        #expect(Adb.parse(policy: "  KeyguardServiceDelegate\n      showing=true\n      occluded=false") == true)
        #expect(Adb.parse(policy: "      showing=false\n") == false)
        #expect(Adb.parse(policy: "mShowingDream=true\n") == nil)
    }

    @Test func givesUpOnTime() async throws {
        let adb = try fakeAdb("exec sleep 30"), start = ContinuousClock.now
        await #expect(throws: Adb.Problem.tooSlow) { try await adb.run(["devices"], timeout: 0.5) }
        #expect(start.duration(to: .now) < .seconds(5))
    }

    @Test func readsLongOutputEvenIfTheDaemonKeepsThePipe() async throws {
        let adb = try fakeAdb("sleep 20 & head -c 1000000 /dev/zero | tr '\\0' x"), start = ContinuousClock.now
        #expect(try await adb.run([]).count == 1_000_000)
        #expect(start.duration(to: .now) < .seconds(10))
    }

    @Test func parsesServices() {
        let text = """
            List of discovered mdns services
            adb-A-x1y2z3\t_adb-tls-connect._tcp\t192.168.1.5:41234
            adb-A-x1y2z3\t_adb-tls-pairing._tcp\t192.168.1.5:37001
            old\t_adb._tcp\t192.168.1.6:5555

            """
        let services = Adb.parse(services: text)
        #expect(services == [Adb.Service(name: "adb-A-x1y2z3", isPairing: false, address: "192.168.1.5:41234"), Adb.Service(name: "adb-A-x1y2z3", isPairing: true, address: "192.168.1.5:37001")])
        #expect(services[0].host == "192.168.1.5")
    }

    @Test func codeIsNotAnArgument() async throws {
        let adb = try fakeAdb(#"read code; case "$*" in *123456*) exit 1;; esac; [ "$code" = 123456 ] && echo "Successfully paired to $2" || echo "Failed: Wrong password""#)
        try await adb.pair("1.2.3.4:5", code: "123456")
        await #expect(throws: Adb.Problem.notAllowed) { try await adb.pair("1.2.3.4:5", code: "000000") }
        // Ends without reading it.
        await #expect(throws: Adb.Problem.self) { try await fakeAdb("exit 1").pair("1.2.3.4:5", code: "123456") }
    }

    @Test func tellsProblemsApart() async throws {
        await #expect(throws: Adb.Problem.gone) { try await fakeAdb("echo \"adb: device 'A' not found\" >&2; exit 1").run([]) }
        await #expect(throws: Adb.Problem.notAllowed) { try await fakeAdb("echo 'error: device unauthorized.'; exit 1").run([]) }
        await #expect(throws: Adb.Problem.failed("other")) { try await fakeAdb("echo other; exit 1").run([]) }
    }

    @Test func onlyReplacesItsOwnServer() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try #require(UserDefaults(suiteName: folder.lastPathComponent))
        defer { store.removePersistentDomain(forName: folder.lastPathComponent) }
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: folder.appending(path: "adb").path)
        for (tool, isOurs) in [(folder.appending(path: "adb"), true), (URL(filePath: "/bin/sleep"), false)] {
            let server = Process()
            (server.executableURL, server.arguments) = (tool, ["30"])
            try server.run()
            store.set(Int(server.processIdentifier), forKey: "adbServer")
            await Adb(tool: URL(filePath: "/usr/bin/true"), store: store).renew()
            try await Task.sleep(for: .milliseconds(200))
            #expect(server.isRunning != isOurs)
            server.terminate()
        }
        // Whichever command started it, also one that failed.
        store.removeObject(forKey: "adbServer")
        let real = (try? await Adb(tool: URL(filePath: "/usr/sbin/lsof")).run(["-nP", "-t", "-iTCP:5037", "-sTCP:LISTEN"]))?.split(separator: "\n").first.flatMap { Int($0) }
        _ = try? await Adb(tool: URL(filePath: "/bin/sh"), store: store).run(["-c", "echo '* daemon started successfully'; exit 1"])
        #expect(store.integer(forKey: "adbServer") == real ?? 0)
    }
}

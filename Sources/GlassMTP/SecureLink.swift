import CryptoKit
import Foundation
import Network
import Synchronization

/// A phone this Mac is linked to. `id` names this Mac to the phone.
struct LinkedPhone: Codable, Equatable, Sendable {
    var id: Data
    var secret: Data
    /// Fingerprint of the phone's certificate. Nil for a link from before it was kept, until the first connection.
    var certificate: Data?

    /// A one-time code for the QR code on this Mac's screen: 130 random bits.
    static func newCode() -> String {
        let letters = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String(SecureLink.random(32).prefix(26).map { letters[Int($0 & 31)] })
    }

    /// Links with a code instead of a secret.
    init(oneTime code: String) { (id, secret) = (Data(count: 16), Data(code.utf8)) }
    init(id: Data, secret: Data) { (self.id, self.secret) = (id, secret) }

    /// Before a phone is linked, the one-time code on its screen stands in for the secret.
    static func code(_ typed: String) -> LinkedPhone? {
        let code = typed.uppercased().filter { $0.isLetter || $0.isNumber }
        guard code.count == 16, code.allSatisfy(\.isASCII) else { return nil }
        return LinkedPhone(oneTime: code)
    }
}

/// An encrypted connection to the phone app. See Server.java for the other side.
///
/// Reads and writes block, so never use it on the main thread, apart from `post` and `close`.
final class SecureLink: @unchecked Sendable {
    enum Channel: UInt8 { case files = 1, events, pair }

    /// The phone is there but doesn't know this Mac (any more).
    struct NotLinked: Error {}
    /// The user said no on the phone, or didn't answer.
    struct Declined: Error {}

    private let connection: NWConnection
    /// Fingerprint of the phone's certificate.
    private(set) var certificate = Data()

    init(_ endpoint: NWEndpoint, as mac: LinkedPhone, channel: Channel) throws {
        let certificate = Mutex<Data?>(nil)
        let queue = DispatchQueue(label: "GlassMTP.link")
        let tls = NWProtocolTLS.Options(), tcp = NWProtocolTCP.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        // The certificate is self-signed. The proofs below check that it belongs to the linked phone.
        // Once it is known, any other device is turned away before it learns this Mac's id.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            let found = chain?.first.map { Data(SHA256.hash(data: SecCertificateCopyData($0) as Data)) }
            certificate.withLock { $0 = found }
            done(found != nil && (mac.certificate == nil || mac.certificate == found))
        }, queue)
        tcp.noDelay = true
        tcp.connectionTimeout = 3
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.preferNoProxies = true
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        connection = NWConnection(to: endpoint, using: parameters)

        let settled = DispatchSemaphore(value: 0), isReady = Mutex(false)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: isReady.withLock { $0 = true }; settled.signal()
            case .waiting, .failed, .cancelled: settled.signal()
            default: break
            }
        }
        connection.start(queue: queue)
        do {
            guard settled.wait(timeout: .now() + 4) == .success, isReady.withLock({ $0 }),
                  let certificate = certificate.withLock({ $0 }) else { throw PhoneError.notFound }
            self.certificate = certificate
            let mine = Self.random(32)
            try write(Data("GMTP1\n".utf8) + mac.id + mine)
            guard try read(exactly: 1, timeout: 5) == Data([1]) else { throw NotLinked() }
            let theirs = try read(exactly: 32, timeout: 5)
            func proof(_ side: String, _ channel: UInt8) -> HMAC<SHA256> {
                var hmac = HMAC<SHA256>(key: SymmetricKey(data: mac.secret))
                for part in [Data(side.utf8), Data([channel]), certificate, mac.id, mine, theirs] { hmac.update(data: part) }
                return hmac
            }
            // The phone proves itself first, so nobody else ever gets a proof from this Mac.
            guard Self.isEqual(try read(exactly: 32, timeout: 5), Data(proof("phone", 0).finalize())) else { throw NotLinked() }
            try write(Data([channel.rawValue]) + Data(proof("mac", channel.rawValue).finalize()))
            guard try read(exactly: 1, timeout: 5) == Data([1]) else { throw NotLinked() }
        } catch {
            connection.cancel()
            throw error
        }
    }

    static func random(_ count: Int) -> Data { SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) } }

    private static func isEqual(_ a: Data, _ b: Data) -> Bool {
        a.count == b.count && zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    func write(_ data: Data) throws {
        let sent = DispatchSemaphore(value: 0), failed = Mutex(false)
        connection.send(content: data, completion: .contentProcessed { error in
            if error != nil { failed.withLock { $0 = true } }
            sent.signal()
        })
        guard sent.wait(timeout: .now() + 30) == .success, !failed.withLock({ $0 }) else {
            close()
            throw PhoneError.disconnected
        }
    }

    /// Sends without waiting. A failure closes the connection, which the reader notices.
    func post(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [connection] in if $0 != nil { connection.cancel() } })
    }

    func read(exactly count: Int, timeout: Double = 30) throws -> Data { try read(min: count, max: count, timeout: timeout) }

    func read(min: Int = 1, max: Int, timeout: Double = 30) throws -> Data {
        let arrived = DispatchSemaphore(value: 0), result = Mutex<Data?>(nil)
        connection.receive(minimumIncompleteLength: min, maximumLength: max) { data, _, _, _ in
            result.withLock { $0 = data }
            arrived.signal()
        }
        guard arrived.wait(timeout: .now() + timeout) == .success, let data = result.withLock({ $0 }), data.count >= min else {
            close()
            throw PhoneError.disconnected
        }
        return data
    }

    func close() { connection.cancel() }

    /// Asks a phone that is showing a code for a secret of this Mac's own.
    static func pair(_ endpoint: NWEndpoint, code: LinkedPhone, name: String) throws -> LinkedPhone {
        let link = try SecureLink(endpoint, as: code, channel: .pair)
        defer { link.close() }
        let id = random(16), name = Data(name.utf8.prefix(200))
        try link.write(id + Data([UInt8(name.count >> 8), UInt8(name.count & 0xFF)]) + name)
        // The user confirms the link on the phone, which gives them a minute.
        guard let secret = try? link.read(exactly: 32, timeout: 70) else { throw Declined() }
        var phone = LinkedPhone(id: id, secret: secret)
        phone.certificate = link.certificate
        return phone
    }
}

/// Carries the same file commands as the USB cable.
final class WiFiTransport: Transport {
    let maxPacket = 512
    private let link: SecureLink
    /// What is left of the reply being read. Replies follow each other directly, unlike over USB.
    private var left = 0

    init(link: SecureLink) { self.link = link }

    private static func length(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }

    func write(_ data: Data) throws { try link.write(Self.length(UInt32(data.count)) + data) }

    func read(max: Int) throws -> Data {
        guard left == 0 else {
            let most = min(max, left), data = try link.read(min: min(1 << 16, most), max: most)
            left -= data.count
            return data
        }
        let header = try link.read(exactly: 12)
        var reader = ByteReader(header)
        let length: UInt32 = try reader.int()
        guard length >= 12, length < 1 << 30 else { throw PhoneError.malformed("bad length") }
        let rest = min(max, Int(length)) - 12
        left = Int(length) - 12 - rest
        return rest > 0 ? header + (try link.read(exactly: rest)) : header
    }

    func cancel(transaction: UInt32) { try? link.write(Self.length(.max)) }
    func drain() {}
    func reset() { link.close() }
    func close() { link.close() }
}

/// Knows where the linked phone may be: announced on this Wi-Fi, where it was last time, or the hotspot this Mac has joined.
final class PhoneFinder: Sendable {
    static let port: NWEndpoint.Port = 47800
    private struct Places { var phone: LinkedPhone?, announced: [NWEndpoint] = [], hotspots: [NWEndpoint] = [], last: NWEndpoint? }

    private let places = Mutex(Places())
    private let browser = NWBrowser(for: .bonjour(type: "_glassmtp._tcp", domain: nil), using: .tcp)
    private let network = NWPathMonitor()

    var phone: LinkedPhone? {
        get { places.withLock { $0.phone } }
        set { places.withLock { $0.phone = newValue; $0.last = nil } }
    }

    deinit {
        browser.cancel()
        network.cancel()
    }

    /// Asks macOS for access to the local network the first time, so only call this for someone who uses Wi-Fi.
    func start() {
        guard browser.state == .setup else { return }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.places.withLock { $0.announced = results.map(\.endpoint) }
        }
        network.pathUpdateHandler = { [weak self] path in
            // A phone that shares its hotspot is the gateway.
            self?.places.withLock {
                $0.hotspots = path.gateways.compactMap { if case .hostPort(.ipv4(let host), _) = $0 { .hostPort(host: .ipv4(host), port: Self.port) } else { nil } }
            }
        }
        browser.start(queue: .global())
        network.start(queue: .global())
    }

    private func first<T>(_ connect: (NWEndpoint) throws -> T) throws -> T {
        var problem: any Error = PhoneError.notFound, tried: Set<NWEndpoint> = []
        for place in places.withLock({ [$0.last].compactMap(\.self) + $0.announced + $0.hotspots }) where tried.insert(place).inserted {
            do {
                let found = try connect(place)
                places.withLock { $0.last = place }
                return found
            } catch let error as SecureLink.Declined { throw error } catch { if !(problem is SecureLink.NotLinked) { problem = error } }
        }
        throw problem
    }

    func open(_ channel: SecureLink.Channel) throws -> SecureLink {
        guard let phone else { throw PhoneError.notFound }
        return try first { try SecureLink($0, as: phone, channel: channel) }
    }

    func pair(_ code: LinkedPhone, name: String) throws -> LinkedPhone {
        try first { try SecureLink.pair($0, code: code, name: name) }
    }
}

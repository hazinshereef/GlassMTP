import Foundation
import IOKit
import IOUSBHost
import os
import Synchronization

final class USBTransport: Transport, @unchecked Sendable {
    private let interface: IOUSBHostInterface
    private let input: IOUSBHostPipe
    private let output: IOUSBHostPipe
    let maxPacket: Int
    /// Short until the phone takes its first message, so that a stuck one is noticed quickly.
    private var timeout: TimeInterval = 5
    private let serial: String
    private static let lastReset = Mutex<[String: Date]>([:])

    /// Services for connected phones in file transfer mode. The caller releases them.
    private static func services() -> [io_service_t] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [io_service_t] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            if isPhone(service) { found.append(service) } else { IOObjectRelease(service) }
        }
        return found
    }

    private static func isPhone(_ service: io_service_t) -> Bool {
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        guard (property("idVendor") as? Int) != 0x05AC else { return false } // iPhones and iPads use a similar interface
        let kind = [property("bInterfaceClass"), property("bInterfaceSubClass"), property("bInterfaceProtocol")].map { $0 as? Int }
        if kind == [6, 1, 1] { return true }
        let name = (property("kUSBString") ?? property("USB Interface Name")) as? String
        return kind[0] == 255 && name?.contains("MTP") == true
    }

    /// Tells plugged-in phones apart. The port stands in for a serial number that is missing.
    private static func serial(of service: io_service_t) -> String {
        func property(_ key: String) -> Any? {
            IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        }
        let serial = (property("USB Serial Number") ?? property("kUSBSerialNumberString")) as? String
        return serial.flatMap { $0.isEmpty ? nil : $0 } ?? "port \(property("locationID") as? Int ?? 0)"
    }

    /// shortcut: two phones with the same serial number count as one, tell them apart by port if cheap phones turn out to do this.
    static func serials() -> [String] {
        let found = services()
        defer { found.forEach { IOObjectRelease($0) } }
        return Array(Set(found.map(serial))).sorted()
    }

    /// Phones that GlassMTP had open since it was started, and those it holds until they are used.
    private struct Claims { var known: Set<String> = [], held: [String: USBTransport] = [:] }
    private static let claims = Mutex(Claims())
    private static let arrivals = DispatchQueue(label: "GlassMTP.arrivals", qos: .userInitiated)

    /// Opens a phone the moment it appears, also when it only changed its USB mode or was unlocked. Otherwise macOS's photo
    /// service gets there first and asks for everything on it, which keeps a full phone busy for half a minute.
    static func claimArrivals() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, arrivals)
        var iterator: io_iterator_t = 0
        // The iterator stays, because releasing it would end the notifications.
        guard IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostInterface"),
                                               { _, iterator in USBTransport.arrived(iterator, claiming: true) }, nil, &iterator) == KERN_SUCCESS else { return }
        // Those that were there already. Only once they are read, macOS tells about new ones.
        arrivals.async { [iterator] in arrived(iterator, claiming: false) }
    }

    private static func arrived(_ iterator: io_iterator_t, claiming: Bool) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard claiming, isPhone(service) else { continue }
            let serial = serial(of: service)
            guard UserDefaults.standard.bool(forKey: AppModel.alwaysTakeOver) || claims.withLock({ $0.known.contains(serial) }) else { continue }
            let new = try? USBTransport(service: service, serial: serial)
            Logger(subsystem: "app.glassmtp", category: "phone").notice("The phone appeared, \(new == nil ? "but something else has it" : "and is claimed", privacy: .public)")
            // One that was held from before is gone from the cable.
            if let new { claims.withLock { $0.held.updateValue(new, forKey: serial) }?.close() }
        }
    }

    static func open(_ serial: String?) throws -> USBTransport {
        if let serial, let held = claims.withLock({ $0.held.removeValue(forKey: serial) }) { return held }
        let found = services()
        defer { found.forEach { IOObjectRelease($0) } }
        guard let serial, let service = found.first(where: { Self.serial(of: $0) == serial }) else { throw PhoneError.notFound }
        let transport = try USBTransport(service: service, serial: serial)
        claims.withLock { _ = $0.known.insert(serial) }
        return transport
    }

    /// The process id of macOS's photo import service, if that is what has the phone open.
    private static func macOSHolder(of service: io_service_t) -> pid_t? {
        // Looks like "pid 2307, ptpcamerad".
        let owner = IORegistryEntryCreateCFProperty(service, "UsbExclusiveOwner" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
        guard let match = owner?.wholeMatch(of: /pid (\d+), ptpcamerad/), let pid = pid_t(match.1), pid > 1 else { return nil }
        return pid
    }

    /// Stops macOS's photo import service and opens the phone before the service, which restarts by itself, gets it back.
    static func takeOver(_ serial: String?) throws -> USBTransport {
        let deadline = Date.now.addingTimeInterval(4), force = Date.now.addingTimeInterval(1)
        while true {
            do { return try open(serial) } catch PhoneError.heldByMacOS where Date.now < deadline {
                let found = services()
                if let pid = found.first(where: { Self.serial(of: $0) == serial }).flatMap(macOSHolder) { kill(pid, Date.now < force ? SIGTERM : SIGKILL) }
                found.forEach { IOObjectRelease($0) }
                usleep(20_000)
            }
        }
    }

    private init(service: io_service_t, serial: String) throws {
        self.serial = serial
        do {
            interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        } catch { throw Self.macOSHolder(of: service) == nil ? PhoneError.busy : PhoneError.heldByMacOS }
        var addresses: (input: Int, output: Int, size: Int) = (0, 0, 0)
        var current: UnsafePointer<IOUSBEndpointDescriptor>?
        while let endpoint = IOUSBGetNextEndpointDescriptor(
            interface.configurationDescriptor, interface.interfaceDescriptor,
            current.map { UnsafeRawPointer($0).assumingMemoryBound(to: IOUSBDescriptorHeader.self) }) {
            current = endpoint
            let descriptor = endpoint.pointee
            guard descriptor.bmAttributes & 3 == 2 else { continue } // bulk
            if descriptor.bEndpointAddress & 0x80 != 0 { addresses.input = Int(descriptor.bEndpointAddress) }
            else { addresses.output = Int(descriptor.bEndpointAddress) }
            addresses.size = Int(descriptor.wMaxPacketSize & 0x7FF)
        }
        guard addresses.input != 0, addresses.output != 0, addresses.size > 0 else {
            interface.destroy()
            throw PhoneError.malformed("no data pipes")
        }
        maxPacket = addresses.size
        do {
            input = try interface.copyPipe(withAddress: addresses.input)
            output = try interface.copyPipe(withAddress: addresses.output)
        } catch {
            interface.destroy()
            throw PhoneError.busy
        }
    }

    func write(_ data: Data) throws {
        var sent = 0
        do {
            try output.__sendIORequest(with: data.isEmpty ? nil : NSMutableData(data: data), bytesTransferred: &sent, completionTimeout: timeout)
        } catch { throw PhoneError.disconnected }
        guard sent == data.count else { throw PhoneError.disconnected }
        timeout = 15
    }

    func read(max: Int) throws -> Data {
        guard let buffer = NSMutableData(length: max) else { throw PhoneError.malformed("out of memory") }
        var received = 0
        do {
            try input.__sendIORequest(with: buffer, bytesTransferred: &received, completionTimeout: timeout)
        } catch { throw PhoneError.disconnected }
        return Data(bytes: buffer.bytes, count: received)
    }

    func cancel(transaction: UInt32) {
        var payload = Data()
        payload.put(UInt16(0x4001))
        payload.put(transaction)
        let request = IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x64, wValue: 0,
                                         wIndex: UInt16(interface.interfaceDescriptor.pointee.bInterfaceNumber),
                                         wLength: UInt16(payload.count))
        var sent = 0
        try? interface.__send(request, data: NSMutableData(data: payload), bytesTransferred: &sent, completionTimeout: 2)
    }

    func drain() {
        let start = Date.now
        var total = 0
        while Date.now.timeIntervalSince(start) < 20, let buffer = NSMutableData(length: 1 << 20) {
            var received = 0
            do { try input.__sendIORequest(with: buffer, bytesTransferred: &received, completionTimeout: 1) } catch {
                total += received
                if received > 0 { continue }
                break
            }
            total += received
        }
        Logger(subsystem: "app.glassmtp", category: "phone").notice("Discarded \(total) leftover bytes in \(Date.now.timeIntervalSince(start)) s")
    }

    /// Restarts the USB connection, like pulling the cable and plugging it back in. MTP's own reset request
    /// doesn't free a Samsung S23 Ultra that is stuck. At most once a minute, so it can't get in the way of unlocking.
    func reset() {
        guard Self.lastReset.withLock({ last in
            guard Date.now.timeIntervalSince(last[serial] ?? .distantPast) > 60 else { return false }
            last[serial] = .now
            return true
        }) else { return }
        let log = Logger(subsystem: "app.glassmtp", category: "phone")
        var service = interface.ioService, parents: [io_service_t] = []
        defer { parents.forEach { IOObjectRelease($0) } }
        while IOObjectConformsTo(service, "IOUSBHostDevice") == 0 {
            var parent: io_service_t = 0
            guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS else { return }
            parents.append(parent)
            service = parent
        }
        do {
            let device = try IOUSBHostDevice(__ioService: service, options: [], queue: nil, interestHandler: nil)
            defer { device.destroy() }
            try device.reset()
            log.notice("Restarted the USB connection")
        } catch { log.notice("Couldn't restart the USB connection: \(error.localizedDescription, privacy: .public)") }
    }

    func close() { interface.destroy() }
}

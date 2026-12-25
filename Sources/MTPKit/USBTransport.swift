import Foundation
import IOKit
import IOUSBHost

/// MTP over a real cable, using Apple's user-space USB framework. No kernel extension, no libusb.
///
/// `@unchecked`: the pipes are only used from `MTPDevice`'s queue, except the event pipe, which
/// runs on the interface's own queue. IOUSBHost allows both.
public final class USBTransport: MTPTransport, @unchecked Sendable {
    public let packetSize: Int
    public let events: AsyncStream<Data>

    private let interface: IOUSBHostInterface
    private let input: IOUSBHostPipe
    private let output: IOUSBHostPipe
    private let interrupt: IOUSBHostPipe?
    private let eventSink: AsyncStream<Data>.Continuation

    /// Blocks for up to a few seconds while other programs let go of the phone.
    public init(_ phone: USBPhone) throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(phone.id))
        guard service != 0 else { throw MTPError.disconnected }
        defer { IOObjectRelease(service) }
        interface = try Self.claim(service)

        var input: IOUSBHostPipe?, output: IOUSBHostPipe?, interrupt: IOUSBHostPipe?
        var packetSize = 512
        do {
            let configuration = interface.configurationDescriptor, descriptor = interface.interfaceDescriptor
            var current: UnsafePointer<IOUSBDescriptorHeader>?
            while let endpoint = IOUSBGetNextEndpointDescriptor(configuration, descriptor, current) {
                current = UnsafeRawPointer(endpoint).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
                let address = Int(IOUSBGetEndpointAddress(endpoint)), isInput = address & 0x80 != 0
                switch IOUSBGetEndpointType(endpoint) {
                case 2 where isInput: input = try interface.copyPipe(withAddress: address)
                case 2:
                    output = try interface.copyPipe(withAddress: address)
                    packetSize = Int(endpoint.pointee.wMaxPacketSize & 0x7FF)
                case 3 where isInput: interrupt = try interface.copyPipe(withAddress: address)
                default: break
                }
            }
        } catch {
            interface.destroy()
            throw Self.translate(error)
        }
        guard let input, let output, packetSize > 0 else {
            interface.destroy()
            throw MTPError.unsupported
        }
        (self.input, self.output, self.interrupt, self.packetSize) = (input, output, interrupt, packetSize)
        (events, eventSink) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(64))
        listen()
    }

    deinit { close() }

    // MARK: - Claiming the interface

    /// macOS starts these when it sees a camera-like device, which includes every Android phone,
    /// and they hold the interface. launchd restarts them when they are next needed.
    private static let cameraDaemons = ["/usr/libexec/ptpcamerad", "/mscamerad-xpc.xpc/"]

    /// IOUSBHost reports "internal error" for any failed open, so the registry decides whether
    /// somebody else has the phone, not the error code.
    private static func claim(_ service: io_service_t) throws -> IOUSBHostInterface {
        var failure = MTPError.inUse(by: nil)
        for _ in 0..<25 {
            do {
                return try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
            } catch {
                failure = translate(error)
                if failure == .disconnected { throw failure }
            }
            if let (pid, name) = currentOwner(of: service) {
                failure = .inUse(by: name)
                if isCameraDaemon(pid) { kill(pid, SIGKILL) }
            }
            Thread.sleep(forTimeInterval: 0.12)
        }
        throw failure
    }

    /// The kernel records the owner as `pid 123, name`, on the interface or on the whole device.
    private static func currentOwner(of service: io_service_t) -> (pid_t, String)? {
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        guard let text = IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, "UsbExclusiveOwner" as CFString, kCFAllocatorDefault, options) as? String
        else { return nil }
        return parseOwner(text)
    }

    static func parseOwner(_ text: String) -> (pid_t, String)? {
        let parts = text.split(separator: ",", maxSplits: 1)
        guard parts.count == 2, parts[0].hasPrefix("pid "), let pid = pid_t(parts[0].dropFirst(4)), pid > 1 else { return nil }
        return (pid, parts[1].trimmingCharacters(in: .whitespaces))
    }

    /// Checks the path, not the name, so nothing else can be killed by mistake.
    private static func isCameraDaemon(_ pid: pid_t) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return false }
        let path = String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
        return path == cameraDaemons[0] || (path.hasPrefix("/System/") && path.contains(cameraDaemons[1]))
    }

    // MARK: - Pipes

    public func write(_ data: Data, timeout: TimeInterval) throws {
        var sent = 0
        do {
            try output.__sendIORequest(with: data.isEmpty ? nil : NSMutableData(data: data), bytesTransferred: &sent, completionTimeout: timeout)
        } catch { throw Self.translate(error) }
        guard sent == data.count else { throw MTPError.usb(kIOReturnUnderrun) }
    }

    public func read(_ count: Int, timeout: TimeInterval) throws -> Data {
        guard let buffer = NSMutableData(length: count) else { throw MTPError.usb(kIOReturnNoMemory) }
        var received = 0
        do {
            try input.__sendIORequest(with: buffer, bytesTransferred: &received, completionTimeout: timeout)
        } catch { throw Self.translate(error) }
        return Data(bytes: buffer.bytes, count: min(received, count))
    }

    /// Unread events pile up on the phone and can block its MTP service, so this always runs.
    private func listen() {
        guard let interrupt else { return eventSink.finish() }
        let size = Int(interrupt.descriptors.pointee.descriptor.wMaxPacketSize & 0x7FF)
        guard let buffer = NSMutableData(length: max(size, 1)) else { return eventSink.finish() }
        nonisolated(unsafe) let shared = buffer
        do {
            try interrupt.enqueueIORequest(with: buffer, completionTimeout: 0) { [weak self] status, count in
                guard let self else { return }
                guard status == kIOReturnSuccess else { return self.eventSink.finish() }
                self.eventSink.yield(Data(bytes: shared.bytes, count: min(count, shared.length)))
                self.listen()
            }
        } catch { eventSink.finish() }
    }

    // MARK: - Still Image class requests

    private func control(_ request: UInt8, isInput: Bool, data: NSMutableData?) throws -> Int {
        let setup = IOUSBDeviceRequest(
            bmRequestType: isInput ? 0xA1 : 0x21, bRequest: request, wValue: 0,
            wIndex: UInt16(interface.interfaceDescriptor.pointee.bInterfaceNumber), wLength: UInt16(data?.length ?? 0))
        var count = 0
        do {
            try interface.__send(setup, data: data, bytesTransferred: &count, completionTimeout: 2)
        } catch { throw Self.translate(error) }
        return count
    }

    public func cancel(transaction: UInt32) throws {
        var w = Writer()
        w.u16(0x4001)
        w.u32(transaction)
        _ = try control(0x64, isInput: false, data: NSMutableData(data: w.data))
    }

    public func isReady() throws -> Bool {
        let buffer = NSMutableData(length: 32)!
        let count = try control(0x67, isInput: true, data: buffer)
        var r = Reader(Data(bytes: buffer.bytes, count: min(count, 32)))
        try r.skip(2)
        return try r.u16() == ResponseCode.ok
    }

    public func reset() {
        _ = try? control(0x66, isInput: false, data: nil)
        try? input.clearStall()
        try? output.clearStall()
    }

    public func close() {
        eventSink.finish()
        interface.destroy()
    }

    private static func translate(_ error: any Error) -> MTPError {
        if let error = error as? MTPError { return error }
        // IOReturn values that Swift doesn't import, because they are defined by macros.
        switch UInt32(truncatingIfNeeded: (error as NSError).code) {
        case 0xE000_02C5, 0xE000_02D5: return .inUse(by: nil) // ExclusiveAccess, Busy
        case 0xE000_02D6, 0xE000_4051: return .timeout
        case 0xE000_404F: return .stalled
        // NoDevice, NotAttached, NotOpen, Aborted, Offline
        case 0xE000_02C0, 0xE000_02D9, 0xE000_02CD, 0xE000_02EB, 0xE000_02D7: return .disconnected
        case let code: return .usb(Int32(bitPattern: code))
        }
    }
}

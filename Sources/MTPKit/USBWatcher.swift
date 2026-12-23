import Foundation
import IOKit

/// A phone on the bus with a usable MTP interface. Nothing is opened yet.
public struct USBPhone: Identifiable, Hashable, Sendable {
    /// Registry ID of the interface. A replugged phone gets a new one.
    public let id: UInt64
    public let name: String

    public init(id: UInt64, name: String) {
        self.id = id
        self.name = name
    }
}

public struct USBSnapshot: Equatable, Sendable {
    public var phones: [USBPhone] = []
    /// Android phones that are connected but don't offer file transfer.
    public var withoutFileTransfer: [String] = []
}

/// Reports phones as they come and go. Uses kernel notifications, so there is no polling.
@MainActor
public final class USBWatcher {
    private let port: IONotificationPortRef
    private var iterators: [io_iterator_t] = []
    private var pending: Task<Void, Never>?
    private let onChange: @MainActor (USBSnapshot) -> Void

    public init(onChange: @escaping @MainActor (USBSnapshot) -> Void) {
        self.onChange = onChange
        port = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(port, .main)

        // The watcher lives as long as the app, so an unretained reference is safe.
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { context, iterator in
            USBWatcher.empty(iterator)
            let watcher = Unmanaged<USBWatcher>.fromOpaque(context!).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.rescanSoon() }
        }
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(
                port, type, IOServiceMatching("IOUSBHostInterface"), callback, context, &iterator)
            guard result == KERN_SUCCESS else { continue }
            Self.empty(iterator) // Notifications only start once this has been emptied.
            iterators.append(iterator)
        }
        onChange(Self.snapshot())
    }

    /// Plugging in one phone announces several interfaces, so wait for things to settle.
    private func rescanSoon() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { onChange(Self.snapshot()) }
        }
    }

    private nonisolated static func empty(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
    }

    public nonisolated static func snapshot() -> USBSnapshot {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator) == KERN_SUCCESS
        else { return USBSnapshot() }
        defer { IOObjectRelease(iterator) }

        var interfaces: [(id: UInt64, properties: [String: Any])] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            var properties: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let properties = properties?.takeRetainedValue() as? [String: Any]
            else { continue }
            interfaces.append((id, properties))
        }
        return classify(interfaces)
    }

    /// Separate from the registry so it can be tested.
    nonisolated static func classify(_ interfaces: [(id: UInt64, properties: [String: Any])]) -> USBSnapshot {
        var snapshot = USBSnapshot()
        var adbOnly: [Int: String] = [:]
        for (id, properties) in interfaces {
            func number(_ key: String) -> Int { (properties[key] as? NSNumber)?.intValue ?? -1 }
            // iPhones also offer a camera interface. Photos handles those.
            guard number("idVendor") != 0x05AC else { continue }
            let name = (properties["USB Product Name"] as? String)?
                .replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = name.isEmpty ? "Android phone" : name
            let interfaceName = (properties["kUSBString"] ?? properties["USB Interface Name"]) as? String ?? ""

            switch (number("bInterfaceClass"), number("bInterfaceSubClass"), number("bInterfaceProtocol")) {
            case (6, 1, 1): // Still Image, what current Android uses
                snapshot.phones.append(USBPhone(id: id, name: label))
            case (0xFF, _, _) where interfaceName.uppercased().contains("MTP"): // older phones
                snapshot.phones.append(USBPhone(id: id, name: label))
            case (0xFF, 0x42, 1): // USB debugging
                adbOnly[number("locationID")] = label
            default: break
            }
        }
        // A phone with debugging on shows both. Only mention those without file transfer.
        for (id, properties) in interfaces where snapshot.phones.contains(where: { $0.id == id }) {
            adbOnly[(properties["locationID"] as? NSNumber)?.intValue ?? -1] = nil
        }
        snapshot.withoutFileTransfer = adbOnly.values.sorted()
        return snapshot
    }
}

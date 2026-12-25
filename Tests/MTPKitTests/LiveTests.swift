import Foundation
import Testing
@testable import MTPKit

/// Runs against a real phone: FERRY_LIVE=1 swift test --filter LiveTests
///
/// Only touches a folder it creates itself, and removes it at the end.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["FERRY_LIVE"] != nil), .serialized)
struct LiveTests {
    @Test func realPhone() async throws {
        let clock = ContinuousClock()
        func timed<T>(_ what: String, _ bytes: Int = 0, _ body: () async throws -> T) async throws -> T {
            let start = clock.now
            let result = try await body()
            let seconds = (clock.now - start) / .seconds(1)
            let rate = bytes > 0 ? String(format: ", %.1f MB/s", Double(bytes) / seconds / 1e6) : ""
            print(String(format: "LIVE %@: %.2fs%@", what, seconds, rate))
            return result
        }

        let usb = try #require(USBWatcher.snapshot().phones.first, "No phone in file transfer mode")
        let device = try await timed("connect to \(usb.name)") { try await MTPDevice.connect(try USBTransport(usb)) }
        let storage = try #require(try await device.storages().first, "The phone is locked or not sharing storage")
        print("LIVE name \(await device.name), storage \(storage.name), free \(storage.free / 1_000_000_000) GB")

        let top = MTPLocation(storage: storage.id)
        let items = try await timed("list top level") { try await device.list(top) }
        if let dcim = items.first(where: { $0.name == "DCIM" }) {
            for folder in try await device.list(MTPLocation(storage: storage.id, folder: dcim.id)) where folder.isFolder {
                let files = try await timed("list one DCIM folder") {
                    try await device.list(MTPLocation(storage: storage.id, folder: folder.id))
                }
                print("LIVE   \(files.count) items, \(files.count { $0.modified == nil }) without a date")
            }
        }

        let bench = try Bench()
        let folder = try await device.createFolder("ferry-test-\(UUID().uuidString.prefix(8))", in: top)
        let place = MTPLocation(storage: storage.id, folder: folder)
        do {
            // Packet and request edges for USB 2 and USB 3, plus one file big enough to time.
            let sizes = [0, 1, 500, 512, 1012, 1024, 16372, 16384, MTPDevice.requestSize - 12, MTPDevice.requestSize, 60_000_000]
            let urls = try sizes.map { try bench.file("up/\($0).bin", on: bench.mac, bytes($0)) }
            let total = sizes.reduce(0, +)
            let up = try await timed("upload", total) { try await device.upload(urls, to: place, policy: .skip, report: quiet) }
            #expect(up.isEmpty, "\(up)")
            let sent = try await device.list(place)
            #expect(Set(sent.map(\.size)) == Set(sizes.map(Int64.init)))
            let back = bench.base.appending(path: "back")
            try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
            let down = try await timed("download", total) { try await device.download(sent, into: back, report: quiet) }
            #expect(down.isEmpty, "\(down)")
            for size in sizes { #expect(try Data(contentsOf: back.appending(path: "\(size).bin")) == bytes(size), "\(size)") }

            // Replace goes through delete and rename.
            let new = try bench.file("new/512.bin", on: bench.mac, bytes(999))
            #expect(try await device.upload([new], to: place, policy: .replace, report: quiet).isEmpty)
            #expect(try await device.list(place).first { $0.name == "512.bin" }?.size == 999)

            // Stop an upload halfway, then check the phone still answers.
            let big = urls.last!
            let other = try await device.createFolder("cancel", in: place)
            let inside = MTPLocation(storage: storage.id, folder: other)
            let task = Task { try await device.upload([big], to: inside, policy: .skip, report: quiet) }
            try await Task.sleep(for: .milliseconds(500))
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
            let left = try await timed("list after cancel") { try await device.list(inside) }
            #expect(left.isEmpty, "\(left)")
        } catch {
            try? await device.delete(folder)
            await device.close()
            throw error
        }
        try await device.delete(folder)
        #expect(try await !device.list(top).contains { $0.id == folder })
        await device.close()
    }
}

import Foundation
import os
import Testing
@testable import MTPKit

/// A phone and a Mac folder, both on disk, removed when the test ends.
final class Bench: Sendable {
    let base = FileManager.default.temporaryDirectory.appending(path: "ferry-\(UUID().uuidString)")
    let phoneDisk: URL, mac: URL
    let phone: SimulatedPhone

    init(packetSize: Int = 512) throws {
        phoneDisk = base.appending(path: "phone")
        mac = base.appending(path: "mac")
        for url in [phoneDisk, mac] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        phone = SimulatedPhone(root: phoneDisk, packetSize: packetSize)
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    func connect() async throws -> MTPDevice { try await MTPDevice.connect(phone) }

    @discardableResult
    func file(_ path: String, on side: URL, _ data: Data) throws -> URL {
        let url = side.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    func names(_ side: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: side.path).sorted() }
}

func bytes(_ count: Int) -> Data {
    // A 65,521-byte block, seeded by size. Its prime length means a lost or repeated packet never lines up.
    var state: UInt32 = 0x9E37_79B9 &+ UInt32(count)
    let block = Data((0..<min(count, 65_521)).map { _ in state = state &* 1_664_525 &+ 1_013_904_223; return UInt8(state >> 24) })
    var data = Data(capacity: count + block.count)
    while data.count < count { data.append(block) }
    return data.prefix(count)
}

let root = MTPLocation(storage: SimulatedPhone.storageID)
let quiet: TransferReport = { _ in }

@Suite struct DeviceTests {
    @Test func connectsAndReadsStorage() async throws {
        let bench = try Bench(), device = try await bench.connect()
        #expect(await device.name == "Pixel 9")
        let storage = try #require(try await device.storages().first)
        #expect(storage.name == "Internal shared storage" && !storage.isReadOnly && storage.capacity == 128_000_000_000)
    }

    @Test func survivesLeftoversFromACrashedApp() async throws {
        let bench = try Bench()
        _ = try await bench.connect() // Leaves the session open on the phone.
        bench.phone.leaveStaleData()
        let device = try await bench.connect()
        #expect(try await device.storages().count == 1)
    }

    @Test func lockedPhoneHasNoStorageUntilUnlocked() async throws {
        let bench = try Bench()
        bench.phone.isLocked = true
        let device = try await bench.connect()
        #expect(try await device.storages().isEmpty)
        var events = device.events.makeAsyncIterator()
        bench.phone.unlock()
        guard case .storagesChanged? = await events.next() else { Issue.record("no event"); return }
        #expect(try await device.storages().count == 1)
    }

    /// Every way of listing must agree.
    @Test(arguments: [true, false]) func listsFolders(bulk: Bool) async throws {
        let bench = try Bench()
        bench.phone.supportsBulkListing = bulk
        for i in 0..<40 { try bench.file("DCIM/IMG_\(i).jpg", on: bench.phoneDisk, bytes(i)) }
        try FileManager.default.createDirectory(at: bench.phoneDisk.appending(path: "DCIM/Camera"), withIntermediateDirectories: true)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: bench.phoneDisk.appending(path: "DCIM/IMG_7.jpg").path)

        let device = try await bench.connect()
        let dcim = try #require(try await device.list(root).first)
        #expect(dcim.isFolder && dcim.name == "DCIM")
        let items = try await device.list(MTPLocation(storage: root.storage, folder: dcim.id))
        #expect(items.count == 41)
        #expect(items.first { $0.name == "Camera" }?.isFolder == true)
        let seven = try #require(items.first { $0.name == "IMG_7.jpg" })
        #expect(seven.size == 7 && seven.modified == date)
        #expect(bench.phone.commands.filter { $0 == Op.getObjectInfo.rawValue }.count == (bulk ? 1 : 42))
    }

    /// Sizes chosen around packet, request and chunk edges, where MTP implementations break.
    @Test(arguments: [512, 1024]) func roundTripsEverySizeAtTheEdges(packet: Int) async throws {
        let bench = try Bench(packetSize: packet), device = try await bench.connect()
        let edges = [0, 1, packet - 13, packet - 12, packet - 11, packet, 16384 - 12, 16384,
                     MTPDevice.requestSize - 12, MTPDevice.requestSize, 2 * MTPDevice.requestSize - 12,
                     MTPDevice.downloadChunk - 12, MTPDevice.downloadChunk, MTPDevice.downloadChunk + 1]
        let urls = try edges.map { try bench.file("up/\($0).bin", on: bench.mac, bytes($0)) }
        #expect(try await device.upload(urls, to: root, policy: .skip, report: quiet).isEmpty)
        #expect(!bench.phone.isDead)
        let back = bench.mac.appending(path: "back")
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
        #expect(try await device.download(device.list(root), into: back, report: quiet).isEmpty)
        for size in edges {
            #expect(try Data(contentsOf: bench.phoneDisk.appending(path: "\(size).bin")) == bytes(size), "upload \(size)")
            #expect(try Data(contentsOf: back.appending(path: "\(size).bin")) == bytes(size), "download \(size)")
        }
    }

    enum Quirk: CaseIterable { case noPartialReads, noFinalEmptyPacket, separateHeader, unknownLength }

    @Test(arguments: Quirk.allCases) func downloadsFromOddPhones(quirk: Quirk) async throws {
        let bench = try Bench()
        switch quirk {
        case .noPartialReads: bench.phone.supportsPartialReads = false
        case .noFinalEmptyPacket: bench.phone.omitsFinalEmptyPacket = true
        case .separateHeader: bench.phone.sendsHeaderSeparately = true
        case .unknownLength: bench.phone.supportsPartialReads = false // The length is hidden below, after listing.
        }
        let sizes = [0, 100, 500, 512, 3_000_000, MTPDevice.requestSize - 12]
        for size in sizes { try bench.file("\(size).bin", on: bench.phoneDisk, bytes(size)) }
        let device = try await bench.connect()
        let files = try await device.list(root)
        bench.phone.hidesLength = quirk == .unknownLength
        #expect(try await device.download(files, into: bench.mac, report: quiet).isEmpty)
        for size in sizes { #expect(try Data(contentsOf: bench.mac.appending(path: "\(size).bin")) == bytes(size), "\(size)") }
    }

    @Test func handlesFilesOverFourGigabytes() async throws {
        let bench = try Bench(packetSize: 1024), device = try await bench.connect()
        let size: UInt64 = 1 << 32 + 4096 - 12 // Also ends exactly on a packet edge.
        let url = bench.mac.appending(path: "movie.mkv")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: size) // Sparse, so it takes no real space here.
        try file.seek(toOffset: size - 5)
        try file.write(contentsOf: Data("tail!".utf8))
        try file.close()

        #expect(try await device.upload([url], to: root, policy: .skip, report: quiet).isEmpty)
        let object = try #require(try await device.list(root).first)
        #expect(object.size == Int64(size))
        try FileManager.default.removeItem(at: url)
        #expect(try await device.download(object, to: url, report: quiet).isEmpty)
        let copy = try FileHandle(forReadingFrom: url)
        #expect(try copy.seekToEnd() == size)
        try copy.seek(toOffset: size - 5)
        #expect(try copy.readToEnd() == Data("tail!".utf8))
    }

    @Test func retriesDownloadsAfterAGlitch() async throws {
        let bench = try Bench()
        try bench.file("a.bin", on: bench.phoneDisk, bytes(9_000_000))
        let device = try await bench.connect()
        let object = try #require(try await device.list(root).first)
        bench.phone.readFaults = [.usb(-1), .timeout]
        #expect(try await device.download(object, to: bench.mac.appending(path: "a.bin"), report: quiet).isEmpty)
        #expect(try Data(contentsOf: bench.mac.appending(path: "a.bin")) == bytes(9_000_000))
    }

    @Test func unpluggingLeavesNoPartialFile() async throws {
        let bench = try Bench()
        try bench.file("a.bin", on: bench.phoneDisk, bytes(9_000_000))
        let device = try await bench.connect()
        let object = try #require(try await device.list(root).first)
        await #expect(throws: MTPError.disconnected) {
            _ = try await device.download(object, to: bench.mac.appending(path: "a.bin")) { update in
                if case .moved = update { bench.phone.readFaults = [.disconnected] }
            }
        }
        #expect(try bench.names(bench.mac).isEmpty)
    }

    @Test(arguments: [true, false]) func cancellingLeavesThePhoneUsable(uploading: Bool) async throws {
        let bench = try Bench(), device = try await bench.connect()
        let source = try bench.file("big.bin", on: uploading ? bench.mac.appending(path: "in") : bench.phoneDisk, bytes(20_000_000))
        let objects = try await device.list(root)
        let running = OSAllocatedUnfairLock<Task<Void, any Error>?>(initialState: nil)
        let stop: TransferReport = { update in
            if case .moved = update { running.withLock { $0?.cancel() } }
        }
        let task = Task {
            while running.withLock({ $0 == nil }) { await Task.yield() }
            _ = uploading
                ? try await device.upload([source], to: root, policy: .skip, report: stop)
                : try await device.download(objects, into: bench.mac, report: stop)
        }
        running.withLock { $0 = task }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try bench.names(uploading ? bench.phoneDisk : bench.mac).isEmpty)
        #expect(try await device.storages().count == 1)
        #expect(!bench.phone.isDead)
    }

    @Test func copiesFolderTreesBothWays() async throws {
        let bench = try Bench(), device = try await bench.connect()
        let trip = bench.mac.appending(path: "Trip")
        try bench.file("Trip/a.txt", on: bench.mac, Data("a".utf8))
        try bench.file("Trip/Day 1/b.txt", on: bench.mac, Data("b".utf8))
        try bench.file("Trip/.DS_Store", on: bench.mac, Data("x".utf8))
        try FileManager.default.createDirectory(at: trip.appending(path: "Empty"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: trip.appending(path: "loop"), withDestinationURL: trip)

        let failures = try await device.upload([trip], to: root, policy: .skip, report: quiet)
        #expect(failures.map(\.name) == ["loop"])
        #expect(try bench.names(bench.phoneDisk.appending(path: "Trip")) == ["Day 1", "Empty", "a.txt"])

        #expect(try await device.download(device.list(root), into: bench.mac, report: quiet).isEmpty)
        let copy = bench.mac.appending(path: "Trip 2") // "Trip" was taken.
        #expect(try bench.names(copy) == ["Day 1", "Empty", "a.txt"])
        #expect(try String(contentsOf: copy.appending(path: "Day 1/b.txt"), encoding: .utf8) == "b")
    }

    @Test func conflictPolicies() async throws {
        let bench = try Bench(), device = try await bench.connect()
        try bench.file("Docs/note.txt", on: bench.phoneDisk, Data("old".utf8))
        try bench.file("Docs/keep.txt", on: bench.phoneDisk, Data("keep".utf8))
        let docs = bench.mac.appending(path: "Docs"), onPhone = bench.phoneDisk.appending(path: "Docs")
        try bench.file("Docs/NOTE.txt", on: bench.mac, Data("new".utf8)) // Same file: Android ignores case.
        func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

        #expect(try await device.conflicts([docs], at: root) == ["Docs"])
        _ = try await device.upload([docs], to: root, policy: .skip, report: quiet)
        #expect(try text(onPhone.appending(path: "note.txt")) == "old")

        #expect(try await device.upload([docs], to: root, policy: .keepBoth, report: quiet).isEmpty)
        #expect(try bench.names(bench.phoneDisk) == ["Docs", "Docs 2"])

        #expect(try await device.upload([docs], to: root, policy: .replace, report: quiet).isEmpty)
        #expect(try text(onPhone.appending(path: "NOTE.txt")) == "new")
        #expect(try bench.names(onPhone) == ["NOTE.txt", "keep.txt"])
    }

    @Test func failedReplaceKeepsTheOldFile() async throws {
        let bench = try Bench(), device = try await bench.connect()
        try bench.file("a.txt", on: bench.phoneDisk, Data("old".utf8))
        let new = try bench.file("a.txt", on: bench.mac, bytes(3_000_000))
        bench.phone.rejectsUploadData = true
        await #expect(throws: MTPError.response(ResponseCode.storeFull)) {
            _ = try await device.upload([new], to: root, policy: .replace, report: quiet)
        }
        #expect(try bench.names(bench.phoneDisk) == ["a.txt"])
        #expect(try Data(contentsOf: bench.phoneDisk.appending(path: "a.txt")) == Data("old".utf8))
    }

    @Test func refusesUploadsThatCannotFit() async throws {
        let bench = try Bench(), device = try await bench.connect()
        bench.phone.free = 10
        let url = try bench.file("a.bin", on: bench.mac, bytes(11))
        await #expect(throws: MTPError.notEnoughSpace(needed: 11, available: 10)) {
            _ = try await device.upload([url], to: root, policy: .replace, report: quiet)
        }
    }

    /// Uses a tiny disk image, so both the check up front and really running out are covered.
    @Test func fullMacDisk() async throws {
        let bench = try Bench(), image = bench.base.appending(path: "small.dmg"), disk = bench.base.appending(path: "disk")
        func hdiutil(_ arguments: String...) throws {
            let process = try Process.run(URL(filePath: "/usr/bin/hdiutil"), arguments: arguments + ["-quiet"])
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        try hdiutil("create", "-size", "4m", "-fs", "HFS+", "-volname", "FerryTest", image.path)
        try hdiutil("attach", "-nobrowse", "-mountpoint", disk.path, image.path)
        defer { try? hdiutil("detach", "-force", disk.path) }

        try bench.file("a.bin", on: bench.phoneDisk, bytes(9_000_000))
        let device = try await bench.connect()
        let object = try #require(try await device.list(root).first)
        await #expect { _ = try await device.download([object], into: disk, report: quiet) } throws: {
            if case MTPError.macFull(9_000_000, _) = $0 { true } else { false }
        }
        // The disk fills up after the check.
        try bench.file("a.bin", on: bench.phoneDisk, bytes(2_000_000))
        let small = try #require(try await device.list(root).first)
        // Ends the whole copy, where most errors only skip one file.
        await #expect(throws: (any Error).self) {
            _ = try await device.download([small], into: disk) { update in
                guard case .started = update else { return }
                for i in 0... { // Until it no longer fits.
                    do { try Data(count: 250_000).write(to: disk.appending(path: "filler\(i)")) } catch { break }
                }
            }
        }
        #expect(try bench.names(disk).allSatisfy { !$0.hasSuffix("partial") && $0 != "a.bin" })
    }

    @Test func hostileNamesStayInsideTheDestination() async throws {
        let bench = try Bench()
        try bench.file("evil", on: bench.phoneDisk, Data("x".utf8))
        bench.phone.fakeNames = ["evil": "../../escaped"]
        let device = try await bench.connect()
        let destination = bench.mac.appending(path: "inner/deep")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        #expect(try await device.download(device.list(root), into: destination, report: quiet).isEmpty)
        #expect(try bench.names(destination) == [".._.._escaped"])
        #expect(try bench.names(bench.mac) == ["inner"])
    }

    @Test func renamesCreatesAndDeletes() async throws {
        let bench = try Bench(), device = try await bench.connect()
        let folder = try await device.createFolder("Neu", in: root)
        try await device.rename(folder, to: "New")
        #expect(try bench.names(bench.phoneDisk) == ["New"])
        await #expect(throws: MTPError.invalidName) { try await device.rename(folder, to: "a/b") }
        try await device.delete(folder)
        #expect(try bench.names(bench.phoneDisk).isEmpty)
    }

    @Test func progressAddsUp() async throws {
        let bench = try Bench(), device = try await bench.connect()
        let urls = try (0..<5).map { try bench.file("\($0).bin", on: bench.mac, bytes(700_000 * $0)) }
        let seen = OSAllocatedUnfairLock(initialState: (planned: Int64(0), moved: Int64(0), files: 0))
        _ = try await device.upload(urls, to: root, policy: .skip) { update in
            seen.withLock {
                switch update {
                case .planned(_, let bytes): $0.planned = bytes
                case .moved(let count): $0.moved += count
                case .finishedFile: $0.files += 1
                case .started: break
                }
            }
        }
        let total = seen.withLock { $0 }
        #expect(total.planned == 7_000_000 && total.moved == total.planned && total.files == 5)
    }
}

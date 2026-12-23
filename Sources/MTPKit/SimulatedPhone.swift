#if DEBUG
import Foundation

/// An Android phone made of a folder on disk, for tests and `Ferry --demo`.
///
/// It copies the packet rules of Android's `MtpServer` and `MtpFfsHandle`, including the ones that
/// make a phone hang: a missing zero-length packet means no reply, an extra one ends the service.
public final class SimulatedPhone: MTPTransport, @unchecked Sendable {
    public let packetSize: Int
    public let events: AsyncStream<Data>
    private let eventSink: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private let root: URL

    // Things a test can change.
    public var isLocked = false
    public var bytesPerSecond: Double?
    public var free: Int64 = 80_000_000_000
    var supportsPartialReads = true
    var supportsBulkListing = true
    var omitsFinalEmptyPacket = false
    var sendsHeaderSeparately = false
    var hidesLength = false
    /// Errors thrown by the next reads, one each.
    var readFaults: [MTPError] = []
    var fakeNames: [String: String] = [:]
    var rejectsUploadData = false
    private(set) var commands: [UInt16] = []
    private(set) var isDead = false

    private enum State {
        case command
        case data(Op, [UInt32], UInt32)
        case file(UInt32, Incoming)
    }
    private struct Incoming {
        var handle: FileHandle
        var url: URL
        var declared: UInt32
        var date: Date?
        var received: Int64 = 0
    }

    private var state = State.command
    private var buffer = Data()
    private var outbox: [Data] = []
    private var handles: [UInt32: String] = [:]
    private var ids: [String: UInt32] = [:]
    private var announced: (url: URL, size: UInt32, date: Date?)?
    private var sessionOpen = false
    static let storageID: UInt32 = 0x0001_0001

    public init(root: URL, packetSize: Int = 512) {
        self.root = root.resolvingSymlinksInPath()
        self.packetSize = packetSize
        (events, eventSink) = AsyncStream.makeStream()
    }

    /// A phone with believable contents, for looking at the app without one.
    public static func demo() throws -> SimulatedPhone {
        let root = FileManager.default.temporaryDirectory.appending(path: "Ferry Demo Phone")
        try? FileManager.default.removeItem(at: root)
        func add(_ path: String, _ size: Int, daysAgo: Double = 1) throws {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: size).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -daysAgo * 86_400)], ofItemAtPath: url.path)
        }
        for i in 1...240 { try add("DCIM/Camera/PXL_\(20_261_000 + i).jpg", 40_000 + i * 731, daysAgo: Double(i)) }
        try add("DCIM/Camera/PXL_20261200.mp4", 180_000_000)
        try add("DCIM/Screenshots/Screenshot_1.png", 90_000)
        try add("Download/Boarding pass.pdf", 210_000, daysAgo: 3)
        try add("Download/app-release.apk", 24_000_000, daysAgo: 8)
        try add("Documents/Notes.txt", 1_200, daysAgo: 20)
        for folder in ["Music", "Movies", "Android"] {
            try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        try add("readme.txt", 300, daysAgo: 100)
        let phone = SimulatedPhone(root: root)
        phone.bytesPerSecond = 20_000_000
        return phone
    }

    public func unlock() {
        lock.withLock { isLocked = false }
        eventSink.yield(container(.event, code: EventCode.storeAdded, transaction: 0, parameters: [Self.storageID]))
    }

    public func announceChange() {
        eventSink.yield(container(.event, code: EventCode.objectAdded, transaction: 0, parameters: [1]))
    }

    /// Leaves junk in the pipe, as an app that crashed mid-transfer would.
    func leaveStaleData() { outbox = [Data(repeating: 0xAB, count: 5000)] }

    // MARK: - Transport

    public func write(_ data: Data, timeout: TimeInterval) throws {
        throttle(data.count)
        try lock.withLock {
            guard !isDead else { throw MTPError.timeout }
            let ends = data.count % packetSize != 0 || data.isEmpty
            switch state {
            case .command:
                guard ends, let header = try? Header(data), header.kind == .command else {
                    isDead = true // MtpServer::run leaves its loop on a bad command.
                    return
                }
                var r = Reader(data.dropFirst(Header.size))
                let parameters = try (0..<r.remaining / 4).map { _ in try r.u32() }
                begin(header, parameters)
            case .data(let op, let parameters, let id):
                buffer.append(data)
                guard ends else { return }
                let payload = buffer.dropFirst(Header.size)
                buffer = Data()
                state = .command
                respond(id) { try self.finish(op, parameters, payload) }
            case .file(let id, var incoming):
                if rejectsUploadData {
                    rejectsUploadData = false
                    discard(incoming)
                    state = .command
                    outbox.append(container(.response, code: ResponseCode.storeFull, transaction: id, parameters: []))
                    throw MTPError.stalled
                }
                try incoming.handle.write(contentsOf: incoming.received == 0 ? data.dropFirst(Header.size) : data)
                incoming.received += Int64(data.count)
                state = .file(id, incoming)
                let total = Int64(incoming.declared) + Int64(Header.size)
                if incoming.declared == .max {
                    if ends { complete(incoming, id) }
                } else if incoming.received == total {
                    // Exactly full last packet: MtpFfsHandle waits for the empty one.
                    if total % Int64(packetSize) != 0 || data.isEmpty { complete(incoming, id) }
                } else if incoming.received > total || ends {
                    discard(incoming)
                    state = .command
                    outbox.append(container(.response, code: ResponseCode.generalError, transaction: id, parameters: []))
                }
            }
        }
    }

    public func read(_ count: Int, timeout: TimeInterval) throws -> Data {
        let data = try lock.withLock {
            guard count > 0, count % packetSize == 0 else { throw MTPError.usb(kIOReturnOverrun) }
            if !readFaults.isEmpty { throw readFaults.removeFirst() }
            var result = Data()
            while result.count < count {
                guard let next = outbox.first else { throw MTPError.timeout } // Real hardware would keep waiting.
                let piece = next.prefix(count - result.count)
                result.append(piece)
                if piece.count < next.count {
                    outbox[0] = next.dropFirst(piece.count)
                } else {
                    outbox.removeFirst()
                    if next.count % packetSize != 0 || next.isEmpty { break }
                }
            }
            return result
        }
        throttle(data.count)
        return data
    }

    public func cancel(transaction: UInt32) throws {
        lock.withLock {
            if case .file(_, let incoming) = state { discard(incoming) }
            state = .command
            buffer = Data()
            outbox = []
        }
    }

    public func isReady() throws -> Bool { true }
    public func reset() {
        lock.withLock {
            guard case .command = state else { return }
            // Whatever was already queued stays in the pipe.
        }
    }
    public func close() { eventSink.finish() }

    private func throttle(_ count: Int) {
        if let bytesPerSecond { Thread.sleep(forTimeInterval: Double(count) / bytesPerSecond) }
    }

    // MARK: - Responder

    private func begin(_ header: Header, _ parameters: [UInt32]) {
        commands.append(header.code)
        let id = header.transaction
        guard let op = Op(rawValue: header.code) else {
            return outbox.append(container(.response, code: ResponseCode.operationNotSupported, transaction: id, parameters: []))
        }
        switch op {
        case .sendObjectInfo, .setObjectPropValue:
            state = .data(op, parameters, id)
        case .sendObject:
            guard let (url, size, date) = announced, FileManager.default.createFile(atPath: url.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: url)
            else { return outbox.append(container(.response, code: ResponseCode.noValidObjectInfo, transaction: id, parameters: [])) }
            announced = nil
            state = .file(id, Incoming(handle: handle, url: url, declared: size, date: date))
        default:
            respond(id) {
                if let data = try self.answer(op, parameters) { self.enqueue(data, op, id) }
                return []
            }
        }
    }

    private func respond(_ id: UInt32, _ body: () throws -> [UInt32]) {
        do {
            let parameters = try body()
            outbox.append(container(.response, code: ResponseCode.ok, transaction: id, parameters: parameters))
        } catch {
            var code = ResponseCode.generalError
            if case MTPError.response(let value) = error { code = value }
            outbox.append(container(.response, code: code, transaction: id, parameters: []))
        }
    }

    private func enqueue(_ payload: Data, _ op: Op, _ id: UInt32) {
        let length = hidesLength && !payload.isEmpty ? UInt32.max : UInt32(payload.count + Header.size)
        let header = Header(length: length, kind: .data, code: op.rawValue, transaction: id).bytes
        let transfers = sendsHeaderSeparately ? [header, payload] : [header + payload]
        for transfer in transfers where !transfer.isEmpty { outbox.append(transfer) }
        if transfers.last!.count % packetSize == 0, !omitsFinalEmptyPacket { outbox.append(Data()) }
    }

    private func answer(_ op: Op, _ p: [UInt32]) throws -> Data? {
        var w = Writer()
        switch op {
        case .openSession:
            guard !sessionOpen else { throw MTPError.response(ResponseCode.sessionAlreadyOpen) }
            sessionOpen = true
            return nil
        case .getDeviceInfo:
            w.u16(100); w.u32(6); w.u16(100)
            w.string("microsoft.com: 1.0; android.com: 1.0;")
            w.u16(0)
            var operations: [Op] = [.getDeviceInfo, .openSession, .getStorageIDs, .getObject, .sendObject, .setObjectPropValue]
            if supportsPartialReads { operations.append(.getPartialObject64) }
            if supportsBulkListing { operations.append(.getObjectPropList) }
            w.u32(UInt32(operations.count))
            operations.forEach { w.u16($0.rawValue) }
            for _ in 0..<4 { w.u32(0) }
            for text in ["Google", "Pixel 9", "1.0", "SIMULATED"] { w.string(text) }
        case .getDevicePropValue:
            w.string("")
        case .getStorageIDs:
            w.u32(isLocked ? 0 : 1)
            if !isLocked { w.u32(Self.storageID) }
        case .getStorageInfo:
            w.u16(3); w.u16(2); w.u16(0)
            w.u64(128_000_000_000); w.u64(UInt64(free)); w.u32(1 << 30)
            w.string("Internal shared storage"); w.string("")
        case .getObjectHandles:
            let children = try children(p[2])
            w.u32(UInt32(children.count))
            children.forEach { w.u32($0) }
        case .getObjectInfo:
            let (url, values) = try item(p[0])
            w.u32(Self.storageID)
            w.u16(values.isDirectory == true ? Format.folder : Format.undefined)
            w.u16(0)
            w.u32(UInt32(clamping: values.fileSize ?? 0))
            w.u16(0)
            for _ in 0..<6 { w.u32(0) }
            w.u32(0)
            w.u16(0); w.u32(0); w.u32(0)
            w.string(fakeNames[url.lastPathComponent] ?? url.lastPathComponent)
            w.string("")
            w.string(values.contentModificationDate.map(MTPDate.format) ?? "")
            w.string("")
        case .getObjectPropValue:
            w.u64(UInt64(try item(p[0]).1.fileSize ?? 0))
        case .getObjectPropList:
            guard supportsBulkListing else { throw MTPError.response(ResponseCode.operationNotSupported) }
            let objects = try children(p[0]) + [p[0]] // Android includes the folder itself.
            w.u32(UInt32(objects.count))
            for object in objects {
                let (url, values) = try item(object)
                w.u32(object)
                w.u16(UInt16(p[2]))
                switch p[2] {
                case Prop.fileName: w.u16(0xFFFF); w.string(fakeNames[url.lastPathComponent] ?? url.lastPathComponent)
                case Prop.size: w.u16(0x08); w.u64(UInt64(values.fileSize ?? 0))
                case Prop.format: w.u16(0x04); w.u16(values.isDirectory == true ? Format.folder : Format.undefined)
                default: w.u16(0xFFFF); w.string(values.contentModificationDate.map(MTPDate.format) ?? "")
                }
            }
        case .getObject:
            return try Data(contentsOf: try item(p[0]).0)
        case .getPartialObject64:
            let file = try FileHandle(forReadingFrom: try item(p[0]).0)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(p[1]) | UInt64(p[2]) << 32)
            return try file.read(upToCount: Int(p[3])) ?? Data()
        case .deleteObject:
            let url = try item(p[0]).0
            try FileManager.default.removeItem(at: url)
            if let path = handles.removeValue(forKey: p[0]) { ids[path] = nil }
            return nil
        case .sendObjectInfo, .sendObject, .setObjectPropValue:
            return nil
        }
        return w.data
    }

    /// Operations that arrive with data.
    private func finish(_ op: Op, _ p: [UInt32], _ payload: Data) throws -> [UInt32] {
        var r = Reader(payload)
        if op == .setObjectPropValue {
            let old = try item(p[0]).0, name = try r.string()
            let new = old.deletingLastPathComponent().appending(path: name)
            guard !isTaken(new) else { throw MTPError.response(ResponseCode.generalError) }
            try FileManager.default.moveItem(at: old, to: new)
            ids[handles[p[0]]!] = nil
            handles[p[0]] = relative(new)
            ids[relative(new)] = p[0]
            return []
        }
        try r.skip(4)
        let format = try r.u16()
        try r.skip(2)
        let size = try r.u32()
        try r.skip(2 + 4 * 6 + 4 + 2 + 4 + 4)
        let name = try r.string()
        _ = try r.string()
        let date = MTPDate.parse(try r.string())
        if Int64(size) > free { throw MTPError.response(ResponseCode.storeFull) }
        let parent = p[1] == rootParent ? root : try item(p[1]).0
        let url = parent.appending(path: name)
        guard !isTaken(url) else { throw MTPError.response(ResponseCode.generalError) }
        if format == Format.folder {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        } else {
            announced = (url, size, date)
        }
        return [p[0], p[1], handle(for: url)]
    }

    private func complete(_ incoming: Incoming, _ id: UInt32) {
        try? incoming.handle.close()
        if let date = incoming.date {
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: incoming.url.path)
        }
        state = .command
        outbox.append(container(.response, code: ResponseCode.ok, transaction: id, parameters: []))
    }

    private func discard(_ incoming: Incoming) {
        try? incoming.handle.close()
        try? FileManager.default.removeItem(at: incoming.url)
    }

    // MARK: - Files

    private func isTaken(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func relative(_ url: URL) -> String { String(url.path.dropFirst(root.path.count)) }

    private func handle(for url: URL) -> UInt32 {
        let path = relative(url)
        if let id = ids[path] { return id }
        let id = UInt32(ids.count + 1 + commands.count * 1000)
        ids[path] = id
        handles[id] = path
        return id
    }

    private func children(_ parent: UInt32) throws -> [UInt32] {
        let url = parent == rootParent ? root : try item(parent).0
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .map { url.appending(path: $0.lastPathComponent) }
            .sorted { $0.path < $1.path }.map { handle(for: $0) }
    }

    private func item(_ id: UInt32) throws -> (URL, URLResourceValues) {
        guard let path = handles[id] else { throw MTPError.response(ResponseCode.invalidObjectHandle) }
        let url = URL(filePath: root.path + path)
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
        else { throw MTPError.response(ResponseCode.invalidObjectHandle) }
        return (url, values)
    }
}
#endif

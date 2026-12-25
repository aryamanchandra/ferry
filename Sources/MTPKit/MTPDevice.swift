import Foundation

public struct MTPStorage: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let name: String
    public let capacity: Int64
    public let free: Int64
    public let isReadOnly: Bool
}

public struct MTPObject: Identifiable, Hashable, Sendable {
    /// The phone's handle. Only valid while this connection lasts.
    public let id: UInt32
    public let storage: UInt32
    public let name: String
    public let isFolder: Bool
    public let size: Int64
    public let modified: Date?

    /// The name to use on the Mac. Safe to append to a folder's path.
    public var localName: String { LocalName.sanitized(name) }
}

/// A folder on the phone. `folder` nil means the top level of the storage.
public struct MTPLocation: Hashable, Sendable {
    public let storage: UInt32
    public let folder: UInt32?

    public init(storage: UInt32, folder: UInt32? = nil) {
        self.storage = storage
        self.folder = folder
    }
}

public enum MTPEvent: Sendable {
    case storagesChanged
    case filesChanged
}

/// One open MTP session.
///
/// MTP allows a single transaction at a time. The actor runs on its own serial queue so blocking
/// USB calls stay off the shared thread pool, and every transaction is one synchronous call, so
/// two can never interleave.
public actor MTPDevice {
    private let queue = DispatchSerialQueue(label: "ferry.mtp", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let transport: any MTPTransport
    private var transaction: UInt32 = 0
    private var timeout: TimeInterval = 5
    private var operations: Set<UInt16> = []
    private var bulkListingWorks = true

    public private(set) var name = ""

    /// Size of one USB request.
    static let requestSize = 1 << 20
    /// Downloads ask for this much per transaction, so other work can run between chunks.
    static let downloadChunk = 4 << 20

    /// Cancelling waits for short transactions to end, which takes a moment and can't go wrong.
    /// Only long ones, or ones of unknown length, are interrupted on the wire.
    private func isWorthInterrupting(_ size: Int64?) -> Bool { size.map { $0 > Self.downloadChunk } ?? true }

    private init(_ transport: any MTPTransport) {
        self.transport = transport
    }

    public static func connect(_ transport: any MTPTransport) async throws -> MTPDevice {
        let device = MTPDevice(transport)
        do {
            try await device.handshake()
        } catch {
            transport.close()
            throw error
        }
        return device
    }

    public func close() {
        transport.close()
    }

    public nonisolated var events: AsyncStream<MTPEvent> {
        let source = transport.events
        return AsyncStream { continuation in
            let task = Task {
                for await data in source {
                    guard let header = try? Header(data), header.kind == .event else { continue }
                    switch header.code {
                    case EventCode.storeAdded, EventCode.storeRemoved: continuation.yield(.storagesChanged)
                    case EventCode.objectAdded, EventCode.objectRemoved, EventCode.objectInfoChanged:
                        continuation.yield(.filesChanged)
                    default: break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Session

    private func handshake() throws {
        // A previous app may have died mid-transfer and left bytes in the pipe.
        do { try openSession() } catch let error as MTPError where error.isTransient { try recover() }

        var r = Reader(try retrying { try self.fetch(.getDeviceInfo) })
        try r.skip(2 + 4 + 2)
        _ = try r.string()
        try r.skip(2)
        operations = Set(try r.array(of: 2) { try $0.u16() })
        for _ in 0..<4 { _ = try r.array(of: 2) { try $0.u16() } }
        _ = try r.string() // manufacturer
        let model = try r.string()

        let friendly = try? fetch(.getDevicePropValue, [Prop.deviceFriendlyName])
        if let friendly, var r = Optional(Reader(friendly)), let text = try? r.string(), !text.isEmpty {
            name = text
        } else {
            name = model
        }
        timeout = 30
    }

    private func openSession() throws {
        transaction = 0
        do {
            _ = try run(.openSession, [1])
        } catch MTPError.response(ResponseCode.sessionAlreadyOpen) {}
    }

    private func recover() throws {
        transport.reset()
        drain()
        try openSession()
    }

    /// Discards whatever the phone still has queued.
    private func drain() {
        while let data = try? transport.read(Self.requestSize, timeout: 0.3), !data.isEmpty {}
    }

    /// For operations that are safe to repeat.
    private func retrying<T>(_ body: () throws -> T) throws -> T {
        for _ in 0..<2 {
            do {
                return try body()
            } catch let error as MTPError where error.isTransient {
                // If recovery fails too, the first error is the useful one.
                do { try recover() } catch MTPError.disconnected { throw MTPError.disconnected } catch { continue }
            }
        }
        return try body()
    }

    // MARK: - Transactions

    /// Data the Mac sends during a transaction.
    private struct Outgoing {
        let size: Int64
        /// Must return exactly the number of bytes asked for.
        let read: (Int) throws -> Data
    }

    private func fetch(_ op: Op, _ parameters: [UInt32] = []) throws -> Data {
        var result = Data()
        _ = try run(op, parameters) { result.append($0) }
        return result
    }

    /// Runs one whole transaction: command, optional data either way, response.
    /// - Returns: the response's parameters.
    private func run(
        _ op: Op, _ parameters: [UInt32] = [], sending outgoing: Outgoing? = nil,
        receiving sink: ((Data) throws -> Void)? = nil
    ) throws -> [UInt32] {
        let id = transaction
        transaction = transaction >= 0xFFFF_FFFE ? 1 : transaction + 1

        try transport.write(container(.command, code: op.rawValue, transaction: id, parameters: parameters), timeout: timeout)
        if let outgoing { try send(outgoing, op: op, transaction: id) }

        var (header, body) = try receiveHeader(transaction: id)
        if header.kind == .data {
            try receive(header, first: body, transaction: id, into: sink ?? { _ in })
            (header, body) = try receiveHeader(transaction: id)
        }
        guard header.kind == .response else { throw MTPError.outOfSync }
        guard header.code == ResponseCode.ok else { throw MTPError.response(header.code) }
        var r = Reader(body)
        return try (0..<r.remaining / 4).map { _ in try r.u32() }
    }

    private func send(_ outgoing: Outgoing, op: Op, transaction id: UInt32) throws {
        // Lengths that don't fit in 32 bits are sent as all ones, and the short packet marks the end.
        let total = outgoing.size + Int64(Header.size)
        var buffer = Header(length: UInt32(clamping: total), kind: .data, code: op.rawValue, transaction: id).bytes
        var remaining = outgoing.size
        do {
            repeat {
                if isWorthInterrupting(outgoing.size) { try Task.checkCancellation() }
                let count = Int(min(remaining, Int64(Self.requestSize - buffer.count)))
                if count > 0 {
                    let data = try outgoing.read(count)
                    guard data.count == count else { throw MTPError.fileChanged }
                    buffer.append(data)
                    remaining -= Int64(count)
                }
                try transport.write(buffer, timeout: timeout)
                buffer = Data()
            } while remaining > 0
            // The phone can't see the end of data that exactly fills its last packet.
            if total % Int64(transport.packetSize) == 0 { try transport.write(Data(), timeout: timeout) }
        } catch MTPError.stalled {
            // The phone gave up early. It may say why, but Android usually just stops.
            transport.reset()
            let reply = try? receiveHeader(transaction: id, timeout: 2).0
            throw MTPError.response(reply.map(\.code) ?? ResponseCode.generalError)
        } catch let error as MTPError where error != .fileChanged {
            throw error
        } catch {
            abandon(id)
            throw error
        }
    }

    private func receiveHeader(transaction id: UInt32, timeout: TimeInterval? = nil) throws -> (Header, Data) {
        // One packet at a time: it always completes, even on phones that forget the final empty packet.
        // An empty read is the end marker of the previous phase.
        for _ in 0..<3 {
            let data = try transport.read(transport.packetSize, timeout: timeout ?? self.timeout)
            if data.isEmpty { continue }
            let header = try Header(data)
            guard header.transaction == id, header.kind == .data || header.kind == .response else {
                throw MTPError.outOfSync
            }
            return (header, data.dropFirst(Header.size))
        }
        throw MTPError.outOfSync
    }

    private func receive(_ header: Header, first: Data, transaction id: UInt32, into sink: (Data) throws -> Void) throws {
        let packet = transport.packetSize
        let known = header.length == .max ? nil : Int64(header.length) - Int64(Header.size)
        var received = Int64(first.count)
        var ended = first.count + Header.size < packet && !first.isEmpty
        var empties = 0
        do {
            if !first.isEmpty { try sink(first) }
            while known.map({ received < $0 }) ?? !ended {
                if isWorthInterrupting(known) { try Task.checkCancellation() }
                let wanted = known.map { Int(min($0 - received, Int64(Self.requestSize))) } ?? Self.requestSize
                let count = (wanted + packet - 1) / packet * packet
                let data = try transport.read(count, timeout: timeout)
                ended = data.count < count
                received += Int64(data.count)
                empties = data.isEmpty ? empties + 1 : 0
                guard empties < 3 else { throw MTPError.outOfSync }
                if !data.isEmpty { try sink(data) }
            }
            if let known, received != known { throw MTPError.outOfSync }
        } catch let error as MTPError {
            throw error
        } catch {
            abandon(id)
            throw error
        }
    }

    /// Stops a transaction halfway and leaves the session usable. Android sends no response for it.
    private func abandon(_ id: UInt32) {
        try? transport.cancel(transaction: id)
        drain()
        for _ in 0..<50 {
            if (try? transport.isReady()) ?? true { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    // MARK: - Browsing

    /// Empty while the phone is locked or set to charge only.
    public func storages() throws -> [MTPStorage] {
        try retrying {
            var r = Reader(try fetch(.getStorageIDs))
            return try r.array(of: 4) { try $0.u32() }.compactMap { id in
                let data: Data
                do { data = try fetch(.getStorageInfo, [id]) } catch MTPError.response { return nil }
                var r = Reader(data)
                try r.skip(4)
                let access = try r.u16()
                let capacity = try r.u64(), free = try r.u64()
                try r.skip(4)
                let description = try r.string()
                return MTPStorage(
                    id: id, name: description.isEmpty ? "Storage" : description,
                    capacity: Int64(clamping: capacity), free: Int64(clamping: free), isReadOnly: access != 0)
            }
        }
    }

    public func list(_ location: MTPLocation) async throws -> [MTPObject] {
        let handles = try retrying {
            var r = Reader(try fetch(.getObjectHandles, [location.storage, 0, location.folder ?? rootParent]))
            return try r.array(of: 4) { try $0.u32() }
        }
        // Four requests for the whole folder instead of one per file. What it misses is asked for one by one.
        var found: [UInt32: MTPObject] = [:]
        if let folder = location.folder, handles.count > 8, bulkListingWorks, supports(.getObjectPropList) {
            do {
                found = try retrying { try bulkList(folder, storage: location.storage) }
            } catch MTPError.response, MTPError.malformed, MTPError.timeout {
                bulkListingWorks = false
            }
        }
        var result: [MTPObject] = []
        for handle in handles {
            if let object = found[handle] {
                result.append(object)
                continue
            }
            try Task.checkCancellation()
            do {
                result.append(try retrying { try info(handle) })
            } catch MTPError.response {
                continue // Deleted since we asked for the list.
            }
            await Task.yield()
        }
        return result
    }

    private func supports(_ op: Op) -> Bool { operations.contains(op.rawValue) }

    private func bulkList(_ folder: UInt32, storage: UInt32) throws -> [UInt32: MTPObject] {
        func column(_ property: UInt32) throws -> [UInt32: Reader.Value] {
            var r = Reader(try fetch(.getObjectPropList, [folder, 0, property, 0, 1]))
            var values: [UInt32: Reader.Value] = [:]
            for _ in 0..<(try r.u32()) {
                let handle = try r.u32()
                let code = try r.u16()
                let value = try r.value(type: try r.u16())
                if code == property { values[handle] = value }
            }
            return values
        }
        let names = try column(Prop.fileName), sizes = try column(Prop.size)
        let formats = try column(Prop.format), dates = try column(Prop.dateModified)

        var objects: [UInt32: MTPObject] = [:]
        for (handle, name) in names {
            guard case .text(let name) = name, !name.isEmpty,
                  case .number(let size)? = sizes[handle], case .number(let format)? = formats[handle]
            else { continue }
            var modified: Date?
            if case .text(let date)? = dates[handle] { modified = MTPDate.parse(date) }
            let isFolder = format == UInt64(Format.folder)
            objects[handle] = MTPObject(
                id: handle, storage: storage, name: name, isFolder: isFolder,
                size: isFolder ? 0 : Int64(clamping: size), modified: modified)
        }
        return objects
    }

    private func info(_ handle: UInt32) throws -> MTPObject {
        var r = Reader(try fetch(.getObjectInfo, [handle]))
        let storage = try r.u32()
        let isFolder = try r.u16() == Format.folder
        try r.skip(2)
        var size = Int64(try r.u32())
        try r.skip(2 + 4 * 6 + 4 + 2 + 4 + 4) // thumbnail and image, parent, association, sequence
        let name = try r.string()
        _ = try r.string()
        let modified = MTPDate.parse(try r.string())
        // The field is 32-bit. All ones means "4 GB or more, ask for the real size".
        if size == 0xFFFF_FFFF {
            var r = Reader(try fetch(.getObjectPropValue, [handle, Prop.size]))
            size = Int64(clamping: try r.u64())
        }
        return MTPObject(id: handle, storage: storage, name: name, isFolder: isFolder, size: isFolder ? 0 : size, modified: modified)
    }

    // MARK: - Changes

    public func delete(_ object: UInt32) throws {
        _ = try run(.deleteObject, [object, 0])
    }

    public func rename(_ object: UInt32, to name: String) throws {
        guard supports(.setObjectPropValue) else { throw MTPError.unsupported }
        var w = Writer()
        w.string(try PhoneName.validated(name))
        _ = try run(.setObjectPropValue, [object, Prop.fileName], sending: outgoing(w.data))
    }

    @discardableResult
    public func createFolder(_ name: String, in location: MTPLocation) throws -> UInt32 {
        try sendObjectInfo(name, format: Format.folder, size: 0, modified: nil, in: location)
    }

    private func outgoing(_ data: Data) -> Outgoing {
        var rest = data
        return Outgoing(size: Int64(data.count)) { count in
            defer { rest = rest.dropFirst(count) }
            return rest.prefix(count)
        }
    }

    private func sendObjectInfo(_ name: String, format: UInt16, size: Int64, modified: Date?, in location: MTPLocation) throws -> UInt32 {
        let parent = location.folder ?? rootParent
        var w = Writer()
        w.u32(location.storage)
        w.u16(format)
        w.u16(0)
        w.u32(UInt32(clamping: size))
        w.u16(0)
        for _ in 0..<6 { w.u32(0) } // thumbnail and image fields
        w.u32(parent)
        w.u16(format == Format.folder ? 1 : 0)
        w.u32(0)
        w.u32(0)
        w.string(try PhoneName.validated(name))
        let date = modified.map(MTPDate.format) ?? ""
        w.string(date)
        w.string(date)
        w.string("")
        let reply = try run(.sendObjectInfo, [location.storage, parent], sending: outgoing(w.data))
        guard reply.count >= 3 else { throw MTPError.malformed }
        return reply[2]
    }

    // MARK: - File contents

    /// Reads a whole file, passing pieces to `sink` in order.
    func readFile(_ object: MTPObject, into sink: @escaping (Data) throws -> Void) async throws {
        guard supports(.getPartialObject64) else {
            _ = try run(.getObject, [object.id], receiving: sink)
            return
        }
        var offset: Int64 = 0
        while offset < object.size {
            try Task.checkCancellation()
            let count = UInt32(min(Int64(Self.downloadChunk), object.size - offset))
            let data = try retrying {
                try fetch(.getPartialObject64, [object.id, UInt32(truncatingIfNeeded: offset), UInt32(offset >> 32), count])
            }
            guard !data.isEmpty, data.count <= count else { throw MTPError.incomplete }
            try sink(data)
            offset += Int64(data.count)
            await Task.yield() // Lets a folder listing in between chunks.
        }
    }

    /// ponytail: SendObject is one transaction, so browsing waits until the file is sent.
    /// Android's SendPartialObject would allow chunks if that turns out to bother people.
    func writeFile(
        _ name: String, size: Int64, modified: Date?, in location: MTPLocation, read: @escaping (Int) throws -> Data
    ) throws -> UInt32 {
        let handle = try sendObjectInfo(name, format: Format.undefined, size: size, modified: modified, in: location)
        do {
            _ = try run(.sendObject, sending: Outgoing(size: size, read: read))
        } catch {
            if let error = error as? MTPError, error.isTransient { try? recover() }
            try? delete(handle) // Android has already removed it. Other phones may not have.
            throw error
        }
        return handle
    }
}

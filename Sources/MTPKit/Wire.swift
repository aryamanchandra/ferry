import Foundation

// The bytes of MTP: codes, little-endian fields, UTF-16 strings, dates, containers.

enum Op: UInt16 {
    case getDeviceInfo = 0x1001
    case openSession = 0x1002
    case getStorageIDs = 0x1004
    case getStorageInfo = 0x1005
    case getObjectHandles = 0x1007
    case getObjectInfo = 0x1008
    case getObject = 0x1009
    case deleteObject = 0x100B
    case sendObjectInfo = 0x100C
    case sendObject = 0x100D
    case getDevicePropValue = 0x1015
    case getObjectPropValue = 0x9803
    case setObjectPropValue = 0x9804
    case getObjectPropList = 0x9805
    /// Android extension: read any range of a file, with a 64-bit offset.
    case getPartialObject64 = 0x95C1
}

enum ResponseCode {
    static let ok: UInt16 = 0x2001
    static let generalError: UInt16 = 0x2002
    static let operationNotSupported: UInt16 = 0x2005
    static let invalidStorageID: UInt16 = 0x2008
    static let invalidObjectHandle: UInt16 = 0x2009
    static let storeFull: UInt16 = 0x200C
    static let writeProtected: UInt16 = 0x200D
    static let storeReadOnly: UInt16 = 0x200E
    static let accessDenied: UInt16 = 0x200F
    static let noValidObjectInfo: UInt16 = 0x2015
    static let deviceBusy: UInt16 = 0x2019
    static let sessionAlreadyOpen: UInt16 = 0x201E
    static let objectTooLarge: UInt16 = 0xA809
}

enum Prop {
    static let format: UInt32 = 0xDC02
    static let size: UInt32 = 0xDC04
    static let fileName: UInt32 = 0xDC07
    static let dateModified: UInt32 = 0xDC09
    static let deviceFriendlyName: UInt32 = 0xD402
}

enum Format {
    static let undefined: UInt16 = 0x3000
    static let folder: UInt16 = 0x3001
}

enum EventCode {
    static let objectAdded: UInt16 = 0x4002
    static let objectRemoved: UInt16 = 0x4003
    static let storeAdded: UInt16 = 0x4004
    static let storeRemoved: UInt16 = 0x4005
    static let objectInfoChanged: UInt16 = 0x4007
}

/// Parent value that means "top level of the storage".
let rootParent: UInt32 = 0xFFFF_FFFF

struct Header {
    static let size = 12
    enum Kind: UInt16 { case command = 1, data = 2, response = 3, event = 4 }

    var length: UInt32
    var kind: Kind
    var code: UInt16
    var transaction: UInt32

    var bytes: Data {
        var w = Writer()
        w.u32(length)
        w.u16(kind.rawValue)
        w.u16(code)
        w.u32(transaction)
        return w.data
    }

    init(length: UInt32, kind: Kind, code: UInt16, transaction: UInt32) {
        (self.length, self.kind, self.code, self.transaction) = (length, kind, code, transaction)
    }

    init(_ data: Data) throws {
        var r = Reader(data)
        length = try r.u32()
        guard let kind = Kind(rawValue: try r.u16()), length >= Header.size else {
            throw MTPError.outOfSync
        }
        self.kind = kind
        code = try r.u16()
        transaction = try r.u32()
    }
}

func container(_ kind: Header.Kind, code: UInt16, transaction: UInt32, parameters: [UInt32]) -> Data {
    var w = Writer()
    parameters.forEach { w.u32($0) }
    let length = UInt32(Header.size + w.data.count)
    return Header(length: length, kind: kind, code: code, transaction: transaction).bytes + w.data
}

/// Bounds-checked reader. Everything it reads came from a device, so nothing is trusted.
struct Reader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    var remaining: Int { data.endIndex - offset }

    private mutating func integer<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { throw MTPError.malformed }
        var value: T = 0
        for i in 0..<size { value |= T(truncatingIfNeeded: data[offset + i]) << T(8 * i) }
        offset += size
        return value
    }

    mutating func u8() throws -> UInt8 { try integer(UInt8.self) }
    mutating func u16() throws -> UInt16 { try integer(UInt16.self) }
    mutating func u32() throws -> UInt32 { try integer(UInt32.self) }
    mutating func u64() throws -> UInt64 { try integer(UInt64.self) }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else { throw MTPError.malformed }
        offset += count
    }

    mutating func string() throws -> String {
        let count = Int(try u8())
        var units: [UInt16] = []
        for _ in 0..<count { units.append(try u16()) }
        if units.last == 0 { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }

    mutating func array<T>(of width: Int, _ read: (inout Reader) throws -> T) throws -> [T] {
        let count = Int(try u32())
        guard count <= remaining / width else { throw MTPError.malformed }
        return try (0..<count).map { _ in try read(&self) }
    }

    enum Value: Equatable {
        case number(UInt64)
        case text(String)
        case ignored
    }

    /// Reads a value whose MTP type code is only known at runtime.
    mutating func value(type: UInt16) throws -> Value {
        // Integer types come in signed/unsigned pairs: 1-2 are 8-bit, up to 9-10 for 128-bit.
        func width(_ code: UInt16) throws -> Int {
            guard (1...10).contains(code) else { throw MTPError.malformed }
            return 1 << Int((code - 1) / 2)
        }
        switch type {
        case 0x01, 0x02: return .number(UInt64(try u8()))
        case 0x03, 0x04: return .number(UInt64(try u16()))
        case 0x05, 0x06: return .number(UInt64(try u32()))
        case 0x07, 0x08: return .number(try u64())
        case 0x09, 0x0A: try skip(16)
        case 0xFFFF: return .text(try string())
        default:
            guard type & 0xF000 == 0x4000 else { throw MTPError.malformed }
            let width = try width(type & 0x0FFF)
            let count = Int(try u32())
            guard count <= remaining / width else { throw MTPError.malformed }
            try skip(count * width)
        }
        return .ignored
    }
}

struct Writer {
    private(set) var data = Data()

    private mutating func integer<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func u8(_ v: UInt8) { integer(v) }
    mutating func u16(_ v: UInt16) { integer(v) }
    mutating func u32(_ v: UInt32) { integer(v) }
    mutating func u64(_ v: UInt64) { integer(v) }

    /// The caller must have checked the length: MTP strings hold at most 254 UTF-16 units.
    mutating func string(_ s: String) {
        guard !s.isEmpty else { return u8(0) }
        let units = Array(s.utf16.prefix(254))
        u8(UInt8(units.count + 1))
        units.forEach { u16($0) }
        u16(0)
    }
}

/// MTP dates look like `20261223T140509`, optionally followed by tenths and a zone.
/// Without a zone they are in the phone's local time, which we take to be the Mac's.
enum MTPDate {
    static func parse(_ text: String) -> Date? {
        let digits = text.utf8.filter { (48...57).contains($0) }.map { Int($0 - 48) }
        guard text.utf8.count >= 15, Array(text.utf8)[8] == UInt8(ascii: "T"), digits.count >= 14 else { return nil }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }

        var calendar = Calendar(identifier: .gregorian)
        let zone = text.dropFirst(15)
        if zone.hasSuffix("Z") {
            calendar.timeZone = .gmt
        } else if let sign = zone.lastIndex(where: { $0 == "+" || $0 == "-" }) {
            let offset = zone[zone.index(after: sign)...].filter(\.isNumber)
            guard offset.count == 4, let value = Int(offset) else { return nil }
            let seconds = (value / 100 * 60 + value % 100) * 60
            guard let parsed = TimeZone(secondsFromGMT: zone[sign] == "-" ? -seconds : seconds) else { return nil }
            calendar.timeZone = parsed
        }
        let parts = DateComponents(year: number(0..<4), month: number(4..<6), day: number(6..<8),
                                   hour: number(8..<10), minute: number(10..<12), second: number(12..<14))
        guard parts.year! > 0, parts.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: parts)
    }

    static func format(_ date: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02d", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
    }
}

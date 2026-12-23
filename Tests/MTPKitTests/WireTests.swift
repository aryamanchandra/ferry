import Foundation
import Testing
@testable import MTPKit

@Suite struct WireTests {
    @Test func stringsRoundTrip() throws {
        for text in ["", "a", "Café", "写真 📷.jpg", String(repeating: "x", count: 254)] {
            var w = Writer()
            w.string(text)
            var r = Reader(w.data)
            #expect(try r.string() == text)
            #expect(r.remaining == 0)
        }
    }

    @Test func truncatedAndHostileDataThrows() {
        #expect(throws: MTPError.malformed) { var r = Reader(Data([5, 65, 0])); _ = try r.string() }
        #expect(throws: MTPError.malformed) {
            var r = Reader(Data([0xFF, 0xFF, 0xFF, 0xFF, 1, 2, 3, 4]))
            _ = try r.array(of: 4) { try $0.u32() }
        }
        #expect(throws: MTPError.malformed) {
            var r = Reader(Data([0xFF, 0xFF, 0xFF, 0xFF]))
            _ = try r.value(type: 0x4006)
        }
        #expect(throws: MTPError.outOfSync) { _ = try Header(Data(repeating: 0xAB, count: 12)) }
    }

    @Test func readsSlices() throws {
        var r = Reader(Data([9, 9, 1, 2, 3, 4]).dropFirst(2))
        #expect(try r.u32() == 0x0403_0201)
    }

    @Test func containerMatchesSpec() {
        // OpenSession(1), transaction 0, as it appears on the wire.
        #expect(container(.command, code: 0x1002, transaction: 0, parameters: [1])
            == Data([16, 0, 0, 0, 1, 0, 2, 0x10, 0, 0, 0, 0, 1, 0, 0, 0]))
    }

    @Test func dates() throws {
        let utc = try #require(MTPDate.parse("20261223T140509Z"))
        #expect(utc == Date(timeIntervalSince1970: 1_798_034_709))
        #expect(MTPDate.parse("20261223T193509.0+0530") == utc)
        #expect(MTPDate.parse("20261223T090509-0500") == utc)
        #expect(MTPDate.parse(MTPDate.format(utc)) == utc)
        for bad in ["", "garbage", "20261399T990000", "00000000T000000", "20261223 140509"] {
            #expect(MTPDate.parse(bad) == nil, "\(bad)")
        }
    }

    @Test func names() {
        #expect(PhoneName.sanitized("a:b?.jpg") == "a_b_.jpg")
        #expect(PhoneName.sanitized("Cafe\u{301}") == "Caf\u{E9}")
        #expect(LocalName.sanitized("../../etc/passwd") == ".._.._etc_passwd")
        #expect(LocalName.sanitized("..") == "Untitled")
        #expect(uniqueName("a.jpg") { ["a.jpg", "a 2.jpg"].contains($0) } == "a 3.jpg")
        #expect(uniqueName("folder") { $0 == "folder" } == "folder 2")
    }

    @Test func findsOnlyPhones() {
        func interface(_ id: UInt64, vendor: Int = 0x18D1, _ c: Int, _ s: Int, _ p: Int, at location: Int = 1, _ more: [String: Any] = [:]) -> (id: UInt64, properties: [String: Any]) {
            (id, ["idVendor": vendor, "bInterfaceClass": c, "bInterfaceSubClass": s, "bInterfaceProtocol": p,
                  "locationID": location, "USB Product Name": "Pixel_9"].merging(more) { $1 })
        }
        let mtp = interface(1, 6, 1, 1), adb = interface(2, 0xFF, 0x42, 1), disk = interface(3, 8, 6, 98)
        let iPhone = interface(4, vendor: 0x05AC, 6, 1, 1), old = interface(5, 0xFF, 0xFF, 0, ["kUSBString": "MTP"])

        #expect(USBWatcher.classify([mtp, adb, disk, iPhone]) == USBSnapshot(phones: [USBPhone(id: 1, name: "Pixel 9")]))
        #expect(USBWatcher.classify([adb, disk]) == USBSnapshot(withoutFileTransfer: ["Pixel 9"]))
        #expect(USBWatcher.classify([old]).phones.map(\.id) == [5])
    }

    @Test func parsesInterfaceOwner() throws {
        let owner = try #require(USBTransport.parseOwner("pid 19606, ptpcamerad"))
        #expect(owner.0 == 19606 && owner.1 == "ptpcamerad")
        #expect(USBTransport.parseOwner("IOUSBMassStorageInterfaceNub") == nil)
        #expect(USBTransport.parseOwner("pid 1, launchd") == nil)
    }
}

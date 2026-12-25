import Foundation

/// Raw access to the three MTP pipes. Implemented by a real USB interface and by `SimulatedPhone`.
///
/// Calls block and are only made one at a time, from `MTPDevice`'s own queue.
public protocol MTPTransport: AnyObject, Sendable {
    /// Size of one bulk packet. A shorter packet is what ends a transfer.
    var packetSize: Int { get }
    /// Events the phone sends on its own, such as a photo being taken.
    var events: AsyncStream<Data> { get }

    /// Sends one bulk request. Empty data sends a zero-length packet.
    func write(_ data: Data, timeout: TimeInterval) throws
    /// Returns when `count` bytes arrived or the phone ended its transfer. `count` must be a multiple of `packetSize`.
    func read(_ count: Int, timeout: TimeInterval) throws -> Data
    /// Tells the phone to abandon a transaction that is still moving data.
    func cancel(transaction: UInt32) throws
    /// False while the phone is still tidying up after a cancel.
    func isReady() throws -> Bool
    /// Returns the pipes to a clean state after an error.
    func reset()
    func close()
}

public enum MTPError: Error, Equatable {
    /// The phone answered with an MTP error code.
    case response(UInt16)
    case malformed
    /// Bytes arrived that don't belong to the current transaction.
    case outOfSync
    case timeout
    case stalled
    case disconnected
    case usb(Int32)
    /// Another program holds the phone's USB interface.
    case inUse(by: String?)
    case notEnoughSpace(needed: Int64, available: Int64)
    case macFull(needed: Int64, available: Int64)
    case fileChanged
    case incomplete
    case unsupported
    case invalidName

    /// Worth resetting the pipes and trying again.
    var isTransient: Bool {
        switch self {
        case .malformed, .outOfSync, .timeout, .stalled, .usb, .response(ResponseCode.deviceBusy): true
        default: false
        }
    }
}

extension MTPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .response(ResponseCode.storeFull): "There isn’t enough space on the phone."
        case .response(ResponseCode.objectTooLarge): "This file is too large for the phone’s storage format."
        case .response(ResponseCode.storeReadOnly), .response(ResponseCode.writeProtected):
            "This location on the phone is read-only."
        case .response(ResponseCode.accessDenied): "The phone didn’t allow access to this item."
        case .response(ResponseCode.invalidObjectHandle): "This item is no longer on the phone."
        case .response(ResponseCode.invalidStorageID): "This storage is no longer available."
        case .response(ResponseCode.deviceBusy): "The phone is busy. Try again in a moment."
        case .response(ResponseCode.generalError): "The phone couldn’t complete this. Android may not allow changes here."
        case .response(let code): "The phone reported an error (0x\(String(code, radix: 16)))."
        case .malformed, .outOfSync: "The phone sent an unexpected reply."
        case .timeout, .stalled: "The phone stopped responding. Unlock it, or reconnect the cable."
        case .disconnected: "The phone was disconnected."
        case .usb(let code): "The USB connection failed (0x\(String(UInt32(bitPattern: code), radix: 16)))."
        case .inUse(let owner?): "“\(owner)” is using the phone. Quit it and try again."
        case .inUse(nil): "Another app is using the phone. Quit it and try again."
        case .notEnoughSpace(let needed, let available):
            "This needs \(needed.formatted(.byteCount(style: .file))), but only \(available.formatted(.byteCount(style: .file))) is free on the phone."
        case .macFull(let needed, let available):
            "This needs \(needed.formatted(.byteCount(style: .file))), but only \(available.formatted(.byteCount(style: .file))) is free on this disk."
        case .fileChanged: "The file changed while it was being copied."
        case .incomplete: "The phone sent only part of the file."
        case .unsupported: "This phone doesn’t support that."
        case .invalidName: "That name can’t be used."
        }
    }
}

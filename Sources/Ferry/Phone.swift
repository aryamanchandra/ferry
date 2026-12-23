import Foundation
import MTPKit
import Observation

/// One connected phone: its session, storages, open folder and transfers.
@MainActor @Observable
final class Phone: Identifiable {
    enum State: Equatable {
        case connecting
        /// Connected, but the phone shares no storage: it's locked or set to charge only.
        case noStorage
        case ready
        case failed(String)
    }

    let id: UInt64
    private(set) var name: String
    private(set) var state = State.connecting
    private(set) var storages: [MTPStorage] = []
    private(set) var device: MTPDevice?
    let transfers = TransferQueue()
    private(set) var browser: Browser!

    private let makeTransport: @Sendable () throws -> any MTPTransport
    private var session: Task<Void, Never>?
    private var pendingReload: Task<Void, Never>?

    init(id: UInt64, name: String, makeTransport: @escaping @Sendable () throws -> any MTPTransport) {
        self.id = id
        self.name = name
        self.makeTransport = makeTransport
        browser = Browser(phone: self)
        transfers.onFinish = { [weak self] in self?.filesChanged() }
    }

    func connect() {
        session?.cancel()
        let old = device
        device = nil
        state = .connecting
        session = Task {
            await old?.close()
            do {
                let device = try await open()
                if Task.isCancelled { return await device.close() }
                self.device = device
                let reported = await device.name
                if !reported.isEmpty { name = reported }
                try await waitForStorage(device)
                try await follow(device)
            } catch is CancellationError {
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func disconnect() {
        session?.cancel()
        pendingReload?.cancel()
        transfers.cancel()
        let old = device
        device = nil
        Task { await old?.close() }
    }

    /// Phones often need a second try while they finish switching USB modes.
    private func open() async throws -> MTPDevice {
        let makeTransport = makeTransport
        for attempt in 1... {
            do {
                // Claiming the interface blocks, so it stays off Swift's thread pool.
                let transport = try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(with: Result { try makeTransport() })
                    }
                }
                return try await MTPDevice.connect(transport)
            } catch MTPError.disconnected { throw MTPError.disconnected } catch {
                if attempt == 3 { throw error }
                try await Task.sleep(for: .seconds(1))
            }
        }
        throw CancellationError()
    }

    private func waitForStorage(_ device: MTPDevice) async throws {
        while true {
            storages = try await device.storages()
            if !storages.isEmpty { break }
            state = .noStorage
            // Not every phone announces being unlocked, so ask.
            try await Task.sleep(for: .seconds(1.5))
        }
        state = .ready
        browser.start(at: storages[0].id)
    }

    private func follow(_ device: MTPDevice) async throws {
        for await event in device.events {
            switch event {
            case .filesChanged: filesChanged()
            case .storagesChanged:
                await refreshStorages()
                if storages.isEmpty { try await waitForStorage(device) }
            }
        }
    }

    private func refreshStorages() async {
        guard let device, let updated = try? await device.storages(), self.device === device else { return }
        storages = updated
        if let first = updated.first, !updated.contains(where: { $0.id == browser.place.storage }) {
            browser.start(at: first.id)
        }
    }

    /// Phones send one event per file, so a burst becomes a single reload.
    func filesChanged() {
        pendingReload?.cancel()
        pendingReload = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, state == .ready else { return }
            browser.reload()
            await refreshStorages()
        }
    }
}

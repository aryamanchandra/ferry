import AppKit
import MTPKit
import Testing
@testable import Ferry

/// Drives the app's own objects against a simulated phone.
@MainActor @Suite struct AppTests {
    let base: URL, disk: URL, mac: URL
    let simulated: SimulatedPhone
    let phone: Phone
    var browser: Browser { phone.browser }

    init() async throws {
        base = FileManager.default.temporaryDirectory.appending(path: "ferry-app-\(UUID().uuidString)")
        disk = base.appending(path: "phone")
        mac = base.appending(path: "mac")
        for url in [disk.appending(path: "DCIM/Camera"), mac] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        for name in ["b10.txt", "B9.txt", ".hidden"] { try Data(name.utf8).write(to: disk.appending(path: name)) }
        try Data("photo".utf8).write(to: disk.appending(path: "DCIM/Camera/p.jpg"))
        let simulated = SimulatedPhone(root: disk)
        self.simulated = simulated
        phone = Phone(id: 1, name: "USB name") { simulated }
    }

    private func wait(_ what: String, until done: () -> Bool) async throws {
        for _ in 0..<500 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out: \(what)")
        throw CancellationError()
    }

    private func connect() async throws {
        phone.connect()
        try await wait("listing") { phone.state == .ready && !browser.visible.isEmpty }
    }

    @Test func browses() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try await connect()
        #expect(phone.name == "Pixel 9")
        #expect(browser.visible.map(\.name) == ["DCIM", "B9.txt", "b10.txt"]) // Folders first, then as Finder sorts.
        browser.filter = "10"
        #expect(browser.visible.map(\.name) == ["b10.txt"])
        browser.filter = ""

        browser.open(browser.visible[0])
        try await wait("DCIM") { browser.visible.map(\.name) == ["Camera"] }
        browser.open(browser.visible[0])
        try await wait("Camera") { browser.visible.map(\.name) == ["p.jpg"] }
        #expect(browser.place.path.map(\.name) == ["DCIM", "Camera"])
        browser.goBack()
        #expect(browser.visible.map(\.name) == ["Camera"]) // At once, from the cache.
        browser.goForward()
        #expect(browser.title == "Camera")
        browser.goUp()
        #expect(browser.title == "DCIM" && browser.forward.isEmpty)
    }

    @Test func waitsForUnlock() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        simulated.isLocked = true
        phone.connect()
        try await wait("locked") { phone.state == .noStorage }
        simulated.unlock()
        try await wait("ready") { phone.state == .ready }
    }

    @Test func uploadAsksAboutConflictsThenShowsTheResult() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try await connect()
        let file = mac.appending(path: "b9.TXT")
        try Data("new".utf8).write(to: file)
        browser.upload([file])
        try await wait("question") { browser.pendingUpload != nil }
        let pending = try #require(browser.pendingUpload)
        #expect(pending.conflicts == ["b9.TXT"])
        browser.resolve(pending, .keepBoth)
        try await wait("new file listed") { browser.visible.contains { $0.name == "b9 2.TXT" } }
        #expect(!phone.transfers.isActive && phone.transfers.failures.isEmpty)
    }

    @Test func draggingRowsToFinderCopiesThem() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try await connect()
        let table = FileTable(browser: browser), coordinator = table.makeCoordinator()
        let view = KeyTable()
        coordinator.table = view
        view.dataSource = coordinator
        coordinator.update(browser, items: browser.visible, selection: [])

        // What AppKit does when rows are dropped on a Finder window, all at the same moment.
        let providers = try (0..<3).map {
            try #require(coordinator.tableView(view, pasteboardWriterForRow: $0) as? NSFilePromiseProvider)
        }
        #expect(providers.map(\.fileType) == ["public.folder", "public.plain-text", "public.plain-text"])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for provider in providers {
                let delegate = try #require(provider.delegate)
                let url = mac.appending(path: delegate.filePromiseProvider(provider, fileNameForType: provider.fileType))
                let (done, sink) = AsyncStream.makeStream(of: String?.self)
                delegate.filePromiseProvider(provider, writePromiseTo: url) { error in
                    sink.yield(error?.localizedDescription)
                }
                group.addTask {
                    for await error in done {
                        #expect(error == nil)
                        break
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(try String(contentsOf: mac.appending(path: "b10.txt"), encoding: .utf8) == "b10.txt")
        #expect(try String(contentsOf: mac.appending(path: "DCIM/Camera/p.jpg"), encoding: .utf8) == "photo")
    }

    @Test func unpluggingMidCopyIsReported() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try await connect()
        simulated.bytesPerSecond = 40
        browser.download(browser.visible.filter { !$0.isFolder }, into: mac)
        try await wait("copying") { phone.transfers.isActive }
        phone.disconnect()
        simulated.bytesPerSecond = nil
        try await wait("stopped") { !phone.transfers.isActive }
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.path).allSatisfy { !$0.hasSuffix("partial") })
    }
}

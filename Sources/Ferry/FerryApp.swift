import AppKit
import MTPKit
import SwiftUI

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    private(set) var phones: [Phone] = []
    /// Phones that are plugged in but don't offer file transfer.
    private(set) var withoutFileTransfer: [String] = []
    var selectedPhone: UInt64?
    /// Said out loud because the phone's own view, with its progress bar, is gone by then.
    var interrupted: String?
    @ObservationIgnored private var watcher: USBWatcher?

    var phone: Phone? { phones.first { $0.id == selectedPhone } ?? phones.first }
    var browser: Browser? { phone.flatMap { $0.state == .ready ? $0.browser : nil } }

    func start() {
        guard watcher == nil else { return }
        try? FileManager.default.removeItem(at: Browser.previewFolder)
        #if DEBUG
        if CommandLine.arguments.contains("--demo") { return startDemo() }
        #endif
        watcher = USBWatcher { [weak self] in self?.apply($0) }
    }

    func apply(_ snapshot: USBSnapshot) {
        withoutFileTransfer = snapshot.withoutFileTransfer
        for gone in phones where !snapshot.phones.contains(where: { $0.id == gone.id }) {
            if gone.transfers.isActive { interrupted = gone.name }
            gone.disconnect()
        }
        phones.removeAll { phone in !snapshot.phones.contains { $0.id == phone.id } }
        for found in snapshot.phones where !phones.contains(where: { $0.id == found.id }) {
            add(Phone(id: found.id, name: found.name) { try USBTransport(found) })
        }
    }

    private func add(_ phone: Phone) {
        phones.append(phone)
        phone.connect()
    }

    #if DEBUG
    private func startDemo() {
        guard let simulated = try? SimulatedPhone.demo() else { return }
        simulated.isLocked = CommandLine.arguments.contains("--locked")
        add(Phone(id: 1, name: "Pixel 9") { simulated })
    }
    #endif
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppModel.shared.phones.contains(where: { $0.transfers.isActive }) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Files are still being copied"
        alert.informativeText = "If you quit now, the remaining files won’t be copied."
        alert.addButton(withTitle: "Keep copying")
        alert.addButton(withTitle: "Quit anyway").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        // Lets the phone finish cleaning up, so no half-written file stays behind.
        AppModel.shared.phones.forEach { $0.transfers.cancel() }
        Task {
            for _ in 0..<50 where AppModel.shared.phones.contains(where: { $0.transfers.isActive }) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct FerryApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("Ferry", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 620, minHeight: 380)
                .onAppear { model.start() }
        }
        .defaultSize(width: 960, height: 600)
        .commands { FileCommands(model: model) }
    }
}

struct FileCommands: Commands {
    let model: AppModel

    var body: some Commands {
        let browser = model.browser
        let selected = browser?.selected ?? []
        let canChange = browser?.isReadOnly == false

        CommandGroup(replacing: .newItem) {
            Button("New folder…") { browser?.namePrompt = .newFolder }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!canChange)
            Button("Open") { selected.first.map { browser?.open($0) } }
                .keyboardShortcut(.downArrow)
                .disabled(selected.count != 1)
            Divider()
            Button("Save to Mac…") { browser?.download(selected) }
                .keyboardShortcut("s")
                .disabled(selected.isEmpty)
            Button("Copy files to phone…") { browser?.chooseFilesToUpload() }
                .keyboardShortcut("o")
                .disabled(!canChange)
            Divider()
            Button("Rename…") { selected.first.map { browser?.namePrompt = .rename($0) } }
                .disabled(selected.count != 1 || !canChange)
            Button("Delete…") { browser?.deleting = selected }
                .keyboardShortcut(.delete)
                .disabled(selected.isEmpty || !canChange)
        }
        CommandGroup(before: .sidebar) {
            Button("Reload") { browser?.reload() }
                .keyboardShortcut("r")
                .disabled(browser == nil)
            Toggle("Show hidden files", isOn: Binding(
                get: { browser?.showsHidden ?? false }, set: { browser?.showsHidden = $0 }))
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(browser == nil)
            Divider()
        }
        CommandMenu("Go") {
            Button("Back") { browser?.goBack() }
                .keyboardShortcut("[")
                .disabled(browser?.back.isEmpty ?? true)
            Button("Forward") { browser?.goForward() }
                .keyboardShortcut("]")
                .disabled(browser?.forward.isEmpty ?? true)
            Button("Enclosing folder") { browser?.goUp() }
                .keyboardShortcut(.upArrow)
                .disabled(browser?.place.path.isEmpty ?? true)
        }
    }
}

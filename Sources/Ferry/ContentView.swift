import MTPKit
import QuickLook
import SwiftUI

struct ContentView: View {
    let model: AppModel

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
        } detail: {
            if let phone = model.phone {
                PhoneView(phone: phone).id(phone.id)
            } else {
                NoPhoneView(withoutFileTransfer: model.withoutFileTransfer)
            }
        }
        .alert(
            "“\(model.interrupted ?? "")” was disconnected",
            isPresented: Binding { model.interrupted != nil } set: { if !$0 { model.interrupted = nil } }
        ) {
            Button("OK") {}
        } message: {
            Text("Files were still being copied. Reconnect the phone and copy the rest again.")
        }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    let model: AppModel

    private struct Row: Hashable {
        let phone: UInt64
        let storage: UInt32
    }

    var body: some View {
        List(selection: selection) {
            ForEach(model.phones) { phone in
                Section(phone.name) {
                    ForEach(phone.storages) { storage in
                        StorageRow(storage: storage).tag(Row(phone: phone.id, storage: storage.id))
                    }
                    if phone.storages.isEmpty {
                        Label(phone.state == .connecting ? "Connecting…" : "Not available", systemImage: "smartphone")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private var selection: Binding<Row?> {
        Binding {
            model.browser.flatMap { browser in model.phone.map { Row(phone: $0.id, storage: browser.place.storage) } }
        } set: { row in
            guard let row else { return }
            model.selectedPhone = row.phone
            if model.browser?.place.storage != row.storage { model.browser?.go(to: .init(storage: row.storage)) }
        }
    }
}

private struct StorageRow: View {
    let storage: MTPStorage

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(storage.name)
                ProgressView(value: Double(max(0, storage.capacity - storage.free)), total: Double(max(1, storage.capacity)))
                    .controlSize(.small)
                    .accessibilityLabel("Space used")
                Text("\(storage.free.formatted(.byteCount(style: .file))) available")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: storage.name.localizedCaseInsensitiveContains("sd") ? "sdcard" : "internaldrive")
        }
    }
}

// MARK: - States without files

private struct NoPhoneView: View {
    let withoutFileTransfer: [String]

    var body: some View {
        if let name = withoutFileTransfer.first {
            ContentUnavailableView {
                Label("“\(name)” isn’t sharing files", systemImage: "smartphone")
            } description: {
                Text(turnOnFileTransfer)
            }
        } else {
            ContentUnavailableView {
                Label("Connect your Android phone", systemImage: "cable.connector")
            } description: {
                Text("""
                    Use a USB cable, then unlock the phone. If macOS asks to allow the accessory, choose Allow.

                    Phone not showing up? Some cables only charge, so try another one.
                    """)
            }
        }
    }
}

private let turnOnFileTransfer = """
    Unlock the phone, open its “Charging this device via USB” notification and choose File transfer. \
    Your files will appear here.
    """

private struct PhoneView: View {
    let phone: Phone

    var body: some View {
        Group {
            switch phone.state {
            case .connecting:
                ProgressView("Connecting to \(phone.name)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .noStorage:
                ContentUnavailableView {
                    Label("Unlock \(phone.name)", systemImage: "lock")
                } description: {
                    Text(turnOnFileTransfer)
                }
            case .failed(let message):
                ContentUnavailableView {
                    Label("Can’t open \(phone.name)", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try again") { phone.connect() }
                }
            case .ready:
                BrowserView(phone: phone, browser: phone.browser)
            }
        }
        .navigationTitle(phone.state == .ready ? phone.browser.title : phone.name)
    }
}

// MARK: - Files

private struct BrowserView: View {
    let phone: Phone
    @Bindable var browser: Browser
    @State private var name = ""

    var body: some View {
        FileTable(browser: browser)
            .overlay { placeholder }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider()
                    TransferBar(transfers: phone.transfers)
                    PathBar(phone: phone, browser: browser)
                }
                .background(.bar)
            }
            .navigationSubtitle(subtitle)
            .searchable(text: $browser.filter, prompt: "Filter this folder")
            .toolbar { toolbar }
            .quickLookPreview($browser.previewURL)
            .alert(namePromptTitle, isPresented: isPresent($browser.namePrompt), presenting: browser.namePrompt) { prompt in
                TextField("Name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button(promptButton(prompt)) { browser.commit(prompt, name: name) }
                    .disabled(name.isEmpty)
            }
            .onChange(of: browser.namePrompt == nil) {
                switch browser.namePrompt {
                case .rename(let object): name = object.name
                case .newFolder: name = "New folder"
                case nil: break
                }
            }
            .alert(conflictTitle, isPresented: isPresent($browser.pendingUpload), presenting: browser.pendingUpload) { pending in
                Button("Keep both") { browser.resolve(pending, .keepBoth) }
                Button("Replace", role: .destructive) { browser.resolve(pending, .replace) }
                Button("Skip") { browser.resolve(pending, .skip) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Replacing a folder adds to it and only replaces files with the same name.")
            }
            .alert(
                deleteTitle,
                isPresented: Binding { !browser.deleting.isEmpty } set: { if !$0 { browser.deleting = [] } },
                presenting: browser.deleting
            ) { objects in
                Button("Delete", role: .destructive) { browser.delete(objects) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Items are deleted from the phone right away. You can’t undo this.")
            }
            .alert("Something went wrong", isPresented: isPresent($browser.alert), presenting: browser.alert) { _ in
                Button("OK") {}
            } message: { Text($0) }
    }

    @ViewBuilder private var placeholder: some View {
        if let error = browser.loadError {
            ContentUnavailableView {
                Label("Can’t show this folder", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try again") { browser.reload() }
                Button("Reconnect") { phone.connect() }
            }
            .background(.background)
        } else if browser.visible.isEmpty {
            if browser.isLoading, browser.items.isEmpty {
                VStack {
                    ProgressView()
                    if phone.transfers.isActive, phone.transfers.toPhone {
                        Text("This folder will open when the current file has been copied.").foregroundStyle(.secondary)
                    }
                }
            } else if !browser.filter.isEmpty {
                ContentUnavailableView.search(text: browser.filter)
            } else {
                ContentUnavailableView("This folder is empty", systemImage: "folder", description: Text("Drop files here to copy them to the phone."))
                    .allowsHitTesting(false)
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button("Back", systemImage: "chevron.left") { browser.goBack() }
                .help("Go back")
                .disabled(browser.back.isEmpty)
            Button("Forward", systemImage: "chevron.right") { browser.goForward() }
                .help("Go forward")
                .disabled(browser.forward.isEmpty)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button("New folder", systemImage: "folder.badge.plus") { browser.namePrompt = .newFolder }
                .help("Create a folder on the phone")
                .disabled(browser.isReadOnly)
            Button("Copy to phone", systemImage: "square.and.arrow.up") { browser.chooseFilesToUpload() }
                .help("Copy files from this Mac to the phone")
                .disabled(browser.isReadOnly)
            Button("Save to Mac", systemImage: "square.and.arrow.down") { browser.download(browser.selected) }
                .help("Save the selected items to this Mac")
                .disabled(browser.selection.isEmpty)
        }
    }

    private var subtitle: String {
        let count = browser.visible.count
        return browser.selection.isEmpty
            ? count == 1 ? "1 item" : "\(count) items"
            : "\(browser.selection.count) of \(count) selected"
    }

    private var namePromptTitle: String {
        if case .rename(let object) = browser.namePrompt { "Rename “\(object.name)”" } else { "New folder" }
    }

    private func promptButton(_ prompt: Browser.NamePrompt) -> String {
        if case .rename = prompt { "Rename" } else { "Create" }
    }

    private var conflictTitle: String {
        guard let names = browser.pendingUpload?.conflicts else { return "" }
        return names.count == 1 ? "“\(names[0])” is already on the phone" : "\(names.count) of these items are already on the phone"
    }

    private var deleteTitle: String {
        browser.deleting.count == 1 ? "Delete “\(browser.deleting[0].name)”?" : "Delete \(browser.deleting.count) items?"
    }

    private func isPresent<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding { value.wrappedValue != nil } set: { if !$0 { value.wrappedValue = nil } }
    }
}

private struct PathBar: View {
    let phone: Phone
    let browser: Browser

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                crumb(phone.storages.first { $0.id == browser.place.storage }?.name ?? phone.name, "internaldrive", depth: 0)
                ForEach(Array(browser.place.path.enumerated()), id: \.offset) { index, folder in
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary).accessibilityHidden(true)
                    crumb(folder.name, "folder", depth: index + 1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.never)
        .defaultScrollAnchor(.trailing, for: .sizeChanges)
        .font(.callout)
    }

    private func crumb(_ title: String, _ symbol: String, depth: Int) -> some View {
        Button {
            browser.go(to: .init(storage: browser.place.storage, path: Array(browser.place.path.prefix(depth))))
        } label: {
            Label(title, systemImage: symbol).labelStyle(.titleAndIcon)
        }
        .buttonStyle(.plain)
        .foregroundStyle(depth == browser.place.path.count ? .primary : .secondary)
    }
}

private struct TransferBar: View {
    let transfers: TransferQueue
    @State private var showsFailures = false

    var body: some View {
        if transfers.isActive {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(title).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if transfers.totalFiles > 1 {
                            Text("\(min(transfers.doneFiles + 1, transfers.totalFiles)) of \(transfers.totalFiles)").foregroundStyle(.secondary)
                        }
                    }
                    if transfers.totalBytes > 0 {
                        ProgressView(value: transfers.fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    Text(transfers.totalBytes > 0 ? transfers.detail : "Preparing…").font(.caption).foregroundStyle(.secondary)
                }
                .monospacedDigit()
                Button("Stop copying", systemImage: "xmark.circle.fill") { transfers.cancel() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Stop copying")
                    .disabled(transfers.isCancelling)
            }
            .padding(12)
            Divider()
        } else if !transfers.failures.isEmpty {
            HStack {
                Label(failureTitle, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).lineLimit(2)
                Spacer()
                if transfers.failures.count > 1 {
                    Button("Show details") { showsFailures = true }
                        .popover(isPresented: $showsFailures) { FailureList(failures: transfers.failures) }
                }
                Button("Dismiss") { transfers.failures = [] }
            }
            .controlSize(.small)
            .padding(12)
            Divider()
        }
    }

    private var title: String {
        if transfers.isCancelling { return "Stopping…" }
        return transfers.toPhone ? "Copying “\(transfers.currentName)” to the phone" : "Saving “\(transfers.currentName)” to this Mac"
    }

    private var failureTitle: String {
        transfers.failures.count == 1
            ? "Couldn’t copy “\(transfers.failures[0].name)”. \(transfers.failures[0].message)"
            : "Couldn’t copy \(transfers.failures.count) items"
    }
}

private struct FailureList: View {
    let failures: [TransferFailure]

    var body: some View {
        List(failures) { failure in
            VStack(alignment: .leading) {
                Text(failure.name)
                Text(failure.message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(width: 360, height: 240)
    }
}

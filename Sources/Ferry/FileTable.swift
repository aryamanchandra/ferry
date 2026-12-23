import AppKit
import MTPKit
import SwiftUI

/// The file list. AppKit's table, because SwiftUI's can't promise files to Finder: dragging out
/// has to start before anything has been copied off the phone.
struct FileTable: NSViewRepresentable {
    let browser: Browser

    func makeCoordinator() -> Coordinator { Coordinator(browser) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = KeyTable()
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (key, title, width) in [("name", "Name", 340.0), ("modified", "Date modified", 160), ("size", "Size", 80), ("kind", "Kind", 130)] {
            let column = NSTableColumn(identifier: .init(key))
            column.title = title
            column.width = width
            column.minWidth = key == "name" ? 160 : 60
            column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: key == "name" || key == "kind")
            if key == "size" { column.headerCell.alignment = .right }
            table.addTableColumn(column)
        }
        table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        table.autosaveName = "Files"
        table.autosaveTableColumns = true
        table.setAccessibilityLabel("Files")

        let coordinator = context.coordinator
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.openClicked)
        table.browser = browser
        table.menu = NSMenu()
        table.menu?.delegate = coordinator
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        coordinator.table = table
        // The table restores its saved sort order. Match it once this view update is over.
        Task { coordinator.tableView(table, sortDescriptorsDidChange: []) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(browser, items: browser.visible, selection: browser.selection)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        weak var table: KeyTable?
        private var browser: Browser
        private var items: [MTPObject] = []
        private var isUpdating = false

        init(_ browser: Browser) { self.browser = browser }

        func update(_ browser: Browser, items: [MTPObject], selection: Set<UInt32>) {
            guard let table else { return }
            isUpdating = true
            defer { isUpdating = false }
            self.browser = browser
            table.browser = browser
            if items != self.items {
                self.items = items
                table.reloadData()
            }
            let rows = IndexSet(items.indices.filter { selection.contains(items[$0].id) })
            if rows != table.selectedRowIndexes { table.selectRowIndexes(rows, byExtendingSelection: false) }
        }

        // MARK: Rows

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, items.indices.contains(row) else { return nil }
            let object = items[row], isName = column.identifier.rawValue == "name"
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView
                ?? Self.makeCell(column.identifier, hasIcon: isName)
            cell.textField?.stringValue = switch column.identifier.rawValue {
            case "name": object.name
            case "size": object.isFolder ? "--" : object.size.formatted(.byteCount(style: .file))
            case "kind": FileKind.name(for: object)
            default: object.modified?.formatted(date: .abbreviated, time: .shortened) ?? "--"
            }
            if isName {
                cell.imageView?.image = FileKind.icon(for: object)
                cell.toolTip = object.name
            }
            return cell
        }

        private static func makeCell(_ id: NSUserInterfaceItemIdentifier, hasIcon: Bool) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = hasIcon ? .byTruncatingMiddle : .byTruncatingTail
            text.translatesAutoresizingMaskIntoConstraints = false
            if !hasIcon {
                text.textColor = .secondaryLabelColor
                text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            }
            if id.rawValue == "size" { text.alignment = .right }
            cell.addSubview(text)
            cell.textField = text
            var leading = text.leadingAnchor.constraint(equalTo: cell.leadingAnchor)
            if hasIcon {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 16),
                    image.heightAnchor.constraint(equalToConstant: 16),
                ])
                leading = text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 4)
            }
            NSLayoutConstraint.activate([
                leading,
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
            column?.identifier.rawValue == "name" ? items[row].name : nil
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            guard let first = tableView.sortDescriptors.first, let key = first.key.flatMap(Browser.SortKey.init) else { return }
            browser.sort = (key, first.ascending)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let table else { return }
            browser.selection = Set(table.selectedRowIndexes.map { items[$0].id })
        }

        @objc func openClicked() {
            guard let table, items.indices.contains(table.clickedRow) else { return }
            browser.open(items[table.clickedRow])
        }

        // MARK: Dragging out

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            let object = items[row]
            let promise = FilePromise(object, browser)
            let provider = NSFilePromiseProvider(fileType: FileKind.type(for: object).identifier, delegate: promise)
            provider.userInfo = promise // The provider doesn't keep its delegate alive.
            return provider
        }

        // MARK: Dragging in

        func tableView(
            _ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
            proposedDropOperation operation: NSTableView.DropOperation
        ) -> NSDragOperation {
            guard info.draggingSource as? NSTableView !== tableView, !browser.isReadOnly else { return [] }
            if operation == .on, items.indices.contains(row), items[row].isFolder { return .copy }
            tableView.setDropRow(-1, dropOperation: .on) // The whole list: the folder on screen.
            return .copy
        }

        func tableView(
            _ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation
        ) -> Bool {
            let urls = info.draggingPasteboard.fileURLs
            guard !urls.isEmpty else { return false }
            browser.upload(urls, into: items.indices.contains(row) ? items[row] : nil)
            return true
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            let row = table.clickedRow
            // Like Finder: right-clicking outside the selection acts on that row only.
            if items.indices.contains(row), !table.selectedRowIndexes.contains(row) {
                table.selectRowIndexes([row], byExtendingSelection: false)
            }
            let browser = browser, objects = items.indices.contains(row) ? browser.selected : []
            func add(_ title: String, enabled: Bool = true, _ action: @escaping @MainActor () -> Void) {
                let item = NSMenuItem(title: title, action: #selector(runAction), keyEquivalent: "")
                item.target = self
                item.representedObject = action
                item.isEnabled = enabled
                menu.addItem(item)
            }
            menu.autoenablesItems = false
            if let only = objects.first, objects.count == 1 {
                add(only.isFolder ? "Open" : "Quick Look") { browser.open(only) }
            }
            if !objects.isEmpty {
                add("Save to Mac…") { browser.download(objects) }
                menu.addItem(.separator())
                if objects.count == 1 { add("Rename…", enabled: !browser.isReadOnly) { browser.namePrompt = .rename(objects[0]) } }
                add("Delete…", enabled: !browser.isReadOnly) { browser.deleting = objects }
                menu.addItem(.separator())
            }
            add("New folder…", enabled: !browser.isReadOnly) { browser.namePrompt = .newFolder }
        }

        @objc private func runAction(_ item: NSMenuItem) {
            (item.representedObject as? @MainActor () -> Void)?()
        }
    }
}

/// Adds Finder's keys that aren't menu shortcuts.
final class KeyTable: NSTableView {
    weak var browser: Browser?

    override func keyDown(with event: NSEvent) {
        guard let browser, event.modifierFlags.isDisjoint(with: [.command, .option, .control]),
              let first = browser.selected.first, browser.selected.count == 1
        else { return super.keyDown(with: event) }
        switch event.charactersIgnoringModifiers {
        case " ": browser.preview(first)
        case "\r" where !browser.isReadOnly: browser.namePrompt = .rename(first)
        default: super.keyDown(with: event)
        }
    }

    /// Copy in Finder, paste here.
    @objc func paste(_ sender: Any?) {
        browser?.upload(NSPasteboard.general.fileURLs)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste) { return browser?.isReadOnly == false && !NSPasteboard.general.fileURLs.isEmpty }
        return super.validateUserInterfaceItem(item)
    }
}

extension NSPasteboard {
    var fileURLs: [URL] {
        readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
}

/// Copies a dragged item off the phone once Finder says where it was dropped.
private final class FilePromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    private static let queue = OperationQueue()
    private let object: MTPObject
    private let browser: Browser

    init(_ object: MTPObject, _ browser: Browser) {
        (self.object, self.browser) = (object, browser)
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { object.localName }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping ((any Error)?) -> Void
    ) {
        nonisolated(unsafe) let finish = completionHandler
        Task { @MainActor [object, browser] in
            browser.fulfilPromise(object, at: url) { finish($0) }
        }
    }
}

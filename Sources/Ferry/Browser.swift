import AppKit
import MTPKit
import Observation

/// The folder on screen and how you got there.
@MainActor @Observable
final class Browser {
    struct Place: Hashable {
        var storage: UInt32
        var path: [MTPObject] = []
        var location: MTPLocation { MTPLocation(storage: storage, folder: path.last?.id) }
    }

    enum SortKey: String { case name, size, kind, modified }

    enum NamePrompt {
        case newFolder
        case rename(MTPObject)
    }

    struct PendingUpload {
        let urls: [URL]
        let location: MTPLocation
        let conflicts: [String]
    }

    private(set) var place = Place(storage: 0)
    private(set) var back: [Place] = []
    private(set) var forward: [Place] = []
    private(set) var items: [MTPObject] = []
    /// `items` after filtering and sorting.
    private(set) var visible: [MTPObject] = []
    private(set) var isLoading = false
    private(set) var loadError: String?

    var selection: Set<UInt32> = []
    var filter = "" { didSet { updateVisible() } }
    var showsHidden = UserDefaults.standard.bool(forKey: "showsHidden") {
        didSet {
            UserDefaults.standard.set(showsHidden, forKey: "showsHidden")
            updateVisible()
        }
    }
    var sort = (key: SortKey.name, ascending: true) { didSet { updateVisible() } }

    var namePrompt: NamePrompt?
    var pendingUpload: PendingUpload?
    var deleting: [MTPObject] = []
    var alert: String?
    var previewURL: URL?

    /// Weak because a menu or drag can outlive a phone that was just unplugged.
    private weak var phone: Phone?
    private var loading: Task<Void, Never>?
    /// Shows a folder immediately when you come back to it. The phone is still asked again.
    private var cache: [MTPLocation: [MTPObject]] = [:]

    init(phone: Phone) { self.phone = phone }

    // MARK: - Navigation

    var title: String {
        place.path.last?.name ?? phone?.storages.first { $0.id == place.storage }?.name ?? phone?.name ?? ""
    }

    var selected: [MTPObject] { visible.filter { selection.contains($0.id) } }
    var isReadOnly: Bool { phone?.storages.first { $0.id == place.storage }?.isReadOnly ?? true }

    /// Handles don't survive a reconnect, so everything remembered goes too.
    func start(at storage: UInt32) {
        (back, forward, cache) = ([], [], [:])
        show(Place(storage: storage))
    }

    func go(to new: Place) {
        guard new != place else { return }
        back.append(place)
        forward = []
        show(new)
    }

    func goBack() {
        guard let previous = back.popLast() else { return }
        forward.append(place)
        show(previous)
    }

    func goForward() {
        guard let next = forward.popLast() else { return }
        back.append(place)
        show(next)
    }

    func goUp() {
        guard !place.path.isEmpty else { return }
        go(to: Place(storage: place.storage, path: place.path.dropLast()))
    }

    func open(_ object: MTPObject) {
        if object.isFolder {
            go(to: Place(storage: place.storage, path: place.path + [object]))
        } else {
            preview(object)
        }
    }

    private func show(_ new: Place) {
        place = new
        selection = []
        filter = ""
        items = cache[new.location] ?? []
        updateVisible()
        reload()
    }

    func reload() {
        guard let device = phone?.device else { return }
        loading?.cancel()
        let location = place.location
        isLoading = true
        loading = Task {
            defer { if !Task.isCancelled { isLoading = false } }
            do {
                let result = try await device.list(location)
                guard !Task.isCancelled else { return }
                cache[location] = result
                loadError = nil
                if result != items {
                    items = result
                    updateVisible()
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                loadError = error.localizedDescription
            }
        }
    }

    private func updateVisible() {
        let sort = sort
        visible = items
            .filter { (showsHidden || !$0.name.hasPrefix(".")) && (filter.isEmpty || $0.name.localizedStandardContains(filter)) }
            .sorted { a, b in
                if a.isFolder != b.isFolder { return a.isFolder }
                let order: ComparisonResult = switch sort.key {
                case .name: .orderedSame
                case .size: a.size == b.size ? .orderedSame : a.size < b.size ? .orderedAscending : .orderedDescending
                case .kind: FileKind.name(for: a).localizedStandardCompare(FileKind.name(for: b))
                case .modified: (a.modified ?? .distantPast).compare(b.modified ?? .distantPast)
                }
                let result = order == .orderedSame ? a.name.localizedStandardCompare(b.name) : order
                return result == (sort.ascending ? .orderedAscending : .orderedDescending)
            }
        selection.formIntersection(visible.map(\.id))
    }

    // MARK: - Copying

    func download(_ objects: [MTPObject]) {
        guard !objects.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save"
        panel.message = objects.count == 1 ? "Choose where to save “\(objects[0].name)”." : "Choose where to save \(objects.count) items."
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        download(objects, into: directory)
    }

    func download(_ objects: [MTPObject], into directory: URL, completion: (@MainActor ((any Error)?) -> Void)? = nil) {
        guard let phone, let device = phone.device else { completion?(MTPError.disconnected); return }
        phone.transfers.add(
            objects.count == 1 ? objects[0].name : "\(objects.count) items", toPhone: false,
            files: objects.count { !$0.isFolder }, bytes: objects.reduce(0) { $0 + $1.size }, completion: completion
        ) { try await device.download(objects, into: directory, report: $0) }
    }

    /// Finder asks for this when something is dropped on it.
    func fulfilPromise(_ object: MTPObject, at url: URL, completion: @escaping @MainActor ((any Error)?) -> Void) {
        if FileManager.default.fileExists(atPath: url.path) {
            return download([object], into: url.deletingLastPathComponent(), completion: completion)
        }
        guard let phone, let device = phone.device else { return completion(MTPError.disconnected) }
        phone.transfers.add(
            object.name, toPhone: false, files: object.isFolder ? 0 : 1, bytes: object.size, completion: completion
        ) { try await device.download(object, to: url, report: $0) }
    }

    static let previewFolder = FileManager.default.temporaryDirectory.appending(path: "Ferry Previews")

    func preview(_ object: MTPObject) {
        guard !object.isFolder else { return }
        let folder = Self.previewFolder.appending(path: UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch { return alert = error.localizedDescription }
        download([object], into: folder) { [weak self] error in
            if error == nil { self?.previewURL = folder.appending(path: object.localName) }
        }
    }

    func chooseFilesToUpload() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Copy to phone"
        guard panel.runModal() == .OK else { return }
        upload(panel.urls)
    }

    func upload(_ urls: [URL], into folder: MTPObject? = nil) {
        guard let device = phone?.device, !urls.isEmpty, !isReadOnly else { return }
        let location = folder.map { MTPLocation(storage: $0.storage, folder: $0.id) } ?? place.location
        Task {
            do {
                let conflicts = try await device.conflicts(urls, at: location)
                if conflicts.isEmpty {
                    startUpload(urls, to: location, policy: .keepBoth)
                } else {
                    pendingUpload = PendingUpload(urls: urls, location: location, conflicts: conflicts)
                }
            } catch { alert = error.localizedDescription }
        }
    }

    func resolve(_ pending: PendingUpload, _ policy: ConflictPolicy) {
        startUpload(pending.urls, to: pending.location, policy: policy)
    }

    private func startUpload(_ urls: [URL], to location: MTPLocation, policy: ConflictPolicy) {
        guard let phone, let device = phone.device else { return }
        phone.transfers.add(
            urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items", toPhone: true, files: 0, bytes: 0
        ) { try await device.upload(urls, to: location, policy: policy, report: $0) }
    }

    // MARK: - Changing

    func commit(_ prompt: NamePrompt, name: String) {
        let location = place.location
        change { device in
            switch prompt {
            case .newFolder: try await device.createFolder(name, in: location)
            case .rename(let object) where object.name != name: try await device.rename(object.id, to: name)
            case .rename: break
            }
        }
    }

    func delete(_ objects: [MTPObject]) {
        change { device in
            for object in objects { try await device.delete(object.id) }
        }
    }

    private func change(_ body: @escaping @Sendable (MTPDevice) async throws -> Void) {
        guard let device = phone?.device else { return }
        Task {
            do { try await body(device) } catch { alert = error.localizedDescription }
            reload()
        }
    }
}

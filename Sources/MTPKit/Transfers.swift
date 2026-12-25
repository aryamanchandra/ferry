import Foundation

public enum ConflictPolicy: Sendable {
    /// Files are replaced, folders are merged.
    case replace
    case keepBoth
    case skip
}

public enum TransferUpdate: Sendable {
    /// Sent once, when everything to copy is known.
    case planned(files: Int, bytes: Int64)
    case started(name: String)
    /// Bytes since the last update.
    case moved(Int64)
    case finishedFile
}

public struct TransferFailure: Identifiable, Sendable {
    public let id = UUID()
    public let name: String
    public let message: String

    public init(name: String, message: String) {
        (self.name, self.message) = (name, message)
    }
}

public typealias TransferReport = @Sendable (TransferUpdate) -> Void

/// Copying files and folders. One bad file is reported and skipped. Losing the phone, a full disk
/// or cancelling ends the whole copy.
extension MTPDevice {
    // MARK: Phone to Mac

    public func download(_ objects: [MTPObject], into directory: URL, report: @escaping TransferReport) async throws -> [TransferFailure] {
        var targets: [(MTPObject, URL)] = []
        var taken: Set<String> = []
        for object in objects {
            let name = uniqueName(LocalName.sanitized(object.name)) {
                taken.contains($0.lowercased()) || exists(directory.appending(path: $0))
            }
            taken.insert(name.lowercased())
            targets.append((object, directory.appending(path: name)))
        }
        return try await download(targets, report: report)
    }

    /// Copies to exactly `url`, which must not exist yet.
    public func download(_ object: MTPObject, to url: URL, report: @escaping TransferReport) async throws -> [TransferFailure] {
        try await download([(object, url)], report: report)
    }

    private func download(_ targets: [(MTPObject, URL)], report: @escaping TransferReport) async throws -> [TransferFailure] {
        var failures: [TransferFailure] = []
        var plan: [(object: MTPObject, url: URL)] = []
        var pending = Array(targets.reversed())
        while let (object, url) = pending.popLast() {
            plan.append((object, url))
            guard object.isFolder else { continue }
            do {
                var taken: Set<String> = []
                for child in try await list(MTPLocation(storage: object.storage, folder: object.id)) {
                    let name = uniqueName(LocalName.sanitized(child.name)) { taken.contains($0.lowercased()) }
                    taken.insert(name.lowercased())
                    pending.append((child, url.appending(path: name)))
                }
            } catch {
                failures.append(try failure(object.name, error))
            }
        }
        let files = plan.filter { !$0.object.isFolder }
        let bytes = files.reduce(0) { $0 + $1.object.size }
        report(.planned(files: files.count, bytes: bytes))
        if let directory = targets.first?.1.deletingLastPathComponent(), let free = freeSpace(directory), bytes > free {
            throw MTPError.macFull(needed: bytes, available: free)
        }

        for (object, url) in plan {
            try Task.checkCancellation()
            do {
                if object.isFolder {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                } else {
                    report(.started(name: object.name))
                    try await downloadFile(object, to: url, report: report)
                    report(.finishedFile)
                }
            } catch {
                failures.append(try failure(object.name, error))
            }
        }
        // Last, because adding files to a folder changes its date.
        for (object, url) in plan where object.isFolder { setDate(object.modified, on: url) }
        return failures
    }

    private func downloadFile(_ object: MTPObject, to url: URL, report: @escaping TransferReport) async throws {
        // Written under a temporary name so a half-copied file never looks finished.
        let partial = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).ferry-partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        defer { try? FileManager.default.removeItem(at: partial) }
        let file = try FileHandle(forWritingTo: partial)
        defer { try? file.close() }

        var written: Int64 = 0
        try await readFile(object) { data in
            try file.write(contentsOf: data)
            written += Int64(data.count)
            report(.moved(Int64(data.count)))
        }
        guard written == object.size else { throw MTPError.incomplete }
        try file.close()
        setDate(object.modified, on: partial)
        try FileManager.default.moveItem(at: partial, to: url)
    }

    // MARK: Mac to phone

    /// Names in `urls` that already exist at `location`.
    public func conflicts(_ urls: [URL], at location: MTPLocation) async throws -> [String] {
        let existing = Set(try await list(location).map { $0.name.lowercased() })
        return urls.map { PhoneName.sanitized($0.lastPathComponent) }.filter { existing.contains($0.lowercased()) }
    }

    public func upload(
        _ urls: [URL], to location: MTPLocation, policy: ConflictPolicy, report: @escaping TransferReport
    ) async throws -> [TransferFailure] {
        var failures: [TransferFailure] = []
        let items = urls.compactMap { url -> LocalItem? in
            do { return try LocalItem(url, failures: &failures) } catch {
                failures.append(TransferFailure(name: url.lastPathComponent, message: error.localizedDescription))
                return nil
            }
        }
        let bytes = items.reduce(0) { $0 + $1.totalSize }
        report(.planned(files: items.reduce(0) { $0 + $1.fileCount }, bytes: bytes))
        // Skipped files need no space, so let the phone decide in that case.
        if policy != .skip, let storage = try storages().first(where: { $0.id == location.storage }), bytes > storage.free {
            throw MTPError.notEnoughSpace(needed: bytes, available: storage.free)
        }
        try await upload(items, to: location, existing: try await list(location), policy: policy, report: report, failures: &failures)
        return failures
    }

    private func upload(
        _ items: [LocalItem], to location: MTPLocation, existing: [MTPObject], policy: ConflictPolicy,
        report: @escaping TransferReport, failures: inout [TransferFailure]
    ) async throws {
        // Android's shared storage ignores case, so "IMG.jpg" and "img.JPG" are the same file.
        var present = Dictionary(existing.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        var taken = Set(present.keys)

        for item in items {
            try Task.checkCancellation()
            var name = PhoneName.sanitized(item.url.lastPathComponent)
            var old = present[name.lowercased()]
            do {
                if old != nil || taken.contains(name.lowercased()) {
                    switch policy {
                    case .skip:
                        item.skip(report)
                        continue
                    // Replacing only ever applies to something of the same kind that was there before this copy.
                    case .replace where old?.isFolder == item.isFolder:
                        break
                    case .replace, .keepBoth:
                        name = uniqueName(name) { taken.contains($0.lowercased()) }
                        old = nil
                    }
                }
                taken.insert(name.lowercased())
                present[name.lowercased()] = nil

                if let children = item.children {
                    let folder = try old?.id ?? createFolder(name, in: location)
                    let inside = MTPLocation(storage: location.storage, folder: folder)
                    let contents = old == nil ? [] : try await list(inside)
                    try await upload(children, to: inside, existing: contents, policy: policy, report: report, failures: &failures)
                } else {
                    report(.started(name: item.url.lastPathComponent))
                    try uploadFile(item, as: name, replacing: old, in: location, report: report)
                    report(.finishedFile)
                    await Task.yield()
                }
            } catch {
                failures.append(try failure(item.url.lastPathComponent, error))
            }
        }
    }

    private func uploadFile(
        _ item: LocalItem, as name: String, replacing old: MTPObject?, in location: MTPLocation, report: @escaping TransferReport
    ) throws {
        let file = try FileHandle(forReadingFrom: item.url)
        defer { try? file.close() }
        // The size was read during planning. The phone needs the exact size up front.
        let size = Int64(try file.seekToEnd())
        try file.seek(toOffset: 0)

        // The old file is only removed once the new one has fully arrived.
        let sendAs = old == nil ? name : "ferry-\(UUID().uuidString).tmp"
        let handle = try writeFile(sendAs, size: size, modified: item.modified, in: location) { count in
            var data = try file.read(upToCount: count) ?? Data()
            while data.count < count, let more = try file.read(upToCount: count - data.count), !more.isEmpty { data += more }
            report(.moved(Int64(data.count)))
            return data
        }
        guard let old else { return }
        do {
            try delete(old.id)
        } catch {
            try? delete(handle)
            throw error
        }
        try rename(handle, to: name)
    }

    // MARK: Helpers

    /// Turns an error into a reported failure, or rethrows it when carrying on is pointless.
    private func failure(_ name: String, _ error: any Error) throws -> TransferFailure {
        switch error {
        case is CancellationError, MTPError.disconnected, MTPError.timeout, MTPError.usb,
             MTPError.response(ResponseCode.storeFull), CocoaError.fileWriteOutOfSpace, POSIXError.ENOSPC:
            throw error
        default:
            return TransferFailure(name: name, message: error.localizedDescription)
        }
    }

    /// The first figure counts space macOS can clear, but is zero on disks where it doesn't apply.
    private func freeSpace(_ url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys), let plain = values.volumeAvailableCapacity else { return nil }
        return max(values.volumeAvailableCapacityForImportantUsage ?? 0, Int64(plain))
    }

    private func exists(_ url: URL) -> Bool { (try? url.checkResourceIsReachable()) ?? false }

    private func setDate(_ date: Date?, on url: URL) {
        guard let date else { return }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}

/// A file or folder on the Mac, read before copying so the total is known.
private struct LocalItem {
    let url: URL
    let size: Int64
    let modified: Date?
    let children: [LocalItem]?

    var isFolder: Bool { children != nil }
    var totalSize: Int64 { children?.reduce(0) { $0 + $1.totalSize } ?? size }
    var fileCount: Int { children?.reduce(0) { $0 + $1.fileCount } ?? 1 }

    init(_ url: URL, failures: inout [TransferFailure]) throws {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let values = try url.resourceValues(forKeys: keys)
        self.url = url
        modified = values.contentModificationDate
        if values.isDirectory == true {
            size = 0
            var items: [LocalItem] = []
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where child.lastPathComponent != ".DS_Store" {
                do {
                    items.append(try LocalItem(child, failures: &failures))
                } catch {
                    failures.append(TransferFailure(name: child.lastPathComponent, message: error.localizedDescription))
                }
            }
            children = items
        } else if values.isRegularFile == true {
            size = Int64(values.fileSize ?? 0)
            children = nil
        } else {
            // Following links inside a folder could loop forever.
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSLocalizedDescriptionKey: "Links and special files can’t be copied to a phone."])
        }
    }

    func skip(_ report: TransferReport) {
        if let children { return children.forEach { $0.skip(report) } }
        report(.moved(size))
        report(.finishedFile)
    }
}

import AppKit
import MTPKit
import UniformTypeIdentifiers

/// Icons and kind names, as Finder would show them. Looked up once per file extension.
@MainActor
enum FileKind {
    private static var types: [String: UTType] = [:]
    private static var icons: [String: NSImage] = [:]

    private static func key(_ object: MTPObject) -> String {
        object.isFolder ? "/" : (object.name as NSString).pathExtension.lowercased()
    }

    static func type(for object: MTPObject) -> UTType {
        let key = key(object)
        if let type = types[key] { return type }
        let type = object.isFolder ? .folder : UTType(filenameExtension: key) ?? .data
        types[key] = type
        return type
    }

    static func icon(for object: MTPObject) -> NSImage {
        let key = key(object)
        if let icon = icons[key] { return icon }
        let icon = NSWorkspace.shared.icon(for: type(for: object))
        icons[key] = icon
        return icon
    }

    static func name(for object: MTPObject) -> String {
        if object.isFolder { return "Folder" }
        let ext = key(object)
        return type(for: object).localizedDescription ?? (ext.isEmpty ? "Document" : "\(ext.uppercased()) file")
    }
}

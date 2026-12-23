import Foundation

/// File names crossing between two systems with different rules.
enum PhoneName {
    /// Android's shared storage rejects these, often with nothing more than "general error".
    private static let forbidden = Set("\"*/:<>?\\|")

    static func validated(_ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", name.utf16.count <= 254, name.utf8.count <= 255,
              !name.contains(where: isForbidden)
        else { throw MTPError.invalidName }
        return name
    }

    /// Closest name the phone accepts. macOS may hand out decomposed accents, so those are composed too.
    static func sanitized(_ name: String) -> String {
        String(name.precomposedStringWithCanonicalMapping.map { isForbidden($0) ? "_" : $0 })
    }

    private static func isForbidden(_ c: Character) -> Bool {
        forbidden.contains(c) || c.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
}

enum LocalName {
    /// The phone picks these names, so they must never be able to point outside the destination folder.
    static func sanitized(_ name: String) -> String {
        let clean = String(name.map { $0 == "/" || $0 == "\0" ? "_" : $0 })
        return ["", ".", ".."].contains(clean) ? "Untitled" : clean
    }
}

/// `photo.jpg` → `photo 2.jpg`, counting up until `isTaken` says no.
func uniqueName(_ name: String, isTaken: (String) -> Bool) -> String {
    guard isTaken(name) else { return name }
    let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
    for n in 2... {
        let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
        if !isTaken(candidate) { return candidate }
    }
    fatalError("unreachable")
}

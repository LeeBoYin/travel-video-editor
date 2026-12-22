import Foundation

struct MediaFile: Identifiable, Hashable {
    let url: URL
    let relativePath: String

    var id: URL { url }
}

enum MediaFolder {
    static func files(in folder: URL) throws -> [MediaFile] {
        let hasAccess = folder.startAccessingSecurityScopedResource()
        defer { if hasAccess { folder.stopAccessingSecurityScopedResource() } }

        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        let root = folder.standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw CocoaError(.fileReadUnknown)
        }

        var files: [MediaFile] = []
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            guard ["mov", "mp4"].contains(url.pathExtension.lowercased()) else { continue }
            let values = try url.resourceValues(forKeys: Set(keys))
            let path = url.standardizedFileURL.path
            guard values.isRegularFile == true, values.isSymbolicLink != true, path.hasPrefix(prefix) else { continue }
            let relativePath = String(path.dropFirst(prefix.count))
            files.append(MediaFile(url: url, relativePath: relativePath))
        }
        if let enumerationError { throw enumerationError }
        return files.sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
    }
}

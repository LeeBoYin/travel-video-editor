import AVFoundation

struct MediaFile: Identifiable, Hashable {
    let url: URL
    let location: Project.Location
    var fileSize: Int64? = nil
    /// The camera's shooting time once read, else the file's own date.
    var captured: Date? = nil
    /// A small copy the camera recorded next to the original. Only for quick previews.
    var proxy: URL? = nil

    var id: URL { url }
    var relativePath: String { location.path }
}

enum MediaFolder {
    static func files(in folder: URL, id: UUID) throws -> [MediaFile] {
        let hasAccess = folder.startAccessingSecurityScopedResource()
        defer { if hasAccess { folder.stopAccessingSecurityScopedResource() } }

        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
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
        var proxies: [String: URL] = [:]
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let type = url.pathExtension.lowercased()
            guard type == "mov" || type == "mp4" || proxyTypes.contains(type) else { continue }
            let values = try url.resourceValues(forKeys: Set(keys))
            let path = url.standardizedFileURL.path
            guard values.isRegularFile == true, values.isSymbolicLink != true, path.hasPrefix(prefix) else { continue }
            let relativePath = String(path.dropFirst(prefix.count))
            if proxyTypes.contains(type) {
                proxies[proxyKey(relativePath)] = url
            } else {
                files.append(MediaFile(url: url, location: .init(folder: id, path: relativePath),
                                       fileSize: values.fileSize.map(Int64.init),
                                       captured: values.contentModificationDate.map(wholeSeconds)))
            }
        }
        for index in files.indices { files[index].proxy = proxies[proxyKey(files[index].relativePath)] }
        if let enumerationError { throw enumerationError }
        return files.sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
    }

    static let proxyTypes: Set = ["lrf", "lrv"]

    /// DJI names the copy like the original. Insta360 swaps the VID_ prefix for LRV_.
    private static func proxyKey(_ path: String) -> String {
        let bare = (path as NSString).deletingPathExtension.lowercased() as NSString
        let name = bare.lastPathComponent
        let clip = ["vid_", "lrv_"].contains(String(name.prefix(4))) ? "vid_" + name.dropFirst(4) : name
        return (bare.deletingLastPathComponent as NSString).appendingPathComponent(clip)
    }

    private static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    /// Reads the shooting time from each file. Files without one keep the file date.
    static func datingCaptures(of files: [MediaFile], except known: Set<Project.Location>) async -> [MediaFile] {
        var result = files
        let pending = files.indices.filter { !known.contains(files[$0].location) }
        await withTaskGroup(of: (Int, Date?).self) { group in
            var waiting = pending.makeIterator()
            func addNext() {
                guard let index = waiting.next() else { return }
                let url = files[index].url
                group.addTask {
                    let item = try? await AVURLAsset(url: url).load(.creationDate)
                    return (index, try? await item?.load(.dateValue))
                }
            }
            for _ in 0..<16 { addNext() }
            for await (index, date) in group {
                if let date { result[index].captured = wholeSeconds(date) }
                addNext()
            }
        }
        return result
    }

    /// Nil when the file is outside the folder.
    static func relativePath(of url: URL, in folder: URL) -> String? {
        let root = folder.standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }
}

extension URL {
    /// Also true for the folder itself.
    func contains(_ other: URL) -> Bool {
        standardizedFileURL.path == other.standardizedFileURL.path
            || MediaFolder.relativePath(of: other, in: self) != nil
    }
}

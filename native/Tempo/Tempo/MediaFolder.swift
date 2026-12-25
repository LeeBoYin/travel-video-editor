import AVFoundation
import ImageIO

struct MediaFile: Identifiable, Hashable {
    let url: URL
    let location: Project.Location
    var fileSize: Int64? = nil
    /// The camera's shooting time once read, else the file's own date.
    var captured: Date? = nil
    var info: Project.Source.Info? = nil
    /// A small copy the camera recorded next to the original. Only for quick previews.
    var proxy: URL? = nil

    var id: URL { url }
    var relativePath: String { location.path }
}

/// A photo beside the footage. It is offered on the storyboard, not in the library.
struct PhotoFile: Identifiable, Hashable {
    let url: URL
    let location: Project.Location
    var captured: Date?
    var latitude: Double?
    var longitude: Double?
    var altitude: Double?

    var id: Project.Location { location }
    var name: String { url.lastPathComponent }
    var place: Project.Place? {
        latitude.flatMap { latitude in longitude.map { Project.Place(latitude: latitude, longitude: $0, altitude: altitude) } }
    }
}

/// Everything in a folder that Tempo can use.
struct FolderListing {
    var videos: [MediaFile] = []
    var photos: [PhotoFile] = []
    var activities: [MediaFile] = []
}

enum MediaFolder {
    static let photoTypes: Set = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "dng", "raf", "arw", "cr3", "nef"]

    static func files(in folder: URL, id: UUID) throws -> [MediaFile] { try listing(of: folder, id: id).videos }

    static func listing(of folder: URL, id: UUID) throws -> FolderListing {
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

        var files: [MediaFile] = [], photos: [PhotoFile] = [], activities: [MediaFile] = []
        var proxies: [String: URL] = [:]
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let type = url.pathExtension.lowercased()
            let isVideo = type == "mov" || type == "mp4"
            guard isVideo || proxyTypes.contains(type) || photoTypes.contains(type) || ActivityFile.types.contains(type) else { continue }
            let values = try url.resourceValues(forKeys: Set(keys))
            let path = url.standardizedFileURL.path
            guard values.isRegularFile == true, values.isSymbolicLink != true, path.hasPrefix(prefix) else { continue }
            let relativePath = String(path.dropFirst(prefix.count))
            if proxyTypes.contains(type) {
                proxies[proxyKey(relativePath)] = url
            } else if photoTypes.contains(type) {
                photos.append(PhotoFile(url: url, location: .init(folder: id, path: relativePath),
                                        captured: values.contentModificationDate.map(wholeSeconds)))
            } else {
                let file = MediaFile(url: url, location: .init(folder: id, path: relativePath),
                                     fileSize: values.fileSize.map(Int64.init),
                                     captured: values.contentModificationDate.map(wholeSeconds))
                if isVideo { files.append(file) } else { activities.append(file) }
            }
        }
        for index in files.indices { files[index].proxy = proxies[proxyKey(files[index].relativePath)] }
        if let enumerationError { throw enumerationError }
        func byPath(_ a: MediaFile, _ b: MediaFile) -> Bool { a.relativePath.utf8.lexicographicallyPrecedes(b.relativePath.utf8) }
        return FolderListing(videos: files.sorted(by: byPath), photos: photos, activities: activities.sorted(by: byPath))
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

    /// Reads when, where and with what each file was filmed. Files without a time keep the file date.
    static func readingInfo(of files: [MediaFile], except known: Set<Project.Location>) async -> [MediaFile] {
        var result = files
        let pending = files.indices.filter { !known.contains(files[$0].location) }
        await withTaskGroup(of: (Int, (Date?, Project.Source.Info)).self) { group in
            var waiting = pending.makeIterator()
            func addNext() {
                guard let index = waiting.next() else { return }
                let url = files[index].url
                group.addTask { (index, await info(of: url)) }
            }
            for _ in 0..<16 { addNext() }
            for await (index, (date, info)) in group {
                if let date { result[index].captured = wholeSeconds(date) }
                result[index].info = info
                addNext()
            }
        }
        return result
    }

    /// The camera's own date with its time zone, then the date in the file header, then the one in the name.
    private static func info(of url: URL) async -> (Date?, Project.Source.Info) {
        var info = Project.Source.Info()
        let asset = AVURLAsset(url: url)
        let items = (try? await asset.load(.metadata)) ?? []
        func text(_ ids: [AVMetadataIdentifier]) async -> String? {
            for id in ids {
                for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id) {
                    if let value = try? await item.load(.stringValue), !value.isEmpty { return value }
                }
            }
            return nil
        }
        info.camera = await text([.quickTimeMetadataModel, .quickTimeUserDataModel, .commonIdentifierModel])
        info.place = await text([.quickTimeMetadataLocationISO6709, .quickTimeUserDataLocationISO6709, .commonIdentifierLocation]).flatMap(place)
        let written = await text([.quickTimeMetadataCreationDate])
        if let written, let (date, zone) = zonedDate(written) {
            info.zone = zone
            return (date, info)
        }
        let header = try? await asset.load(.creationDate)?.load(.dateValue)
        let named = nameDate(url.deletingPathExtension().lastPathComponent)
        // Cameras without a clock write a date long before they were made.
        guard let header, header.timeIntervalSince1970 > 946_684_800 else {
            if named != nil { info.localClock = true }
            return (named, info)
        }
        if let named {
            let away = named.timeIntervalSince(header), quarter = (away / 900).rounded() * 900
            if abs(away) < 90 { info.localClock = true }
            else if abs(away - quarter) < 90, abs(quarter) <= 14 * 3600 { info.zone = Int(quarter) }
        }
        return (header, info)
    }

    /// The date with its distance from GMT, as in 2026-08-14T05:12:33+0900.
    static func zonedDate(_ text: String) -> (Date, Int)? {
        guard let match = text.firstMatch(of: /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?(?:(Z)|([+-])(\d{2}):?(\d{2}))$/),
              let local = try? Date(match.1 + "Z", strategy: .iso8601) else { return nil }
        guard let sign = match.3, let hours = match.4.flatMap({ Int($0) }), let minutes = match.5.flatMap({ Int($0) }) else { return (local, 0) }
        let zone = (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60)
        return (local.addingTimeInterval(TimeInterval(-zone)), zone)
    }

    /// A local time in the file name, returned as if it were GMT.
    static func nameDate(_ name: String) -> Date? {
        guard let match = name.firstMatch(of: /(20\d{2})[-_.]?(\d{2})[-_.]?(\d{2})[-_ .T]?(\d{2})[-_.]?(\d{2})[-_.]?(\d{2})/) else { return nil }
        return try? Date("\(match.1)-\(match.2)-\(match.3)T\(match.4):\(match.5):\(match.6)Z", strategy: .iso8601)
    }

    private static func place(_ text: String) -> Project.Place? {
        guard let match = text.firstMatch(of: /^([+-][\d.]+)([+-][\d.]+)([+-][\d.]+)?/),
              let latitude = Double(match.1), let longitude = Double(match.2),
              abs(latitude) <= 90, abs(longitude) <= 180, latitude != 0 || longitude != 0 else { return nil }
        return .init(latitude: latitude, longitude: longitude, altitude: match.3.flatMap { Double($0) })
    }

    /// When and where photos were taken. `zone` is used for cameras that write local time alone.
    static func readingPhotos(_ photos: [PhotoFile], zone: Int) async -> [PhotoFile] {
        await Task.detached(priority: .utility) {
            photos.map { photo in
                guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(photo.url as CFURL, nil),
                      let all = CGImageSourceCopyPropertiesAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any]
                else { return photo }
                var photo = photo
                if let exif = all[kCGImagePropertyExifDictionary] as? [CFString: Any],
                   let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
                   let match = text.firstMatch(of: /^(\d{4}):(\d{2}):(\d{2}) (\d{2}:\d{2}:\d{2})/) {
                    let offset = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String
                    if let (date, _) = zonedDate("\(match.1)-\(match.2)-\(match.3)T\(match.4)" + (offset ?? "Z")) {
                        photo.captured = offset == nil ? date.addingTimeInterval(TimeInterval(-zone)) : date
                    }
                }
                if let gps = all[kCGImagePropertyGPSDictionary] as? [CFString: Any],
                   let latitude = gps[kCGImagePropertyGPSLatitude] as? Double, let longitude = gps[kCGImagePropertyGPSLongitude] as? Double {
                    photo.latitude = gps[kCGImagePropertyGPSLatitudeRef] as? String == "S" ? -latitude : latitude
                    photo.longitude = gps[kCGImagePropertyGPSLongitudeRef] as? String == "W" ? -longitude : longitude
                    photo.altitude = gps[kCGImagePropertyGPSAltitude] as? Double
                }
                return photo
            }
        }.value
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

import Foundation

/// Permission to use a file or folder the user picked, for as long as this object lives.
final class MediaFolderAccess {
    let url: URL
    private let hasAccess: Bool

    init(_ url: URL) {
        self.url = url
        hasAccess = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasAccess { url.stopAccessingSecurityScopedResource() }
    }
}

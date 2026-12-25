import Foundation
import Observation

/// The open project. All edits go through `edit`, which records undo and schedules a save.
@MainActor @Observable
final class ProjectStore {
    enum SaveState: Equatable {
        case saved, pending
        case failed(String)
    }

    struct Recovery: Identifiable {
        let id = UUID()
        let reason: String
        let candidates: [ProjectDisk.Candidate]
    }

    private(set) var folder: URL?
    private(set) var files: [MediaFile] = []
    private(set) var project = Project()
    private(set) var saveState = SaveState.saved
    private(set) var opening = false
    private(set) var error: String?
    var recovery: Recovery?
    /// The window's manager, so Edit > Undo and text fields keep their standard behavior.
    @ObservationIgnored weak var undoManager: UndoManager?

    @ObservationIgnored private let bookmarks: FolderBookmarks
    @ObservationIgnored private let makeDisk: @Sendable (URL) -> ProjectDisk
    @ObservationIgnored private var disk: ProjectDisk?
    @ObservationIgnored private var access: MediaFolderAccess?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?
    @ObservationIgnored private var gesture: String?
    @ObservationIgnored private var generation = 0

    init(bookmarks: FolderBookmarks = .init(),
         makeDisk: @escaping @Sendable (URL) -> ProjectDisk = { ProjectDisk(folder: $0) }) {
        self.bookmarks = bookmarks
        self.makeDisk = makeDisk
    }

    var isReady: Bool { disk != nil && !opening && recovery == nil && error == nil }

    // MARK: Opening

    func reopenLast() async {
        guard folder == nil, let url = bookmarks.folder() else { return }
        await open(url)
    }

    func open(_ url: URL) async {
        await flush()
        generation += 1
        let token = generation
        undoManager?.removeAllActions(withTarget: self)
        gesture = nil
        access = MediaFolderAccess(url)
        folder = url
        files = []
        project = Project()
        saveState = .saved
        recovery = nil
        error = nil
        opening = true
        defer { if token == generation { opening = false } }
        let disk = makeDisk(url)
        self.disk = disk
        do {
            let listing = try await Task.detached { try MediaFolder.files(in: url) }.value
            let loaded = try await disk.load()
            guard token == generation else { return }
            files = listing
            bookmarks.remember(url)
            switch loaded {
            case .empty: adopt(Project())
            case .project(let project): adopt(project)
            case let .damaged(reason, candidates): recovery = Recovery(reason: reason, candidates: candidates)
            }
        } catch {
            guard token == generation else { return }
            self.error = error.localizedDescription
        }
    }

    /// Nil starts over. The damaged file is set aside, not deleted.
    func recover(with candidate: ProjectDisk.Candidate?) async {
        guard let disk, recovery != nil else { return }
        let token = generation
        let chosen = candidate?.project ?? Project()
        do {
            try await disk.recover(with: chosen)
            guard token == generation else { return }
            recovery = nil
            adopt(chosen)
        } catch {
            guard token == generation else { return }
            recovery = nil
            self.error = error.localizedDescription
        }
    }

    private func adopt(_ loaded: Project) {
        project = loaded
        project.merge(files)
        if project != loaded { scheduleSave() }
    }

    // MARK: Editing

    /// Pass the same `gesture` while a drag continues to get one undo step, then call `endGesture`.
    func edit(_ name: String, gesture: String? = nil, _ change: (inout Project) -> Void) {
        guard isReady else { return }
        var next = project
        change(&next)
        guard next != project else { return }
        let continues = gesture != nil && gesture == self.gesture
        self.gesture = gesture
        if !continues { registerUndo(name, restoring: project) }
        project = next
        scheduleSave()
    }

    func endGesture() { gesture = nil }

    private func registerUndo(_ name: String, restoring old: Project) {
        undoManager?.registerUndo(withTarget: self) { store in
            MainActor.assumeIsolated {
                store.gesture = nil
                store.registerUndo(name, restoring: store.project)
                store.project = old
                store.scheduleSave()
            }
        }
        undoManager?.setActionName(name)
    }

    // MARK: Music

    var songURL: URL? {
        guard let song = project.song else { return nil }
        return song.path.flatMap { path in folder?.appending(path: path) } ?? bookmarks.song(song.id)
    }

    func setSong(_ url: URL?) {
        guard let url, let folder else {
            edit("移除配樂") { $0.setSong(nil) }
            return
        }
        var track = Project.Track(name: url.lastPathComponent)
        track.path = MediaFolder.relativePath(of: url, in: folder)
        if track.path == nil { bookmarks.remember(url, song: track.id) }
        edit("選擇配樂") { $0.setSong(track) }
    }

    // MARK: Saving

    private func scheduleSave() {
        saveState = .pending
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            await self?.save()
        }
    }

    /// Writes the newest state now. Call before closing the folder or quitting.
    func flush() async {
        saveTask?.cancel()
        saveTask = nil
        if saveState != .saved { await save() }
    }

    private func save() async {
        // One write at a time, always of the latest state.
        while let writing { await writing.value }
        guard let disk, saveState != .saved else { return }
        let snapshot = project, token = generation
        let task = Task {
            let failure: String?
            do {
                try await disk.save(snapshot)
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            writing = nil
            guard token == generation else { return }
            if let failure { saveState = .failed(failure) }
            else if project == snapshot { saveState = .saved }
        }
        writing = task
        await task.value
    }

    func reload() async {
        guard let folder else { return }
        saveTask?.cancel()
        saveState = .saved // Discards unsaved edits, as the user asked.
        await open(folder)
    }
}

/// Folder and song permissions belong to this Mac and this app, so they stay out of the project file.
struct FolderBookmarks: @unchecked Sendable {
    var defaults = UserDefaults.standard
    private static let folderKey = "lastFolder", songsKey = "songBookmarks"

    func remember(_ url: URL) {
        if let data = bookmark(url) { defaults.set(data, forKey: Self.folderKey) }
    }

    func remember(_ url: URL, song: UUID) {
        guard let data = bookmark(url) else { return }
        var songs = defaults.dictionary(forKey: Self.songsKey) ?? [:]
        songs[song.uuidString] = data
        defaults.set(songs, forKey: Self.songsKey)
    }

    func folder() -> URL? {
        defaults.data(forKey: Self.folderKey).flatMap { resolve($0) { remember($0) } }
    }

    func song(_ id: UUID) -> URL? {
        (defaults.dictionary(forKey: Self.songsKey)?[id.uuidString] as? Data)
            .flatMap { resolve($0) { remember($0, song: id) } }
    }

    private func bookmark(_ url: URL) -> Data? {
        let access = MediaFolderAccess(url)
        return withExtendedLifetime(access) {
            try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    private func resolve(_ data: Data, refresh: (URL) -> Void) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale { refresh(url) }
        return url
    }
}

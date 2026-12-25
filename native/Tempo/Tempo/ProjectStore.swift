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
    private(set) var project = Project() { didSet { catalog = Catalog(project, files: files) } }
    /// The project in the order the picking and storyboard views show it.
    private(set) var catalog = Catalog()
    private(set) var saveState = SaveState.saved
    private(set) var opening = false
    private(set) var error: String?
    /// Sources that could not be read in this session.
    private(set) var unreadable: Set<UUID> = []
    var recovery: Recovery?
    /// The window's manager, so Edit > Undo and text fields keep their standard behavior.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// Called after undo or redo with the state before and after.
    @ObservationIgnored var didRestore: ((Project, Project) -> Void)?

    @ObservationIgnored private let bookmarks: FolderBookmarks
    @ObservationIgnored private let makeDisk: @Sendable (URL) -> ProjectDisk
    @ObservationIgnored private var disk: ProjectDisk?
    @ObservationIgnored private var access: MediaFolderAccess?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var gesture: String?
    /// The project before the drag in progress. Saving and undo do not see the states in between.
    @ObservationIgnored private var draftOrigin: Project?
    @ObservationIgnored private var draftName = ""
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
        draftOrigin = nil
        access = MediaFolderAccess(url)
        folder = url
        reading?.cancel()
        unreadable = []
        await VideoCache.shared.clear()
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
            var listing = try await Task.detached { try MediaFolder.files(in: url) }.value
            let loaded = try await disk.load()
            guard token == generation else { return }
            // Read before showing the library, so its order does not change under the user.
            var dated: Set<String> = []
            if case .project(let project) = loaded {
                dated = Set(project.sources.filter { $0.captured != nil }.map(\.path))
            }
            listing = await MediaFolder.datingCaptures(of: listing, except: dated)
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
        readMedia()
    }

    /// Finds how much of each new source can be used. Results arrive in batches to limit redraws.
    private func readMedia() {
        let url = Dictionary(uniqueKeysWithValues: files.map { ($0.relativePath, $0.url) })
        let pending = project.sources.filter { $0.playable == nil }.compactMap { source in
            url[source.path].map { (source.id, $0) }
        }
        let token = generation
        reading = Task {
            for start in stride(from: 0, to: pending.count, by: 16) {
                let batch = pending[start..<min(start + 16, pending.count)]
                let found = await withTaskGroup(of: (UUID, [MediaRange]?).self) { group in
                    for (id, url) in batch {
                        group.addTask {
                            let ranges = try? await VideoCache.shared.video(at: url).playableTimeRanges
                            return (id, ranges.flatMap { $0.isEmpty ? nil : $0.map(MediaRange.init) })
                        }
                    }
                    return await group.reduce(into: [UUID: [MediaRange]?]()) { $0[$1.0] = .some($1.1) }
                }
                guard !Task.isCancelled, token == generation else { return }
                var next = project
                for index in next.sources.indices {
                    guard next.sources[index].playable == nil, let ranges = found[next.sources[index].id] else { continue }
                    if let ranges { next.sources[index].playable = ranges } else { unreadable.insert(next.sources[index].id) }
                }
                if next != project {
                    project = next
                    scheduleSave()
                }
            }
        }
    }

    /// Lets tests wait for background reading.
    func finishReading() async { await reading?.value }

    // MARK: Editing

    /// Pass the same `gesture` while a drag continues to get one undo step, then call `endGesture`.
    /// Nothing changes when `change` throws.
    @discardableResult
    func edit<T>(_ name: String, gesture: String? = nil, _ change: (inout Project) throws -> T) rethrows -> T? {
        guard isReady else { return nil }
        commitDraft()
        var next = project
        let result = try change(&next)
        guard next != project else { return result }
        let continues = gesture != nil && gesture == self.gesture
        self.gesture = gesture
        if !continues { registerUndo(name, restoring: project) }
        project = next
        scheduleSave()
        return result
    }

    func endGesture() { gesture = nil }

    /// Shows an edit while it is still being dragged. Each call starts again from the state before the drag.
    func draft(_ name: String, _ change: (inout Project) -> Void) {
        guard isReady else { return }
        let origin = draftOrigin ?? project
        draftOrigin = origin
        draftName = name
        var next = origin
        change(&next)
        next.copyMedia(from: project)
        if next != project { project = next }
    }

    /// Makes the drag one undo step.
    func commitDraft() {
        guard draftOrigin != nil else { return }
        let final = project
        cancelDraft()
        edit(draftName) { $0 = final }
    }

    func cancelDraft() {
        guard let origin = draftOrigin else { return }
        draftOrigin = nil
        var restored = origin
        restored.copyMedia(from: project)
        if restored != project { project = restored }
    }

    private func registerUndo(_ name: String, restoring old: Project) {
        guard let undoManager else { return }
        // Two quick keys may land in one run loop pass, which would become one step. A group of its own keeps
        // them apart. Closing the automatic group by hand would make the next registration throw.
        let automatic = undoManager.groupsByEvent
        let separate = automatic && undoManager.groupingLevel == 0 && !undoManager.isUndoing && !undoManager.isRedoing
        if separate {
            undoManager.groupsByEvent = false
            undoManager.beginUndoGrouping()
        }
        undoManager.registerUndo(withTarget: self) { store in
            MainActor.assumeIsolated {
                store.gesture = nil
                store.cancelDraft()
                let replaced = store.project
                store.registerUndo(name, restoring: replaced)
                var restored = old
                restored.copyMedia(from: replaced)
                store.project = restored
                store.scheduleSave()
                store.didRestore?(replaced, restored)
            }
        }
        undoManager.setActionName(name)
        if separate {
            undoManager.endUndoGrouping()
            undoManager.groupsByEvent = automatic
        }
    }

    // MARK: Music

    var songURL: URL? {
        guard let song = project.song else { return nil }
        return song.path.flatMap { path in folder?.appending(path: path) } ?? bookmarks.song(song.id)
    }

    /// Describes a file the user picked, with permission to open it again later.
    func track(for url: URL) -> Project.Track {
        var track = Project.Track(name: url.lastPathComponent)
        track.path = folder.flatMap { MediaFolder.relativePath(of: url, in: $0) }
        if track.path == nil { bookmarks.remember(url, song: track.id) }
        return track
    }

    func setMusic(_ track: Project.Track?, rhythm: Rhythm?) {
        edit("變更配樂與節奏") { $0 = $0.changingMusic(to: track, rhythm: rhythm) }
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
        let snapshot = draftOrigin ?? project, token = generation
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
            else if (draftOrigin ?? project) == snapshot { saveState = .saved }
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

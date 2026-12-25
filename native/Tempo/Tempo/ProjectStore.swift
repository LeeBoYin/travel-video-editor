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

    private(set) var url: URL?
    /// Changes whenever a project is opened, also when the same one is opened again.
    private(set) var session = UUID()
    /// The media folders that can be read now. Holding them keeps their files readable.
    private(set) var links: [UUID: MediaFolderAccess] = [:]
    private(set) var files: [MediaFile] = [] { didSet { catalog = Catalog(project, files: files) } }
    private(set) var project = Project() { didSet { catalog = Catalog(project, files: files) } }
    /// The project in the order the picking and storyboard views show it.
    private(set) var catalog = Catalog()
    private(set) var saveState = SaveState.saved
    private(set) var opening = false
    /// Looking through folders that are being added.
    private(set) var scanning = false
    private(set) var error: String?
    /// Sources that could not be read in this session.
    private(set) var unreadable: Set<UUID> = []
    var recovery: Recovery?
    /// Why something the user just asked for did not happen. The open project is fine.
    var problem: String?
    /// The window's manager, so Edit > Undo and text fields keep their standard behavior.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// Called after undo or redo with the state before and after.
    @ObservationIgnored var didRestore: ((Project, Project) -> Void)?

    @ObservationIgnored private let bookmarks: Bookmarks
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

    init(bookmarks: Bookmarks = .init(),
         makeDisk: @escaping @Sendable (URL) -> ProjectDisk = { ProjectDisk(package: $0) }) {
        self.bookmarks = bookmarks
        self.makeDisk = makeDisk
    }

    var isReady: Bool { disk != nil && !opening && recovery == nil && error == nil }

    /// The film's name is the name of its file.
    var name: String? { url?.deletingPathExtension().lastPathComponent }

    var missingFolders: [Project.Folder] { project.folders.filter { links[$0.id] == nil } }

    // MARK: Opening

    func reopenLast() async {
        guard url == nil, let last = bookmarks.url(for: Bookmarks.lastProject) else { return }
        await open(last)
    }

    /// Makes an empty project and opens it.
    func create(at url: URL) async {
        await flush()
        do {
            try await makeDisk(url).create(Project())
        } catch {
            problem = "無法建立專案：\(error.localizedDescription)"
            return
        }
        await open(url)
    }

    func open(_ url: URL) async {
        await flush()
        close()
        let token = generation
        access = MediaFolderAccess(url)
        self.url = url
        await VideoCache.shared.clear()
        guard token == generation else { return }
        opening = true
        defer { if token == generation { opening = false } }
        let disk = makeDisk(url)
        do {
            let loaded = try await disk.load()
            guard token == generation else { return }
            self.disk = disk
            bookmarks.remember(url, for: Bookmarks.lastProject)
            switch loaded {
            case .project(let project): await adopt(project)
            case let .damaged(reason, candidates): recovery = Recovery(reason: reason, candidates: candidates)
            }
        } catch {
            guard token == generation else { return }
            self.error = error.localizedDescription
        }
    }

    private func close() {
        generation += 1
        session = UUID()
        undoManager?.removeAllActions(withTarget: self)
        gesture = nil
        draftOrigin = nil
        reading?.cancel()
        disk = nil
        access = nil
        url = nil
        links = [:]
        files = []
        project = Project()
        unreadable = []
        saveState = .saved
        recovery = nil
        error = nil
        problem = nil
        opening = false
        scanning = false
    }

    /// Nil starts over. The damaged file is set aside, not deleted.
    func recover(with candidate: ProjectDisk.Candidate?) async {
        guard let disk, recovery != nil else { return }
        let token = generation
        opening = true
        defer { if token == generation { opening = false } }
        let chosen = candidate?.project ?? Project()
        do {
            try await disk.recover(with: chosen)
            guard token == generation else { return }
            recovery = nil
            await adopt(chosen)
        } catch {
            guard token == generation else { return }
            recovery = nil
            self.error = error.localizedDescription
        }
    }

    /// A folder that cannot be found leaves its part of the project as it is, until the user points to it.
    private func adopt(_ loaded: Project) async {
        let token = generation
        var found: [UUID: MediaFolderAccess] = [:]
        var listing: [MediaFile] = []
        for folder in loaded.folders {
            guard let url = bookmarks.url(for: folder.id.uuidString) else { continue }
            let access = MediaFolderAccess(url)
            guard let files = try? await scan(url, as: folder.id, besides: listing, in: loaded) else { continue }
            found[folder.id] = access
            listing += files
        }
        guard token == generation else { return }
        links = found
        files = listing
        var next = loaded
        next.merge(files)
        next.dropUnusedFolders(except: Set(links.keys))
        project = next
        if project != loaded { scheduleSave() }
        readMedia()
    }

    /// Files that another folder already lists are left out, so overlapping folders count each file once.
    private func scan(_ url: URL, as id: UUID, besides listed: [MediaFile], in project: Project) async throws -> [MediaFile] {
        let known = Set(listed.map(\.url.standardizedFileURL.path))
        let found = try await Task.detached {
            try MediaFolder.files(in: url, id: id).filter { !known.contains($0.url.standardizedFileURL.path) }
        }.value
        // Read before showing the library, so its order does not change under the user.
        let dated = Set(project.sources.filter { $0.captured != nil }.map(\.location))
        return await MediaFolder.datingCaptures(of: found, except: dated)
    }

    // MARK: Folders

    /// The project's folder that holds this file or folder, or is it.
    func folder(containing url: URL) -> Project.Folder? {
        project.folders.first { links[$0.id].map { $0.url.contains(url) } ?? false }
    }

    func add(_ urls: [URL]) async {
        await link(urls.map { (Project.Folder(name: $0.lastPathComponent), $0) }, "加入素材資料夾")
    }

    /// Points a folder of the project to where it is now.
    func relink(_ folder: Project.Folder, to url: URL) async {
        await link([(Project.Folder(id: folder.id, name: url.lastPathComponent), url)], "重新指定素材資料夾")
    }

    private func link(_ requests: [(folder: Project.Folder, url: URL)], _ name: String) async {
        guard isReady, !scanning else { return }
        problem = nil
        scanning = true
        let token = generation
        defer { if token == generation { scanning = false } }
        await followMovedPackage()
        for (folder, target) in requests {
            let known = project.folders.contains { $0.id == folder.id }
            if let other = self.folder(containing: target) {
                problem = "「\(target.lastPathComponent)」已經在專案的「\(other.name)」裡。"
                continue
            }
            if let url, target.contains(url) {
                problem = "專案檔放在「\(target.lastPathComponent)」裡面。Tempo 不寫入素材資料夾，請先把專案檔移到別的位置。"
                continue
            }
            let access = MediaFolderAccess(target)
            // Undo may have taken a folder out again.
            let current = Set(project.folders.map(\.id))
            let listed = files.filter { current.contains($0.location.folder) && $0.location.folder != folder.id }
            do {
                let found = try await scan(target, as: folder.id, besides: listed, in: project)
                guard token == generation else { return }
                let expected = project.sources.filter { $0.location.folder == folder.id }
                let locations = Set(found.map(\.location))
                guard expected.isEmpty || expected.contains(where: { source in
                    locations.contains(source.location) || found.contains(where: source.matches)
                }) else {
                    problem = "「\(target.lastPathComponent)」裡找不到「\(folder.name)」的影片。"
                    continue
                }
                links[folder.id] = access
                files = listed + found
                bookmarks.remember(target, for: folder.id.uuidString, readOnly: true)
                let linked = Set(links.keys)
                edit(name) { next in
                    if known {
                        for index in next.folders.indices where next.folders[index].id == folder.id {
                            next.folders[index].name = folder.name
                        }
                    } else {
                        next.folders.append(folder)
                    }
                    next.merge(files)
                    next.dropUnusedFolders(except: linked)
                }
            } catch {
                guard token == generation else { return }
                problem = "無法讀取「\(target.lastPathComponent)」：\(error.localizedDescription)"
            }
        }
        readMedia()
    }

    /// Finds how much of each new source can be used, earliest first. Results arrive in batches to limit redraws.
    private func readMedia() {
        reading?.cancel()
        let url = Dictionary(files.map { ($0.location, $0.url) }) { first, _ in first }
        let pending = project.sources.filter { $0.playable == nil }.sorted { $0.isEarlier(than: $1) }.compactMap { source in
            url[source.location].map { (source.id, $0) }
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
        if let place = song.location { return links[place.folder]?.url.appending(path: place.path) }
        return bookmarks.url(for: song.id.uuidString)
    }

    /// Describes a file the user picked, with permission to open it again later.
    func track(for url: URL) -> Project.Track {
        var track = Project.Track(name: url.lastPathComponent)
        if let folder = folder(containing: url), let root = links[folder.id]?.url,
           let path = MediaFolder.relativePath(of: url, in: root) {
            track.location = .init(folder: folder.id, path: path)
        } else {
            bookmarks.remember(url, for: track.id.uuidString, readOnly: true)
        }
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

    /// Writes the newest state now. Call before closing the project or quitting.
    func flush() async {
        saveTask?.cancel()
        saveTask = nil
        if saveState != .saved { await save() }
    }

    private func save() async {
        // One write at a time, always of the latest state.
        while let writing { await writing.value }
        guard let disk, saveState != .saved else { return }
        await followMovedPackage()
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

    /// Keeps saving to the same project after it was renamed or moved in the Finder.
    private func followMovedPackage() async {
        guard let old = url, !FileManager.default.fileExists(atPath: old.path),
              let moved = bookmarks.url(for: Bookmarks.lastProject), moved != old,
              !moved.pathComponents.contains(".Trash") else { return }
        access = MediaFolderAccess(moved)
        url = moved
        await disk?.follow(to: moved)
    }

    func reload() async {
        guard let url else { return }
        saveTask?.cancel()
        saveState = .saved // Discards unsaved edits, as the user asked.
        await open(url)
    }
}

/// Permissions belong to this Mac and this app, so they stay out of the project file.
struct Bookmarks: @unchecked Sendable {
    static let lastProject = "lastProject"
    private static let key = "bookmarks"
    var defaults = UserDefaults.standard

    /// Footage is remembered for reading only, so the system itself refuses to change it.
    func remember(_ url: URL, for name: String, readOnly: Bool = false) {
        let access = MediaFolderAccess(url)
        let options: URL.BookmarkCreationOptions = readOnly ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
            : .withSecurityScope
        guard let data = withExtendedLifetime(access, {
            try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        }) else { return }
        var all = defaults.dictionary(forKey: Self.key) ?? [:]
        all[name] = data
        defaults.set(all, forKey: Self.key)
    }

    func url(for name: String) -> URL? {
        guard let data = defaults.dictionary(forKey: Self.key)?[name] as? Data else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale { remember(url, for: name, readOnly: name != Self.lastProject) }
        return url
    }
}

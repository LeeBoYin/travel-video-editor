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
    private(set) var files: [MediaFile] = [] { didSet { derive() } }
    private(set) var project = Project() { didSet { derive() } }
    /// Photos found in the folders. They are offered on the storyboard only.
    private(set) var photos: [PhotoFile] = []
    /// Points of every activity that could be read, by activity.
    private(set) var tracks: [UUID: ActivityTrack] = [:]
    /// The project in the order the picking and storyboard views show it.
    private(set) var catalog = Catalog()
    private(set) var soundtrack = Soundtrack()
    private(set) var saveState = SaveState.saved
    private(set) var opening = false
    /// Looking through folders that are being added.
    private(set) var scanning = false
    private(set) var error: String?
    /// Grows when folders with footage were added in this session.
    private(set) var added = 0
    /// Sources that could not be read in this session.
    private(set) var unreadable: Set<UUID> = []
    var recovery: Recovery?
    /// Why something the user just asked for did not happen. The open project is fine.
    var problem: String?
    /// The window's manager, so Edit > Undo and text fields keep their standard behavior.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// Called after undo or redo with the state before and after.
    @ObservationIgnored var didRestore: ((Project, Project) -> Void)?

    /// Nil leaves the footage unanalysed, as in tests.
    let analyzer: Analyzer?
    @ObservationIgnored private let bookmarks: Bookmarks
    @ObservationIgnored private let makeDisk: @Sendable (URL) -> ProjectDisk
    // isReady reads this first, before any other observable state on launch.
    private var disk: ProjectDisk?
    @ObservationIgnored private var access: MediaFolderAccess?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var photoReading: Task<Void, Never>?
    @ObservationIgnored private var gesture: String?
    /// The project before the drag in progress. Saving and undo do not see the states in between.
    @ObservationIgnored private var draftOrigin: Project?
    @ObservationIgnored private var draftName = ""
    @ObservationIgnored private var generation = 0
    /// Photos, songs and recordings outside the folders, readable while the project is open. Nil was looked for and not found.
    @ObservationIgnored private var grants: [UUID: MediaFolderAccess?] = [:]

    init(bookmarks: Bookmarks = .init(), analyzer: Analyzer? = nil,
         makeDisk: @escaping @Sendable (URL) -> ProjectDisk = { ProjectDisk(package: $0) }) {
        self.bookmarks = bookmarks
        self.makeDisk = makeDisk
        self.analyzer = analyzer
        analyzer?.changed = { [weak self] in self?.derive() }
        analyzer?.studied = { [weak self] in self?.quietNoisyShots() }
    }

    private static let quieting = "吵雜片段只留配樂"
    /// Told how many shots were muted when analysis finds noisy ones on the storyboard.
    @ObservationIgnored var didQuiet: (Int) -> Void = { _ in }

    private var noisy: Set<UUID> { Set((analyzer?.insights ?? [:]).filter(\.value.isNoisy).keys) }

    /// One step to undo. Waits while something is being dragged, since the next edit does the same.
    private func quietNoisyShots() {
        guard isReady, draftOrigin == nil, gesture == nil else { return }
        let muted = project.cards.count { $0.quieted == true }
        edit(Self.quieting) { _ in }
        let more = project.cards.count { $0.quieted == true } - muted
        if more > 0 { didQuiet(more) }
    }

    /// Analyses what has been added to the clips since.
    func look() { analyze() }

    /// Hands the readable footage to the background, earliest first.
    private func analyze() {
        guard let analyzer else { return }
        let place = Dictionary(files.map { ($0.location, $0) }) { first, _ in first }, clock = clock
        let sources = project.sources.filter { $0.playable != nil && !$0.isBrief }.sorted { $0.isEarlier(than: $1) }
        analyzer.update(sources.compactMap { source in
            place[source.location].map { file in
                .init(source: source.id, file: file, sport: source.time.flatMap(clock.ride)?.sport)
            }
        }, times: Dictionary(uniqueKeysWithValues: sources.compactMap { source in source.time.map { (source.id, $0) } }))
    }

    private func derive() {
        catalog = Catalog(project, files: files, tracks: tracks, previous: catalog,
                          insights: analyzer?.insights ?? [:], failed: analyzer?.failed ?? [], stacks: analyzer?.stacks ?? [:]) { url(of: $0) }
        let next = makeSoundtrack()
        if next != soundtrack { soundtrack = next }
    }

    /// Everything that is heard, with the place of each song. Songs that cannot be found stay silent.
    private func makeSoundtrack() -> Soundtrack {
        let urls = Dictionary(uniqueKeysWithValues: project.musicGroups.flatMap(\.tracks).map { ($0.id, url(of: $0)) })
        var sound = Soundtrack()
        sound.songs = catalog.sound.songs.compactMap { song in
            guard let url = urls[song.track] ?? nil else { return nil }
            var song = song
            song.url = url
            return song
        }
        sound.ducks = catalog.sound.ducks
        sound.gains = catalog.sound.gains
        project.restoreUncoveredAudio(in: &sound.gains, film: catalog.film, songs: sound.songs, ducks: sound.ducks)
        sound.transition = AudioTransition(milliseconds: project.soundJoin ?? Project.usualSoundJoin)
        return sound
    }

    var effects: RenderPlan.Effects { .init(fadeOut: project.fadesOut ?? false) }

    var clock: TripClock { TripClock(project, tracks: tracks) }

    var isReady: Bool { disk != nil && !opening && recovery == nil && error == nil }

    /// The film's name is the name of its file.
    var name: String? { url?.deletingPathExtension().lastPathComponent }

    var missingFolders: [Project.Folder] { project.folders.filter { links[$0.id] == nil } }

    /// A large import being divided into films.
    var splitter: TripSplitter?

    func splitTrips(in urls: [URL]) {
        let splitter = TripSplitter(bookmarks: bookmarks, makeDisk: makeDisk)
        self.splitter = splitter
        Task { await splitter.read(urls) }
    }

    /// Projects being put together.
    var joiner: ProjectJoiner?

    func read(_ url: URL) async throws -> Project {
        switch try await makeDisk(url).load() {
        case .project(let project): project
        case .damaged(let reason, _): throw Project.FormatError.broken(reason)
        }
    }

    /// Makes new projects. Folders, songs and recordings keep their names, so this Mac already knows where they are.
    func write(_ items: [NewProjects.Item], to place: URL, bookmarks renamed: [(old: UUID, new: UUID)] = []) async throws -> [URL] {
        let roots = links.values.map(\.url) + items.flatMap(\.project.folders).compactMap { bookmarks.url(for: $0.id.uuidString) }
        if let inside = roots.first(where: { $0.contains(place) }) {
            throw CocoaError(.fileWriteNoPermission, userInfo: [
                NSLocalizedDescriptionKey: "「\(inside.lastPathComponent)」是素材資料夾，Tempo 不會寫入。請選擇其他位置。"
            ])
        }
        let made = try await NewProjects.write(items, to: place, makeDisk: makeDisk)
        for (old, new) in renamed { bookmarks.copy(old.uuidString, to: new.uuidString) }
        return made
    }

    /// Folders of another film that lie in this film's folders, also when they were chosen separately.
    func places(of other: Project, in project: Project) -> [UUID: JoinedProject.Place] {
        let known = project.folders.compactMap { folder in bookmarks.url(for: folder.id.uuidString).map { (folder.id, $0) } }
        var places: [UUID: JoinedProject.Place] = [:]
        for folder in other.folders where !project.folders.contains(where: { $0.id == folder.id }) {
            if let url = bookmarks.url(for: folder.id.uuidString) {
                if let same = known.first(where: { $0.1.standardizedFileURL.path == url.standardizedFileURL.path }) {
                    places[folder.id] = .init(folder: same.0)
                } else if let outer = known.first(where: { $0.1.contains(url) }) {
                    places[folder.id] = .init(folder: outer.0, path: MediaFolder.relativePath(of: url, in: outer.1) ?? "")
                }
            }
        }
        return places
    }

    // MARK: Opening

    func reopenLast() async {
        guard url == nil, let last = bookmarks.url(for: Bookmarks.lastProject) else { return }
        await open(last)
    }

    /// Makes an empty project and opens it.
    func create(at url: URL) async {
        let token = generation
        commitDraft()
        await flush()
        guard token == generation, canLeaveProject else { return }
        do {
            try await makeDisk(url).create(Project())
        } catch {
            problem = "無法建立專案：\(error.localizedDescription)"
            return
        }
        guard token == generation else { return }
        await open(url)
    }

    // Check synchronously after the last suspension. Another edit may have arrived during a write.
    private var canLeaveProject: Bool {
        guard saveState == .saved, draftOrigin == nil else {
            if case .failed(let message) = saveState {
                problem = "目前的專案尚未儲存，已取消切換。\n\(message)\n請從「未儲存」選單重試或另存副本。"
            } else {
                problem = "仍有變更尚未儲存，請稍後再試。"
            }
            return false
        }
        return true
    }

    func open(_ url: URL) async {
        let previous = generation
        commitDraft()
        await flush()
        guard previous == generation, canLeaveProject else { return }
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
        grants = [:]
        photos = []
        photoReading?.cancel()
        analyzer?.stop()
        tracks = [:]
        files = []
        project = Project()
        unreadable = []
        saveState = .saved
        recovery = nil
        error = nil
        problem = nil
        opening = false
        scanning = false
        added = 0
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
        var listing: [MediaFile] = [], pictures: [PhotoFile] = [], recordings: [MediaFile] = []
        for folder in loaded.folders {
            guard let url = bookmarks.url(for: folder.id.uuidString) else { continue }
            let access = MediaFolderAccess(url)
            guard let part = try? await scan(url, as: folder.id, besides: listing, in: loaded) else { continue }
            found[folder.id] = access
            listing += part.videos
            pictures += part.photos
            recordings += part.activities
        }
        let place = Dictionary(recordings.map { ($0.location, $0.url) }) { first, _ in first }
        let read = await Self.read(loaded.activities.compactMap { activity in
            (activity.location.flatMap { place[$0] } ?? bookmarks.url(for: activity.id.uuidString)).map { (activity.id, $0) }
        })
        guard token == generation else { return }
        links = found
        photos = pictures
        tracks = read
        files = listing
        var next = loaded
        next.merge(files)
        next.settleClocks()
        next.dropUnusedFolders(except: Set(links.keys))
        project = next
        if project != loaded { scheduleSave() }
        readMedia()
        readPhotos()
    }

    /// Files that another folder already lists are left out, so overlapping folders count each file once.
    private func scan(_ url: URL, as id: UUID, besides listed: [MediaFile], in project: Project) async throws -> FolderListing {
        let known = Set(listed.map(\.url.standardizedFileURL.path))
        var found = try await Task.detached {
            var listing = try MediaFolder.listing(of: url, id: id)
            listing.videos.removeAll { known.contains($0.url.standardizedFileURL.path) }
            return listing
        }.value
        // Read before showing the library, so its order does not change under the user.
        let dated = Set(project.sources.filter { $0.captured != nil && $0.info != nil }.map(\.location))
        found.videos = await MediaFolder.readingInfo(of: found.videos, except: dated)
        return found
    }

    nonisolated static func read(_ files: [(UUID, URL)]) async -> [UUID: ActivityTrack] {
        await withTaskGroup(of: (UUID, ActivityTrack?).self) { group in
            for (id, url) in files {
                group.addTask {
                    let access = MediaFolderAccess(url)
                    return withExtendedLifetime(access) { (id, try? ActivityFile.read(url)) }
                }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
    }

    // MARK: Photos

    private func readPhotos() {
        photoReading?.cancel()
        let pending = photos, zone = project.zoneOffset, token = generation
        guard !pending.isEmpty else { return }
        photoReading = Task {
            let read = await MediaFolder.readingPhotos(pending, zone: zone)
            guard !Task.isCancelled, token == generation else { return }
            photos = read.sorted { ($0.captured ?? .distantFuture, $0.name) < ($1.captured ?? .distantFuture, $1.name) }
        }
    }

    /// Keeps everything the film uses readable, for as long as someone holds it.
    var holdings: [MediaFolderAccess] { Array(links.values) + grants.values.compactMap { $0 } }

    private func remembered(_ id: UUID) -> URL? {
        if let known = grants[id] { return known?.url }
        let found = bookmarks.url(for: id.uuidString).map(MediaFolderAccess.init)
        grants[id] = .some(found)
        return found?.url
    }

    private func remember(_ url: URL, for id: UUID) {
        bookmarks.remember(url, for: id.uuidString, readOnly: true)
        grants[id] = MediaFolderAccess(url)
    }

    func url(of photo: Project.Photo) -> URL? {
        if let place = photo.location { return links[place.folder]?.url.appending(path: place.path) }
        return remembered(photo.id)
    }

    /// Describes a photo, with permission to open it again later.
    func photo(for url: URL) -> Project.Photo {
        var photo = Project.Photo(name: url.lastPathComponent)
        if let folder = folder(containing: url), let root = links[folder.id]?.url,
           let path = MediaFolder.relativePath(of: url, in: root) {
            photo.location = .init(folder: folder.id, path: path)
        } else {
            remember(url, for: photo.id)
        }
        return photo
    }

    // MARK: Activities

    /// Adds recordings the user picked, whether or not they match the footage.
    func addActivities(_ urls: [URL]) async {
        guard isReady, !scanning else { return }
        problem = nil
        scanning = true
        let token = generation
        defer { if token == generation { scanning = false } }
        var fresh: [Project.Activity] = [], failed: [String] = []
        let files = urls.map { (UUID(), $0) }
        let read = await Self.read(files)
        guard token == generation else { return }
        for (id, url) in files {
            guard let track = read[id] else {
                failed.append(url.lastPathComponent)
                continue
            }
            var activity = Self.describe(track, id: id, name: url.lastPathComponent)
            if let folder = folder(containing: url), let root = links[folder.id]?.url,
               let path = MediaFolder.relativePath(of: url, in: root) {
                activity.location = .init(folder: folder.id, path: path)
            }
            guard !project.activities.contains(where: { $0.covers(activity) }) else { continue }
            if activity.location == nil { bookmarks.remember(url, for: id.uuidString, readOnly: true) }
            tracks[id] = track
            fresh.append(activity)
        }
        if !fresh.isEmpty { take(fresh, "加入活動記錄") }
        if !failed.isEmpty { problem = "讀不到這些活動記錄：\(failed.joined(separator: "、"))。檔案可能不完整，或沒有時間資料。" }
    }

    static func describe(_ track: ActivityTrack, id: UUID, name: String) -> Project.Activity {
        .init(id: id, name: name, sport: track.sport, start: Date(timeIntervalSince1970: track.start),
              end: Date(timeIntervalSince1970: track.end), zone: track.zone)
    }

    private func take(_ activities: [Project.Activity], _ name: String) {
        edit(name) { next in
            next.activities.append(contentsOf: activities)
            next.activities.sort { $0.start < $1.start }
            next.settleClocks()
            if next.chaptersAreUntouched { next.adopt(ChapterSuggestion.chapters(for: next, tracks: tracks)) }
        }
    }

    func removeActivity(_ id: UUID) { edit("移除活動記錄") { $0.activities.removeAll { $0.id == id } } }

    /// Starts the chapters over from times, tracks and folders. False when there is nothing to tell apart.
    @discardableResult
    func suggestChapters() -> Bool {
        let chapters = ChapterSuggestion.chapters(for: project, tracks: tracks)
        guard !chapters.isEmpty else { return false }
        edit("重新建議章節") { $0.adopt(chapters) }
        return true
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
        var fresh = false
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
                let listing = try await scan(target, as: folder.id, besides: listed, in: project)
                let found = listing.videos
                // Folders often hold a whole season of recordings. Only the ones filmed on count.
                let named = listing.activities.map { (UUID(), $0) }
                let read = await Self.read(named.map { ($0, $1.url) })
                guard token == generation else { return }
                let times = (project.sources + found.map { Project.Source(location: $0.location, captured: $0.captured, info: $0.info) })
                    .compactMap(\.time)
                let rides = named.compactMap { id, file -> Project.Activity? in
                    guard let track = read[id] else { return nil }
                    var activity = Self.describe(track, id: id, name: file.url.lastPathComponent)
                    activity.location = file.location
                    let near = activity.start.addingTimeInterval(-3600)...activity.end.addingTimeInterval(3600)
                    guard times.contains(where: near.contains), !project.activities.contains(where: { $0.covers(activity) }) else { return nil }
                    return activity
                }
                let expected = project.sources.filter { $0.location.folder == folder.id }
                let locations = Set(found.map(\.location))
                guard expected.isEmpty || expected.contains(where: { source in
                    locations.contains(source.location) || found.contains(where: source.matches)
                }) else {
                    problem = "「\(target.lastPathComponent)」裡找不到「\(folder.name)」的影片。"
                    continue
                }
                links[folder.id] = access
                photos = photos.filter { current.contains($0.location.folder) && $0.location.folder != folder.id } + listing.photos
                for ride in rides { tracks[ride.id] = read[ride.id] }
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
                    next.activities = (next.activities + rides).sorted { $0.start < $1.start }
                    next.settleClocks()
                    if next.chaptersAreUntouched { next.adopt(ChapterSuggestion.chapters(for: next, tracks: tracks)) }
                    next.dropUnusedFolders(except: linked)
                }
                if !known, !found.isEmpty { fresh = true }
            } catch {
                guard token == generation else { return }
                problem = "無法讀取「\(target.lastPathComponent)」：\(error.localizedDescription)"
            }
        }
        readMedia()
        readPhotos()
        if fresh { added += 1 }
    }

    /// Takes a folder out of the film. Its files are not touched.
    func remove(_ folder: Project.Folder) {
        edit("移除素材資料夾") { $0.remove(folder: folder.id) }
        photos.removeAll { $0.location.folder == folder.id }
        analyze()
    }

    /// Uses only some videos of a folder, or all of them again. Videos already on the storyboard stay.
    func use(only paths: Set<String>?, of folder: Project.Folder) {
        edit("選擇要用的影片") { next in
            guard let index = next.folders.firstIndex(where: { $0.id == folder.id }) else { return }
            next.folders[index].only = paths?.sorted()
            if let paths {
                let gone = Set(next.sources.filter { $0.location.folder == folder.id && !paths.contains($0.location.path) }.map(\.id))
                let parts = Set(next.segments.filter { gone.contains($0.source) }.map(\.id))
                next.removeCards(Set(next.cards.filter { $0.segment.map(parts.contains) ?? false }.map(\.id)))
                next.segments.removeAll { parts.contains($0.id) }
                next.sources.removeAll { gone.contains($0.id) }
            }
            next.merge(files)
            next.settleClocks()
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
            analyze()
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
        next.respectSound(from: project)
        next.quiet(noisy)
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
                if name == Self.quieting { restored.keepSound(givenBackFrom: replaced) }
                store.project = restored
                store.scheduleSave()
                store.didRestore?(replaced, restored)
                if replaced.sources.map(\.id) != restored.sources.map(\.id) { store.analyze() }
            }
        }
        undoManager.setActionName(name)
        if separate {
            undoManager.endUndoGrouping()
            undoManager.groupsByEvent = automatic
        }
    }

    // MARK: Music

    var songURL: URL? { project.song.flatMap { url(of: $0) } }

    func url(of song: Project.Track) -> URL? {
        let candidate: URL?
        if let file = song.file { candidate = ownMusic(file) }
        else if let place = song.location { candidate = links[place.folder]?.url.appending(path: place.path) }
        else { candidate = remembered(song.id) }
        guard let candidate, FileManager.default.isReadableFile(atPath: candidate.path) else { return nil }
        return candidate
    }

    /// Describes a file the user picked, with permission to open it again later.
    func track(for url: URL) -> Project.Track {
        var track = Project.Track(name: url.lastPathComponent)
        // Music made for this film lies in the project itself.
        if let own = self.url?.appending(path: "Music"), url.deletingLastPathComponent().standardizedFileURL.path == own.standardizedFileURL.path {
            track.file = url.lastPathComponent
            return track
        }
        if let folder = folder(containing: url), let root = links[folder.id]?.url,
           let path = MediaFolder.relativePath(of: url, in: root) {
            track.location = .init(folder: folder.id, path: path)
        } else {
            remember(url, for: track.id)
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

    /// Make a separate recovery copy without clearing the original's conflict or undo history.
    func saveCopy(in directory: URL) async throws -> URL {
        commitDraft()
        var copy = project
        copy.id = UUID()
        let music = try copy.ownMusic.map { file -> (URL, String) in
            guard let source = ownMusic(file), FileManager.default.isReadableFile(atPath: source.path) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: file])
            }
            return (source, file)
        }
        let item = NewProjects.Item(name: (name ?? "影片") + " 副本", project: copy, music: music)
        let urls = try await write([item], to: directory)
        return urls[0]
    }

    func reload() async {
        guard let url else { return }
        saveTask?.cancel()
        cancelDraft()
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

    /// The same place under another name.
    func copy(_ name: String, to other: String) {
        var all = defaults.dictionary(forKey: Self.key) ?? [:]
        guard let data = all[name] else { return }
        all[other] = data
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

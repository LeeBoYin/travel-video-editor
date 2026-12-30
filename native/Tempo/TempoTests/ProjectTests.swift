import CoreMedia
import Observation
import XCTest
@testable import Tempo

private extension Project {
    mutating func setTrim(_ trim: SlipTrim, for path: String) {
        guard let source = sources.first(where: { $0.path == path }),
              let segment = segments.first(where: { $0.source == source.id }) else { return }
        setTrim(trim, for: segment.id)
    }
}

final class ProjectTests: XCTestCase {
    private var root: URL!
    private var folder: URL { root.appending(path: "media") }
    private var support: URL { root.appending(path: "support") }
    private var package: URL { root.appending(path: "film.tempo") }
    private var file: URL { package.appending(path: ProjectDisk.fileName) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func media(_ path: String, size: Int64 = 1) -> MediaFile {
        MediaFile(url: folder.appending(path: path), relativePath: path, fileSize: size)
    }

    private func trim(start: Int64 = 45) throws -> SlipTrim {
        // A 29.97 fps edit offset cannot be written as a short decimal.
        let span = CMTimeRange(start: CMTime(value: 1001, timescale: 30_000), duration: RenderPlan.time(atFrame: 300))
        return try XCTUnwrap(SlipTrim(playableRange: span, frameCount: 90, startFrame: start))
    }

    private func sample() throws -> Project {
        var project = Project.withTestFolder
        project.merge([media("A/a.mov"), media("b.mp4", size: 2)])
        project.setTrim(try trim(), for: "A/a.mov")
        project.mark(project.segments[1].id, as: .maybe)
        project.setMusic(.init(name: "song.mp3", location: .init(folder: testFolder.id, path: "Music/song.mp3")), rhythm: nil)
        return project
    }

    // MARK: Format

    func testRoundTripKeepsExactTimesAndIntent() throws {
        var project = try sample()
        project.cards[0].length = .free(MediaTime(CMTime(value: 90_090, timescale: 30_000)))
        let restored = try Project(data: project.encoded())
        XCTAssertEqual(restored, project)
        let saved = try XCTUnwrap(restored.shots.first?.trim)
        XCTAssertEqual(saved.sourceRange.start, try trim().sourceRange.start)
        XCTAssertEqual(saved.startFrame, 45)
        project.cards[0].length = .beats(8)
        XCTAssertEqual(try Project(data: project.encoded()).cards[0].length, .beats(8))
    }

    func testRejectsOtherVersionsAndBrokenReferences() throws {
        let text = String(decoding: try sample().encoded(), as: UTF8.self)
        func load(_ version: Int) throws -> Project {
            try Project(data: Data(text.replacing("\"schemaVersion\" : 6", with: "\"schemaVersion\" : \(version)").utf8))
        }
        XCTAssertEqual(try load(5), try load(6))
        XCTAssertThrowsError(try load(7)) { XCTAssertEqual($0 as? Project.FormatError, .newer(7)) }
        XCTAssertThrowsError(try load(4)) { XCTAssertEqual($0 as? Project.FormatError, .unsupported(4)) }

        let breaks: [(inout Project) -> Void] = [
            { $0.cards.removeAll() }, { $0.chapters[0].cards = [] }, { $0.arrangement = [] },
            { $0.sources[0].location.path = "../outside.mov" }, { $0.folders = [] }, { $0.segments[0].source = UUID() },
            { $0.segments[0].mark = .reject }, { $0.chapters[0].cards += $0.chapters[0].cards },
            { $0.musicGroups[0].chapters = [] }, { $0.cards[0].volume = 2 }
        ]
        for (index, change) in breaks.enumerated() {
            var project = try sample()
            change(&project)
            XCTAssertThrowsError(try project.encoded(), "case \(index)")
        }
    }

    // MARK: Edits

    func testMergeKeepsEditsFollowsMovesAndLeavesAmbiguityAlone() throws {
        var project = try sample()
        let kept = project.segments
        project.merge([media("moved/a.mov"), media("b.mp4", size: 2), media("new.mov", size: 3)])
        XCTAssertEqual(project.sources.map(\.path), ["moved/a.mov", "b.mp4", "new.mov"])
        XCTAssertEqual(Array(project.segments.prefix(2)), kept)
        XCTAssertNotNil(project.shots.first)

        project.merge([media("x/a.mov"), media("y/a.mov"), media("b.mp4", size: 2), media("new.mov", size: 3)])
        XCTAssertEqual(project.sources.first?.path, "moved/a.mov")
        XCTAssertEqual(project.sources.count, 5)
        XCTAssertNoThrow(try project.validate())
    }

    func testMarkingMovesCardsOnAndOffTheBoardOnce() throws {
        var project = Project.withTestFolder
        project.merge([media("a.mov"), media("b.mov")])
        let (a, b) = (project.segments[0].id, project.segments[1].id)
        project.mark(a, as: .keep)
        project.mark(a, as: .keep)
        project.mark(b, as: .keep)
        XCTAssertEqual(project.cards.map(\.segment), [a, b])
        project.mark(a, as: .maybe)
        XCTAssertEqual(project.cards.map(\.segment), [b])
        XCTAssertNoThrow(try project.validate())
    }

    func testSongWrapsAndUnwrapsChapters() throws {
        var project = Project.withTestFolder
        let plain = project
        project.setMusic(.init(name: "one"), rhythm: nil)
        project.setMusic(.init(name: "two"), rhythm: nil)
        XCTAssertEqual(project.song?.name, "two")
        XCTAssertEqual(project.musicGroups.count, 1)
        XCTAssertNoThrow(try project.validate())
        project.setMusic(nil, rhythm: nil)
        XCTAssertEqual(project, plain)
    }

    // MARK: Disk

    @MainActor
    func testOpeningSavedProjectNotifiesInitialWorkspaceObserver() async throws {
        let (store, _, defaults) = try makeStore()
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        try await ProjectDisk(package: package, support: support).create(sample())
        let changed = XCTestExpectation(description: "Reevaluate workspace visibility")
        let visible = withObservationTracking {
            store.isReady && !store.project.sources.isEmpty
        } onChange: {
            changed.fulfill()
        }
        XCTAssertFalse(visible)
        await store.open(package)
        XCTAssertTrue(store.isReady && !store.project.sources.isEmpty)
        await fulfillment(of: [changed], timeout: 1)
    }

    func testFirstSaveDoesNotLeaveAPlaceholderOrReplaceAnExistingPackage() async throws {
        let original = try sample()
        let disk = ProjectDisk(package: package, support: support)
        try await disk.create(original)
        XCTAssertEqual(try Project(data: Data(contentsOf: file)), original)
        do {
            try await disk.create(Project())
            XCTFail("An existing project must not be replaced")
        } catch { XCTAssertEqual(try Project(data: Data(contentsOf: file)), original) }
    }

    @MainActor
    func testConflictingSaveBlocksOpenAndCreateAndAllowsRecoveryCopy() async throws {
        let (store, undo, defaults) = try makeStore()
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let other = root.appending(path: "other.tempo")
        let fresh = root.appending(path: "new.tempo")
        try await ProjectDisk(package: other, support: support).create(Project())
        await store.create(at: package)
        XCTAssertTrue(store.isReady)
        let session = store.session
        undo.beginUndoGrouping()
        store.edit("改名") { $0.chapters[0].title = "山頂" }
        undo.endUndoGrouping()
        let external = try Project().encoded()
        try external.write(to: file)
        await store.open(other)
        guard case .failed = store.saveState else { return XCTFail("Expected a save conflict") }
        XCTAssertNotNil(store.problem)
        await store.create(at: fresh)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertEqual(store.session, session)
        XCTAssertEqual(store.project.chapters.first?.title, "山頂")
        XCTAssertTrue(undo.canUndo)
        let copy = try await store.saveCopy(in: root)
        let saved = try Project(data: Data(contentsOf: copy.appending(path: ProjectDisk.fileName)))
        XCTAssertEqual(saved.chapters.first?.title, "山頂")
        XCTAssertNotEqual(saved.id, store.project.id)
        XCTAssertEqual(try Data(contentsOf: file), external)
        guard case .failed = store.saveState else { return XCTFail("Copy must not dismiss conflict") }
        await store.reload()
        XCTAssertEqual(store.saveState, .saved)
        XCTAssertEqual(store.project, try Project(data: external))
    }


    @MainActor
    func testUnavailableBundledSongIsNotResolved() async throws {
        let (store, _, defaults) = try makeStore()
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        await store.create(at: package)
        let track = Project.Track(name: "song", file: "song.mp3", duration: 4000)
        XCTAssertNil(store.url(of: track))
        let music = package.appending(path: "Music")
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: false)
        let song = music.appending(path: "song.mp3")
        try Data([1]).write(to: song)
        XCTAssertEqual(store.url(of: track), song)
    }

    func testSaveKeepsPreviousVersionAndAtMostFiveSnapshots() async throws {
        var project = try sample()
        try await ProjectDisk(package: package, support: support).create(project)
        for index in 0..<7 {
            project.cards[0].volume = Double(index) / 10
            // A new instance starts a new session, which takes a snapshot.
            let disk = ProjectDisk(package: package, support: support)
            _ = try await disk.load()
            try await disk.save(project)
        }
        XCTAssertEqual(try Project(data: Data(contentsOf: file)), project)
        let previous = try Project(data: Data(contentsOf: package.appending(path: ProjectDisk.previousName)))
        XCTAssertEqual(previous.cards[0].volume, 0.5)
        let snapshots = try FileManager.default.subpathsOfDirectory(atPath: support.path).filter { $0.hasSuffix(".json") }
        XCTAssertEqual(snapshots.count, 5)
    }

    func testDamagedFileOffersVersionsAndIsSetAside() async throws {
        let disk = ProjectDisk(package: package, support: support)
        var project = try sample()
        try await disk.create(project)
        project.cards[0].muted = true
        try await disk.save(project)
        let garbage = Data("{\"schemaVersion\" : 4".utf8)
        try garbage.write(to: file)

        guard case let .damaged(_, candidates) = try await disk.load() else { return XCTFail("應要求選擇版本") }
        XCTAssertEqual(try Data(contentsOf: file), garbage)
        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertFalse(candidate.project.cards[0].muted)
        try await disk.recover(with: candidate.project)
        XCTAssertEqual(try Project(data: Data(contentsOf: file)), candidate.project)
        let aside = try FileManager.default.contentsOfDirectory(atPath: package.path).filter { $0.contains("damaged") }
        XCTAssertEqual(try aside.map { try Data(contentsOf: package.appending(path: $0)) }, [garbage])
    }

    func testNeverOverwritesNewerVersionOrOutsideChange() async throws {
        let disk = ProjectDisk(package: package, support: support)
        var project = try sample()
        try await disk.create(project)
        let outside = Data(String(decoding: try project.encoded(), as: UTF8.self).replacing("0.3", with: "0.4").utf8)
        try outside.write(to: file)
        project.cards[0].muted = true
        do {
            try await disk.save(project)
            XCTFail("不應覆寫")
        } catch { XCTAssertTrue(error is ProjectDisk.DiskError) }
        XCTAssertEqual(try Data(contentsOf: file), outside)

        try Data("{\"schemaVersion\" : 9}".utf8).write(to: file)
        do {
            _ = try await disk.load()
            XCTFail("不應開啟")
        } catch { XCTAssertEqual(error as? Project.FormatError, .newer(9)) }
    }

    // MARK: Store

    @MainActor
    private func makeStore() throws -> (ProjectStore, UndoManager, UserDefaults) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        let support = self.support
        let store = ProjectStore(bookmarks: Bookmarks(defaults: defaults)) {
            ProjectDisk(package: $0, support: support)
        }
        let undo = UndoManager()
        undo.groupsByEvent = false
        store.undoManager = undo
        return (store, undo, defaults)
    }

    @MainActor
    func testDragIsOneUndoStepAndReopeningRestoresEverything() async throws {
        try Data("x".utf8).write(to: folder.appending(path: "a.mov"))
        let (store, undo, defaults) = try makeStore()
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        await store.create(at: package)
        undo.beginUndoGrouping()
        await store.add([folder])
        undo.endUndoGrouping()
        let opened = store.project
        XCTAssertEqual(opened.sources.count, 1)

        undo.beginUndoGrouping()
        for start in [10, 20, 30] {
            let next = try trim(start: Int64(start))
            store.edit("取景", gesture: "drag") { $0.setTrim(next, for: "a.mov") }
        }
        store.endGesture()
        undo.endUndoGrouping()
        let dragged = store.project
        let last = try trim(start: 60)
        undo.beginUndoGrouping()
        store.edit("取景", gesture: "drag") { $0.setTrim(last, for: "a.mov") }
        undo.endUndoGrouping()
        let final = store.project

        undo.undo()
        XCTAssertEqual(store.project, dragged)
        undo.undo()
        XCTAssertEqual(store.project.cards, opened.cards)
        XCTAssertEqual(store.project.segments, opened.segments)
        undo.redo()
        undo.redo()
        XCTAssertEqual(store.project, final)
        await store.flush()
        XCTAssertEqual(store.saveState, .saved)

        let (second, _, _) = try makeStore()
        await second.open(package)
        XCTAssertEqual(second.project, final)
        XCTAssertEqual(second.saveState, .saved)
    }

    @MainActor
    func testFailedSaveKeepsEditsAndRetries() async throws {
        try Data("x".utf8).write(to: folder.appending(path: "a.mov"))
        let (store, _, defaults) = try makeStore()
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        await store.create(at: package)
        await store.add([folder])
        await store.flush()
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: package.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: package.path) }
        let id = store.project.segments[0].id
        store.edit("留用") { $0.mark(id, as: .keep) }
        await store.flush()
        guard case .failed = store.saveState else { return XCTFail("應顯示未儲存") }
        XCTAssertEqual(store.project.cards.count, 1)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: package.path)
        await store.flush()
        XCTAssertEqual(store.saveState, .saved)
        XCTAssertEqual(try Project(data: Data(contentsOf: file)).cards.count, 1)
    }

    // MARK: Folders

    private func write(_ text: String, _ path: String) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @MainActor
    func testFoldersKeepSameNamedFilesApartAndCountOverlapsOnce() async throws {
        try write("mine", "trip/day1/IMG_1.MOV")
        try write("theirs", "trip/day2/IMG_1.MOV")
        try write("third", "trip/IMG_3.MOV")
        let (store, _, defaults) = try makeStore()
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        await store.create(at: package)
        await store.add([root.appending(path: "trip/day1"), root.appending(path: "trip/day2")])
        XCTAssertEqual(store.project.sources.map(\.path), ["IMG_1.MOV", "IMG_1.MOV"])
        let texts = try store.catalog.clips.map { try String(contentsOf: XCTUnwrap($0.file).url, encoding: .utf8) }
        XCTAssertEqual(Set(texts), ["mine", "theirs"])

        // The folder around them adds only what is new, and a folder inside adds nothing.
        await store.add([root.appending(path: "trip")])
        XCTAssertEqual(store.project.sources.map(\.path), ["IMG_1.MOV", "IMG_1.MOV", "IMG_3.MOV"])
        XCTAssertNil(store.problem)
        await store.add([root.appending(path: "trip/day1")])
        XCTAssertEqual(store.project.folders.count, 3)
        XCTAssertNotNil(store.problem)

        let final = store.project
        await store.flush()
        let (second, _, _) = try makeStore()
        await second.open(package)
        XCTAssertEqual(second.project, final)
        XCTAssertEqual(second.files.count, 3)
    }

    @MainActor
    func testAddingAFolderCanBeUndone() async throws {
        try write("x", "media/a.mov")
        let (store, undo, defaults) = try makeStore()
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        await store.create(at: package)
        let empty = store.project
        undo.beginUndoGrouping()
        await store.add([folder])
        undo.endUndoGrouping()
        XCTAssertEqual(store.catalog.clips.count, 1)
        undo.undo()
        XCTAssertEqual(store.project, empty)
        undo.beginUndoGrouping()
        await store.add([folder])
        undo.endUndoGrouping()
        XCTAssertNil(store.problem)
        XCTAssertNotNil(store.catalog.clips.first?.file)
    }

    @MainActor
    func testMissingFolderKeepsItsEditsUntilRelinked() async throws {
        try write("one", "media/a.mov")
        try write("two two", "other/b.mov")
        let (store, _, defaults) = try makeStore()
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        await store.create(at: package)
        await store.add([folder, root.appending(path: "other")])
        let first = store.project.segments[0].id
        store.edit("備用") { $0.mark(first, as: .maybe) }
        await store.flush()
        let saved = store.project

        // Another Mac has no permissions yet.
        defaults.removePersistentDomain(forName: root.lastPathComponent)
        let (second, _, _) = try makeStore()
        await second.open(package)
        XCTAssertEqual(second.project, saved)
        XCTAssertEqual(second.missingFolders.map(\.name), ["media", "other"])
        XCTAssertTrue(second.catalog.clips.allSatisfy { $0.file == nil })

        let missing = second.missingFolders[0]
        await second.relink(missing, to: root.appending(path: "other"))
        XCTAssertNotNil(second.problem)
        XCTAssertEqual(second.missingFolders.count, 2)

        let moved = root.appending(path: "disk2/renamed")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: folder, to: moved)
        await second.relink(missing, to: moved)
        XCTAssertNil(second.problem)
        XCTAssertEqual(second.missingFolders.map(\.name), ["other"])
        XCTAssertEqual(second.catalog.clip(first)?.mark, .maybe)
        XCTAssertNotNil(second.catalog.clip(first)?.file)
        XCTAssertEqual(second.project.sources.map(\.id), saved.sources.map(\.id))

        // Adding the other one as if it were new finds the same files and forgets the lost folder.
        await second.add([root.appending(path: "other")])
        XCTAssertEqual(second.project.sources.map(\.id), saved.sources.map(\.id))
        XCTAssertEqual(second.project.folders.count, 2)
        XCTAssertTrue(second.missingFolders.isEmpty)
    }

    @MainActor
    func testRenamedPackageKeepsSavingAndMediaIsNeverWrittenTo() async throws {
        try write("x", "media/a.mov")
        try write("old", "media/tempo-project.json")
        let manager = FileManager.default
        let before = try manager.subpathsOfDirectory(atPath: folder.path)
        let (store, _, defaults) = try makeStore()
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        await store.create(at: package)
        await store.add([folder])
        await store.flush()

        let renamed = root.appending(path: "海邊.tempo")
        try manager.moveItem(at: package, to: renamed)
        let id = store.project.segments[0].id
        store.edit("留用") { $0.mark(id, as: .reject) }
        await store.flush()
        XCTAssertEqual(store.saveState, .saved)
        XCTAssertEqual(store.name, "海邊")
        XCTAssertFalse(manager.fileExists(atPath: package.path))
        let saved = try Project(data: Data(contentsOf: renamed.appending(path: ProjectDisk.fileName)))
        XCTAssertEqual(saved, store.project)

        XCTAssertEqual(try manager.subpathsOfDirectory(atPath: folder.path), before)
        XCTAssertEqual(try String(contentsOf: folder.appending(path: "tempo-project.json"), encoding: .utf8), "old")

        // Autosave would write among the footage.
        await store.add([root])
        XCTAssertNotNil(store.problem)
        XCTAssertEqual(store.project.folders.count, 1)

        await store.create(at: renamed)
        XCTAssertNotNil(store.problem)
        XCTAssertEqual(store.project, saved)
    }
}

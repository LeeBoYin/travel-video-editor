import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Writes new projects next to each other. All of them appear, or none. Nothing that exists is replaced.
enum NewProjects {
    struct Item {
        var name: String
        var project: Project
        /// Music files to bring along, and what they are called in the new project.
        var music: [(from: URL, name: String)] = []
    }

    static func write(_ items: [Item], to place: URL, makeDisk: @Sendable (URL) -> ProjectDisk) async throws -> [URL] {
        let manager = FileManager.default
        let draft = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: place, create: true)
        defer { try? manager.removeItem(at: draft) }
        var moves: [(from: URL, to: URL)] = []
        for item in items {
            var name = item.name.components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-").trimmingCharacters(in: .whitespaces)
            if name.isEmpty { name = "未命名影片" }
            var url = place.appending(path: name + ".tempo"), count = 2
            while manager.fileExists(atPath: url.path) || moves.contains(where: { $0.to.lastPathComponent.lowercased() == url.lastPathComponent.lowercased() }) {
                url = place.appending(path: "\(name) \(count).tempo")
                count += 1
            }
            let package = draft.appending(path: url.lastPathComponent)
            try await makeDisk(package).create(item.project)
            if !item.music.isEmpty {
                let folder = package.appending(path: "Music")
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                for (from, name) in item.music where manager.fileExists(atPath: from.path) {
                    try manager.copyItem(at: from, to: folder.appending(path: name))
                }
            }
            moves.append((package, url))
        }
        var made: [URL] = []
        do {
            for (from, to) in moves {
                try manager.moveItem(at: from, to: to)
                made.append(to)
            }
        } catch {
            // These were made a moment ago, by this very call.
            for url in made { try? manager.removeItem(at: url) }
            throw error
        }
        return made
    }

    /// Where the new projects go. Nil when the user thinks better of it.
    @MainActor static func choosePlace(near url: URL?, for count: Int) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = url?.deletingLastPathComponent()
        panel.message = count > 1 ? "\(count) 個新專案要放在哪個資料夾？請選素材資料夾以外的位置。" : "新專案要放在哪個資料夾？請選素材資料夾以外的位置。"
        panel.prompt = "建立在這裡"
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// The new projects, each ready to be opened.
struct NewProjectsView: View {
    let urls: [URL]
    let open: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(urls.count > 1 ? "已建立 \(urls.count) 個專案。先開哪一部？" : "已建立新專案，原來的專案沒有更動。").foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(urls, id: \.self) { url in
                        HStack {
                            Text(url.deletingPathExtension().lastPathComponent).lineLimit(1)
                            Spacer()
                            Button("開啟") {
                                open(url)
                                dismiss()
                            }
                        }
                        .padding(8).background(Theme.card, in: .rect(cornerRadius: 6))
                    }
                }
            }
            .frame(maxHeight: 300)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("在 Finder 顯示") { NSWorkspace.shared.activateFileViewerSelecting(urls) }
                Spacer()
                Button("關閉", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
    }
}

extension Project {
    fileprivate var length: String { RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +)).clock }

    /// Files inside the package that some music of this film uses.
    var ownMusic: Set<String> { Set(musicGroups.flatMap { $0.tracks + ($0.draft?.tracks ?? []) }.compactMap(\.file)) }

    fileprivate func chapterName(_ id: UUID) -> String {
        chapters.first { $0.id == id }?.title ?? "第 \((chapterOrder.firstIndex(of: id) ?? 0) + 1) 章"
    }
}

// MARK: - Dividing

/// Two columns, each a film to be. Chapters move between them until it looks right.
struct DivideView: View {
    let store: ProjectStore
    @State private var whole: Project
    @State private var right: Set<UUID>
    @State private var undatedRight = false
    @State private var names: [String]
    @State private var parts: [Project] = []
    @State private var made: [URL]?
    @State private var problem: String?
    @State private var writing = false
    @Environment(\.dismiss) private var dismiss

    init(store: ProjectStore, chosen: Set<UUID>) {
        self.store = store
        let project = store.project
        _whole = State(initialValue: project)
        _right = State(initialValue: chosen.count < project.chapters.count ? chosen : [])
        let name = store.name ?? "影片"
        _names = State(initialValue: ["\(name) 之一", "\(name) 之二"])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("拆成兩個新專案").font(.title3.weight(.semibold))
                Spacer()
                if made == nil { ways }
            }
            if let made {
                NewProjectsView(urls: made) { url in Task { await store.open(url) } }
            } else {
                Text("片序、取景和標記都照原樣帶過去。原專案保留不動，素材不會被搬動或複製。").foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 12) {
                    column(0)
                    column(1)
                }
                if !whole.undated.isEmpty {
                    Picker("\(whole.undated.count) 支影片看不出屬於哪一章，還沒留用的放到", selection: $undatedRight) {
                        Text("左邊").tag(false)
                        Text("右邊").tag(true)
                    }
                    .fixedSize()
                }
                ForEach(notes, id: \.self) { Label($0, systemImage: "info.circle").foregroundStyle(.secondary) }
                if let problem { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
                HStack {
                    Spacer()
                    if writing { ProgressView().controlSize(.small) }
                    Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("建立兩個專案…", action: create).keyboardShortcut(.defaultAction).disabled(!isDivided || writing)
                }
            }
        }
        .padding(20)
        .frame(width: 720)
        .onAppear(perform: update)
        .onChange(of: right) { update() }
        .onChange(of: undatedRight) { update() }
    }

    private var isDivided: Bool { !right.isEmpty && right.count < whole.chapters.count }

    /// Days and recordings are quick ways to a first division.
    @ViewBuilder private var ways: some View {
        let clock = store.clock, days = Set(store.project.sources.compactMap(\.time).map(clock.dayStart)).sorted()
        if days.count > 1 {
            Menu("依日期") {
                ForEach(days.dropFirst(), id: \.self) { day in
                    let noon = day.addingTimeInterval(12 * 3600)
                    // A day begins at four in the morning.
                    Button("\(clock.shortDate(noon)) 起放到右邊") { cut(from: day.addingTimeInterval(4 * 3600), to: nil, names: ["", clock.shortDate(noon)]) }
                }
            }
            .fixedSize()
        }
        let outings = store.project.activities.filter { $0.ignored != true }
        if outings.count > 1 {
            Menu("依活動") {
                ForEach(outings) { outing in
                    let name = "\(clock.shortDate(outing.start)) \(clock.clock(outing.start)) \(ClipContext.verb(outing.sport))"
                    Button("把「\(name)」放到右邊") {
                        cut(from: outing.start.addingTimeInterval(-900), to: outing.end.addingTimeInterval(900), names: [name, ""])
                    }
                }
            }
            .fixedSize()
        }
    }

    private func cut(from start: Date, to end: Date?, names: [String]) {
        var project = store.project
        func label(_ text: String, _ time: Date) -> String? { text.isEmpty ? nil : text }
        project.cutChapter(at: start, title: label(names[0].isEmpty ? names[1] : names[0], start))
        if let end { project.cutChapter(at: end, title: label(names[1], end)) }
        whole = project
        right = Set(project.chapters.filter { chapter in chapter.start.map { $0 >= start && (end == nil || $0 < end!) } ?? false }.map(\.id))
        update()
    }

    private func update() {
        let left = Set(whole.chapters.map(\.id)).subtracting(right)
        parts = [whole.part(left, withUndated: !undatedRight), whole.part(right, withUndated: undatedRight)]
    }

    private var notes: [String] {
        guard isDivided, parts.count == 2 else { return [] }
        var notes: [String] = []
        let cut = whole.musicGroups.filter { group in !right.isDisjoint(with: group.chapters) && !Set(group.chapters).isSubset(of: right) }.count
        if cut > 0 { notes.append("\(cut) 組配樂會被切開。兩邊各有同樣的歌，從頭播放。") }
        let waiting = parts.flatMap(\.cards).filter(\.needsAlign).count - whole.cards.filter(\.needsAlign).count
        if waiting > 0 { notes.append("\(waiting) 個鏡頭的長度不變，但不再對準拍子，會標示待對拍。") }
        if let target = whole.brief?.target { notes.append("兩邊都沿用「目標 \(target.name)」，拆開後可以再改。") }
        return notes
    }

    private func column(_ side: Int) -> some View {
        let own = whole.chapterOrder.filter { right.contains($0) == (side == 1) }
        let part = parts.indices.contains(side) ? parts[side] : nil
        return VStack(alignment: .leading, spacing: 8) {
            TextField("名稱", text: $names[side]).textFieldStyle(.roundedBorder)
            if let part {
                Text("\(part.sources.count) 支影片 · 已留用 \(part.segments.filter { $0.mark == .keep }.count) · \(part.length)")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(own, id: \.self) { id in chapter(id, side) }
                    if own.isEmpty { Text("把章節移過來").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 30) }
                }
            }
            .frame(height: 280)
            .dropDestination(for: String.self) { ids, _ in
                for id in ids.compactMap(UUID.init(uuidString:)) where whole.chapterIndex(id) != nil { move(id, to: side) }
                return true
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(Theme.workspace, in: .rect(cornerRadius: 9))
    }

    private func chapter(_ id: UUID, _ side: Int) -> some View {
        let count = whole.chapters.first { $0.id == id }?.cards.count ?? 0
        return HStack {
            if side == 1 { arrow(id, side) }
            Text(whole.chapterName(id)).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("\(count) 段").monospacedDigit().foregroundStyle(.secondary)
            if side == 0 { arrow(id, side) }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Theme.card, in: .rect(cornerRadius: 6))
        .draggable(id.uuidString)
    }

    private func arrow(_ id: UUID, _ side: Int) -> some View {
        Button(side == 0 ? "移到右邊" : "移到左邊", systemImage: side == 0 ? "arrow.right" : "arrow.left") { move(id, to: 1 - side) }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
    }

    private func move(_ id: UUID, to side: Int) { if side == 1 { right.insert(id) } else { right.remove(id) } }

    private func create() {
        guard let place = NewProjects.choosePlace(near: store.url, for: 2) else { return }
        writing = true
        problem = nil
        Task {
            defer { writing = false }
            do {
                made = try await store.write(zip(names, parts).map { name, part in
                    NewProjects.Item(name: name, project: part, music: part.ownMusic.compactMap { file in store.ownMusic(file).map { ($0, file) } })
                }, to: place)
            } catch { problem = error.localizedDescription }
        }
    }
}

// MARK: - Joining

/// Projects to be put together, read from their files.
@MainActor @Observable
final class ProjectJoiner: Identifiable {
    struct Film: Identifiable {
        let id = UUID()
        let name: String
        let project: Project
        /// The project file, for the music inside.
        let url: URL?
        let access: MediaFolderAccess?
    }

    var films: [Film]
    var clocks = JoinedProject.Choice.first
    var brief = JoinedProject.Choice.first
    let store: ProjectStore

    init(store: ProjectStore, films: [Film]) {
        self.store = store
        // Whoever filmed first comes first.
        self.films = films.sorted { ($0.project.sources.compactMap(\.time).min() ?? .distantFuture) < ($1.project.sources.compactMap(\.time).min() ?? .distantFuture) }
    }

    struct Result {
        var project: Project
        var notes: [String] = []
        var clocksDiffer = false
        var briefsDiffer = false
        var bookmarks: [(old: UUID, new: UUID)] = []
        var music: [(from: URL, name: String)] = []
    }

    func join() -> Result {
        var result = Result(project: films[0].project), name = films[0].name
        func files(_ film: Film, _ names: [String: String]) -> [(from: URL, name: String)] {
            names.sorted { $0.key < $1.key }.compactMap { old, new in film.url.map { ($0.appending(path: "Music/" + old), new) } }
        }
        result.music = files(films[0], Dictionary(uniqueKeysWithValues: films[0].project.ownMusic.map { ($0, $0) }))
        for film in films.dropFirst() {
            let joined = JoinedProject(result.project, film.project, names: (name, film.name), places: store.places(of: film.project, in: result.project),
                                       music: Set(result.music.map(\.name)), clocks: clocks, brief: brief)
            result.project = joined.project
            result.notes += joined.notes
            result.clocksDiffer = result.clocksDiffer || joined.clocksDiffer
            result.briefsDiffer = result.briefsDiffer || joined.briefsDiffer
            result.bookmarks += joined.bookmarks
            result.music += files(film, joined.music)
            name = film.name
        }
        return result
    }
}

struct JoinView: View {
    @Bindable var joiner: ProjectJoiner
    @State private var name = ""
    @State private var result: ProjectJoiner.Result?
    @State private var made: [URL]?
    @State private var problem: String?
    @State private var writing = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("合併成新專案").font(.title3.weight(.semibold))
            if let made {
                NewProjectsView(urls: made) { url in Task { await joiner.store.open(url) } }
            } else {
                Text("每個專案的章節排在一起，片序、取景和標記都不變。原來的專案保留不動。").foregroundStyle(.secondary)
                VStack(spacing: 6) {
                    ForEach(Array(joiner.films.enumerated()), id: \.element.id) { index, film in row(film, index) }
                }
                if let result {
                    TextField("新專案的名稱", text: $name).textFieldStyle(.roundedBorder)
                    Text("合併後 \(result.project.chapters.count) 章 · \(result.project.sources.count) 支影片 · 已留用 \(result.project.segments.filter { $0.mark == .keep }.count) · \(result.project.length)")
                        .monospacedDigit()
                    if result.clocksDiffer { choice("同一支影片的相機時差不同，採用", $joiner.clocks) }
                    if result.briefsDiffer { choice("影片方向不同，採用", $joiner.brief) }
                    ForEach(result.notes, id: \.self) { Label($0, systemImage: "info.circle").foregroundStyle(.secondary) }
                }
                if let problem { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
                HStack {
                    Spacer()
                    if writing { ProgressView().controlSize(.small) }
                    Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("建立合併的專案…", action: create).keyboardShortcut(.defaultAction).disabled(result == nil || writing)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            name = joiner.films.map(\.name).joined(separator: "＋")
            result = joiner.join()
        }
        .onChange(of: joiner.films.map(\.id)) { result = joiner.join() }
        .onChange(of: joiner.clocks) { result = joiner.join() }
        .onChange(of: joiner.brief) { result = joiner.join() }
    }

    private func choice(_ title: String, _ value: Binding<JoinedProject.Choice>) -> some View {
        Picker(title, selection: value) {
            Text("前面的專案").tag(JoinedProject.Choice.first)
            Text("後面的專案").tag(JoinedProject.Choice.second)
        }
        .fixedSize()
    }

    private func row(_ film: ProjectJoiner.Film, _ index: Int) -> some View {
        HStack {
            Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(film.name).lineLimit(1)
                Text(film.project.showsChapters ? film.project.chapterOrder.prefix(4).map(film.project.chapterName).joined(separator: "、") + (film.project.chapters.count > 4 ? "…共 \(film.project.chapters.count) 章" : "") : "沒有分章")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(film.project.length).monospacedDigit().foregroundStyle(.secondary)
            Button("往前", systemImage: "arrow.up") { joiner.films.swapAt(index, index - 1) }.disabled(index == 0)
            Button("往後", systemImage: "arrow.down") { joiner.films.swapAt(index, index + 1) }.disabled(index == joiner.films.count - 1)
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
        .padding(10)
        .background(Theme.card, in: .rect(cornerRadius: 7))
    }

    private func create() {
        guard let result, let place = NewProjects.choosePlace(near: joiner.store.url, for: 1) else { return }
        writing = true
        problem = nil
        Task {
            defer { writing = false }
            do {
                made = try await joiner.store.write([.init(name: name, project: result.project, music: result.music)], to: place, bookmarks: result.bookmarks)
            } catch { problem = error.localizedDescription }
        }
    }
}

extension ProjectStore {
    /// Reads the projects without opening them. The one that is open takes part as it stands.
    func joinProjects(_ urls: [URL]) async {
        await flush()
        var films: [ProjectJoiner.Film] = []
        if isReady, let url, let name { films.append(.init(name: name, project: project, url: url, access: nil)) }
        for other in urls where other.standardizedFileURL != url?.standardizedFileURL {
            let access = MediaFolderAccess(other)
            do {
                films.append(.init(name: other.deletingPathExtension().lastPathComponent, project: try await read(other), url: other, access: access))
            } catch {
                problem = "無法讀取「\(other.lastPathComponent)」：\(error.localizedDescription)"
                return
            }
        }
        guard films.count > 1 else {
            problem = "請再選一個專案來合併。"
            return
        }
        joiner = ProjectJoiner(store: self, films: films)
    }

    func ownMusic(_ file: String) -> URL? { url?.appending(path: "Music/" + file) }
}

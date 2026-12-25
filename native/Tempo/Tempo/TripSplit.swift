import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Divides a large import into films, by days that belong together. Only a suggestion until the user makes the projects.
struct TripSplit: Equatable {
    struct Day: Equatable, Identifiable {
        let id: Date
        var sources: [UUID]
        /// Recordings of this day.
        var activities: [UUID]
        /// Belongs with the day before.
        var joined = false
        /// Joined although it lies some way off. The first place to cut.
        var loose = false
        /// Too little filmed to be worth a film.
        var stray = false
        var start: Project.Place?
        var end: Project.Place?
        var middle: Project.Place?
    }

    var days: [Day] = []

    /// Tried on a large real import. Every value between half and twice these gave nearly the same films.
    private static let fewest = 12, near = 5_000.0, region = 60_000.0

    init(_ project: Project, tracks: [UUID: ActivityTrack]) {
        let clock = TripClock(project, tracks: tracks)
        var places: [Date: [(time: Date, place: Project.Place)]] = [:], found: [Date: Day] = [:]
        for source in project.sources {
            guard let time = source.time else { continue }
            let id = clock.dayStart(time)
            found[id, default: Day(id: id, sources: [], activities: [])].sources.append(source.id)
            let ridden = clock.ride(at: time)?.track.point(at: time.timeIntervalSince1970)?.place
            if let place = ridden ?? source.info?.place { places[id, default: []].append((time, place)) }
        }
        for activity in project.activities where activity.ignored != true {
            let id = clock.dayStart(activity.start)
            guard found[id] != nil else { continue }
            found[id]!.activities.append(activity.id)
            let points = tracks[activity.id]?.points.filter { $0.place != nil } ?? []
            for index in stride(from: 0, to: points.count, by: max(1, points.count / 50)) + (points.isEmpty ? [] : [points.count - 1]) {
                places[id, default: []].append((Date(timeIntervalSince1970: points[index].time), points[index].place!))
            }
        }
        days = found.values.sorted { $0.id < $1.id }.map { day in
            var day = day
            let own = (places[day.id] ?? []).sorted { $0.time < $1.time }.map(\.place)
            day.start = own.first
            day.end = own.last
            if !own.isEmpty {
                day.middle = .init(latitude: own.map(\.latitude).sorted()[own.count / 2], longitude: own.map(\.longitude).sorted()[own.count / 2])
            }
            day.stray = day.sources.count < Self.fewest && day.activities.isEmpty
            return day
        }
        // One small day is all there is.
        if days.allSatisfy(\.stray) { for index in days.indices { days[index].stray = false } }
        var last: Int?
        for index in days.indices where !days[index].stray {
            defer { last = index }
            guard let last else { continue }
            let before = days[last], day = days[index]
            let gap = Int((day.id.timeIntervalSince(before.id) / 86_400).rounded())
            if gap <= 1, let from = before.end, let to = day.start, from.distance(to: to) <= Self.near {
                days[index].joined = true
            } else if gap <= 2, before.activities.isEmpty == day.activities.isEmpty {
                // Without positions, neighbouring days are taken for one trip.
                let far = before.middle.flatMap { a in day.middle.map { a.distance(to: $0) } }
                if far.map({ $0 <= Self.region }) ?? (gap <= 1) {
                    days[index].joined = true
                    days[index].loose = true
                }
            }
        }
    }

    /// The days of each film.
    var groups: [[Day]] {
        days.filter { !$0.stray }.reduce(into: []) { groups, day in
            if day.joined, !groups.isEmpty { groups[groups.count - 1].append(day) } else { groups.append([day]) }
        }
    }

    var strays: [Day] { days.filter(\.stray) }

    /// Cuts where the days hang together least, or else between all of them.
    mutating func cut(_ group: [Day]) {
        let inner = Set(group.dropFirst().map(\.id)), loose = Set(group.dropFirst().filter(\.loose).map(\.id))
        for index in days.indices where (loose.isEmpty ? inner : loose).contains(days[index].id) { days[index].joined = false }
    }

    mutating func joinToPrevious(_ group: [Day]) {
        if let index = days.firstIndex(where: { $0.id == group.first?.id }) { days[index].joined = true }
    }

    /// A small day in the middle of a film becomes part of it. Elsewhere it is a film of its own.
    mutating func keep(_ day: Day) {
        guard let index = days.firstIndex(where: { $0.id == day.id }) else { return }
        days[index].stray = false
        days[index].joined = days[(index + 1)...].first { !$0.stray }?.joined ?? false
    }
}

/// Reads the footage once, suggests the films, and writes one project for each. The footage itself is only read.
@MainActor @Observable
final class TripSplitter: Identifiable {
    enum State: Equatable { case reading, ready, writing, done([URL]), failed(String) }

    private(set) var state = State.reading
    private(set) var project = Project()
    var split: TripSplit?
    var names: [Date: String] = [:]
    var skipped: Set<Date> = []
    private(set) var tracks: [UUID: ActivityTrack] = [:]
    @ObservationIgnored private var files: [MediaFile] = []
    @ObservationIgnored private var urls: [UUID: URL] = [:]
    @ObservationIgnored private var access: [MediaFolderAccess] = []
    @ObservationIgnored private let bookmarks: Bookmarks
    @ObservationIgnored private let makeDisk: @Sendable (URL) -> ProjectDisk

    init(bookmarks: Bookmarks, makeDisk: @escaping @Sendable (URL) -> ProjectDisk) {
        self.bookmarks = bookmarks
        self.makeDisk = makeDisk
    }

    var clock: TripClock { TripClock(project, tracks: tracks) }

    /// Folders with footage, folders with recordings, and single recordings, in any mix.
    func read(_ picked: [URL]) async {
        state = .reading
        access = picked.map(MediaFolderAccess.init)
        var next = Project(), recordings: [(UUID, URL, Project.Location?)] = []
        do {
            for url in picked {
                if ActivityFile.types.contains(url.pathExtension.lowercased()) {
                    recordings.append((UUID(), url, nil))
                    continue
                }
                let folder = Project.Folder(name: url.lastPathComponent), known = Set(files.map(\.url.standardizedFileURL.path))
                let listing = try await Task.detached { try MediaFolder.listing(of: url, id: folder.id) }.value
                let videos = listing.videos.filter { !known.contains($0.url.standardizedFileURL.path) }
                recordings += listing.activities.map { (UUID(), $0.url, $0.location) }
                urls[folder.id] = url
                guard !videos.isEmpty else { continue }
                next.folders.append(folder)
                files += await MediaFolder.readingInfo(of: videos, except: [])
            }
        } catch {
            state = .failed("無法讀取素材：\(error.localizedDescription)")
            return
        }
        guard !files.isEmpty else {
            state = .failed("選擇的資料夾裡沒有 MOV 或 MP4 影片。")
            return
        }
        next.merge(files)
        let read = await ProjectStore.read(recordings.map { ($0.0, $0.1) })
        for (id, url, location) in recordings {
            guard let track = read[id] else { continue }
            var activity = ProjectStore.describe(track, id: id, name: url.lastPathComponent)
            activity.location = location
            guard !next.activities.contains(where: { $0.covers(activity) }) else { continue }
            next.activities.append(activity)
            tracks[id] = track
            urls[id] = url
        }
        next.activities.sort { $0.start < $1.start }
        next.settleClocks()
        project = next
        split = TripSplit(next, tracks: tracks)
        state = .ready
    }

    func name(of group: [TripSplit.Day]) -> String {
        guard let first = group.first, let last = group.last else { return "" }
        if let name = names[first.id] { return name }
        let date = clock.date(first.id.addingTimeInterval(12 * 3600)), end = clock.shortDate(last.id.addingTimeInterval(12 * 3600))
        let days = group.count > 1 ? "\(date)–\(end.replacing("/", with: "."))" : date
        // Folder names are the user's own words for a place.
        let own = Set(group.flatMap(\.sources))
        let counts = Dictionary(project.sources.filter { own.contains($0.id) }.map { ($0.location.folder, 1) }, uniquingKeysWith: +)
        guard project.folders.count > 1, let most = counts.max(by: { $0.value < $1.value }), most.value * 10 >= own.count * 8,
              let folder = project.folders.first(where: { $0.id == most.key }) else { return days }
        return "\(days) \(ChapterSuggestion.placeName(folder.name))"
    }

    /// One film: only its videos, its recordings, and chapters to start with. Also where each of its folders is.
    func film(of group: [TripSplit.Day]) -> (project: Project, roots: [UUID: URL]) {
        let own = Set(group.flatMap(\.sources)), rides = Set(group.flatMap(\.activities))
        let places = Set(project.sources.filter { own.contains($0.id) }.map(\.location))
        var film = Project()
        // Every project finds its folders through bookmarks of its own.
        let ids = Dictionary(uniqueKeysWithValues: project.folders.map { ($0.id, UUID()) })
        func moved(_ place: Project.Location) -> Project.Location { .init(folder: ids[place.folder] ?? place.folder, path: place.path) }
        film.folders = project.folders.compactMap { folder in
            let paths = places.filter { $0.folder == folder.id }.map(\.path).sorted()
            return paths.isEmpty ? nil : .init(id: ids[folder.id]!, name: folder.name, only: paths)
        }
        film.merge(files.filter { places.contains($0.location) }.map { file in
            MediaFile(url: file.url, location: moved(file.location), fileSize: file.fileSize, captured: file.captured, info: file.info, proxy: file.proxy)
        })
        film.zone = project.zone
        film.activities = project.activities.filter { rides.contains($0.id) }.map { activity in
            var activity = activity
            // Recordings may lie in a folder this film has no videos from.
            activity.location = activity.location.flatMap { place in film.folders.contains { $0.id == ids[place.folder] } ? moved(place) : nil }
            return activity
        }
        film.settleClocks()
        film.adopt(ChapterSuggestion.chapters(for: film, tracks: tracks))
        return (film, Dictionary(uniqueKeysWithValues: ids.compactMap { old, new in urls[old].map { (new, $0) } }))
    }

    /// Writes the projects side by side. Nothing that exists is replaced.
    func write(to place: URL) async {
        guard let split, state == .ready else { return }
        if let inside = urls.values.first(where: { $0.contains(place) || $0.standardizedFileURL == place.standardizedFileURL }) {
            state = .failed("「\(inside.lastPathComponent)」是素材資料夾，Tempo 不寫入裡面。請選別的位置。")
            return
        }
        state = .writing
        var made: [URL] = []
        for group in split.groups where !skipped.contains(group[0].id) {
            let (film, roots) = film(of: group)
            var name = name(of: group).components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-")
            if name.trimmingCharacters(in: .whitespaces).isEmpty { name = "未命名影片" }
            var url = place.appending(path: name + ".tempo"), count = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = place.appending(path: "\(name) \(count).tempo")
                count += 1
            }
            for folder in film.folders {
                if let root = roots[folder.id] { bookmarks.remember(root, for: folder.id.uuidString, readOnly: true) }
            }
            for activity in film.activities where activity.location == nil {
                if let file = urls[activity.id] { bookmarks.remember(file, for: activity.id.uuidString, readOnly: true) }
            }
            do {
                try await makeDisk(url).create(film)
                made.append(url)
            } catch {
                state = .failed("「\(name)」建立失敗：\(error.localizedDescription)" + (made.isEmpty ? "" : "\n前面 \(made.count) 個已經建立。"))
                return
            }
        }
        state = .done(made)
    }

    func back() { if split != nil { state = .ready } }
}

/// The suggested films, to be renamed, cut, joined or left out before anything is made.
struct TripSplitView: View {
    let splitter: TripSplitter
    let open: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("分成幾部片").font(.title3.weight(.semibold))
            switch splitter.state {
            case .reading:
                ProgressView("正在讀取素材與活動記錄").frame(maxWidth: .infinity, minHeight: 200)
                HStack { Spacer(); Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction) }
            case .ready: suggestion
            case .writing: ProgressView("正在建立專案").frame(maxWidth: .infinity, minHeight: 200)
            case .done(let urls): done(urls)
            case .failed(let message):
                Text(message).foregroundStyle(.orange).textSelection(.enabled)
                HStack {
                    Spacer()
                    if splitter.split != nil { Button("回到清單") { splitter.back() } }
                    Button("關閉", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(20)
        .frame(width: 620)
    }

    @ViewBuilder private var suggestion: some View {
        if let split = splitter.split {
            let groups = split.groups, chosen = groups.filter { !splitter.skipped.contains($0[0].id) }
            Text("依日期和地點把連在一起的日子放進同一部片。名稱和分法都能改，按「建立」才會產生專案，素材不會被搬動或複製。")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(groups.enumerated()), id: \.element[0].id) { index, group in row(group, first: index == 0) }
                    if !split.strays.isEmpty { strays(split.strays) }
                }
            }
            .frame(minHeight: 160, maxHeight: 380)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("建立 \(chosen.count) 個專案…", action: create).keyboardShortcut(.defaultAction).disabled(chosen.isEmpty)
            }
        }
    }

    private func row(_ group: [TripSplit.Day], first: Bool) -> some View {
        let id = group[0].id, on = !splitter.skipped.contains(id), rides = group.flatMap(\.activities).count
        return HStack(spacing: 10) {
            Toggle("建立", isOn: Binding(get: { on }, set: { if $0 { splitter.skipped.remove(id) } else { splitter.skipped.insert(id) } })).labelsHidden()
            VStack(alignment: .leading, spacing: 3) {
                TextField("專案名稱", text: Binding(get: { splitter.name(of: group) }, set: { splitter.names[id] = $0 })).textFieldStyle(.roundedBorder)
                Text("\(group.count) 天 · \(group.flatMap(\.sources).count) 支影片" + (rides > 0 ? " · \(rides) 份活動記錄" : ""))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            .opacity(on ? 1 : 0.5)
            if !first { Button("併入上一部") { splitter.split?.joinToPrevious(group) } }
            Button("拆開") { splitter.split?.cut(group) }.disabled(group.count < 2)
                .help("從距離較遠的那幾天拆開。都很近的話，每天各一部")
        }
        .controlSize(.small)
        .padding(10)
        .background(Theme.card, in: .rect(cornerRadius: 7))
    }

    private func strays(_ days: [TripSplit.Day]) -> some View {
        DisclosureGroup("\(days.flatMap(\.sources).count) 支零星影片不放進任何專案") {
            ForEach(days) { day in
                HStack {
                    Text("\(splitter.clock.shortDate(day.id.addingTimeInterval(12 * 3600)))　\(day.sources.count) 支").monospacedDigit()
                    Spacer()
                    Button("放進來") { splitter.split?.keep(day) }
                }
                .controlSize(.small)
            }
        }
        .foregroundStyle(.secondary)
        .padding(10)
    }

    private func done(_ urls: [URL]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已建立 \(urls.count) 個專案。先開哪一部？").foregroundStyle(.secondary)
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
            HStack {
                Button("在 Finder 顯示") { NSWorkspace.shared.activateFileViewerSelecting(urls) }
                Spacer()
                Button("關閉", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    private func create() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = "專案檔要放在哪個資料夾？請選素材資料夾以外的位置。"
        panel.prompt = "建立在這裡"
        guard panel.runModal() == .OK, let place = panel.url else { return }
        Task { await splitter.write(to: place) }
    }
}

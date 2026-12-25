import Foundation

/// Chapters worked out from times, tracks and folders. A starting point the user changes freely.
struct ChapterSuggestion {
    private struct Clip {
        let time: Date
        let folder: UUID
        let place: Project.Place?
    }

    private struct Run {
        var clips: [Clip]
        var phase: Phase?
        var hike: Int?
        var day: Int
    }

    enum Phase: Int { case before, up, top, down, after
        var name: String { ["出發前", "上山", "山頂", "下山", "下山後"][rawValue] }
    }

    /// Fewer clips than this do not make a chapter of their own.
    private static let least = 3
    /// The top is everything this close to the highest point, in metres.
    private static let near = 90.0

    static func chapters(for project: Project, tracks: [UUID: ActivityTrack]) -> [Project.Chapter] {
        let clips = project.sources.compactMap { source in
            source.time.map { Clip(time: $0, folder: source.location.folder, place: source.info?.place) }
        }.sorted { $0.time < $1.time }
        guard clips.count >= 2 * least else { return [] }
        let clock = TripClock(project, tracks: tracks)
        let hikes = project.activities.filter { $0.ignored != true }.compactMap { tracks[$0.id].flatMap(Hike.init) }

        var runs: [Run] = []
        for clip in clips {
            let day = clock.day(clip.time)
            let hike = hikes.firstIndex { clock.day(Date(timeIntervalSince1970: $0.start)) == day }
            let phase = hike.map { hikes[$0].phase(at: clip.time.timeIntervalSince1970) }
            if let last = runs.last, last.day == day, last.phase == phase, last.hike == hike, let previous = last.clips.last,
               phase != nil || !breaks(previous, clip) {
                runs[runs.count - 1].clips.append(clip)
            } else {
                runs.append(Run(clips: [clip], phase: phase, hike: hike, day: day))
            }
        }
        merge(&runs)
        guard runs.count > 1 else { return [] }
        return name(runs, project, clock)
    }

    /// Hours without filming, or another place altogether.
    private static func breaks(_ a: Clip, _ b: Clip) -> Bool {
        if b.time.timeIntervalSince(a.time) > 3 * 3600 { return true }
        guard let from = a.place, let to = b.place else { return false }
        return from.distance(to: to) > 80_000
    }

    /// A few stray clips join the neighbour on the same day, or else the one closer in time.
    private static func merge(_ runs: inout [Run]) {
        while runs.count > 1, let index = runs.indices.filter({ runs[$0].clips.count < least })
            .min(by: { runs[$0].clips.count < runs[$1].clips.count }) {
            func distance(_ other: Int) -> Double {
                guard runs.indices.contains(other) else { return .infinity }
                let gap = other < index ? runs[index].clips[0].time.timeIntervalSince(runs[other].clips.last!.time)
                    : runs[other].clips[0].time.timeIntervalSince(runs[index].clips.last!.time)
                return gap + (runs[other].day == runs[index].day ? 0 : 1e9)
            }
            let into = distance(index - 1) <= distance(index + 1) ? index - 1 : index + 1
            let clips = runs[index].clips
            if into < index { runs[into].clips += clips } else { runs[into].clips = clips + runs[into].clips }
            runs.remove(at: index)
        }
    }

    /// "2026.8.13 旭岳" is 旭岳. The day is shown elsewhere.
    static func placeName(_ folder: String) -> String {
        let rest = folder.replacing(/^\d{4}[.\-_\/ ]?\d{1,2}[.\-_\/ ]?\d{1,2}[\s_\-.]*/, with: "")
        return rest.isEmpty ? folder : String(rest)
    }

    private static func name(_ runs: [Run], _ project: Project, _ clock: TripClock) -> [Project.Chapter] {
        let folder = Dictionary(uniqueKeysWithValues: project.folders.map { ($0.id, placeName($0.name)) })
        let several = Set(project.sources.map(\.location.folder)).count > 1
        let perDay = Dictionary(grouping: runs, by: \.day).mapValues(\.count)
        var used: [String: Int] = [:]
        return runs.map { run in
            // Folder names are the user's own words for a place.
            let counts = Dictionary(run.clips.map { ($0.folder, 1) }, uniquingKeysWith: +)
            let own = counts.max { $0.value < $1.value }.flatMap { most in
                several && most.value * 10 >= run.clips.count * 8 ? folder[most.key] : nil
            }
            let start = run.clips[0].time, day = own ?? "Day \(run.day)"
            var title = run.phase.map { "\(day) · \($0.name)" }
                ?? ((perDay[run.day] ?? 1) > 1 ? "\(day) · \(clock.partOfDay(start))"
                    : own ?? "Day \(run.day) · \(clock.shortDate(start))")
            used[title, default: 0] += 1
            if let count = used[title], count > 1 { title += " \(count)" }
            var chapter = Project.Chapter(title: title)
            chapter.start = start
            chapter.suggested = true
            return chapter
        }
    }

    /// An outing on foot with a clear way up.
    private struct Hike {
        let start: Double, end: Double
        let top: ClosedRange<Double>

        init?(_ track: ActivityTrack) {
            let onFoot: Set = ["hiking", "climbing", "walking", "running"]
            guard track.sport.map(onFoot.contains) ?? true else { return nil }
            let points = track.points.filter { $0.altitude != nil }
            guard let peak = points.max(by: { $0.altitude! < $1.altitude! }), let first = points.first,
                  peak.altitude! - first.altitude! > 250, track.sport != nil || (track.points.last?.distance ?? 0) < 60_000 else { return nil }
            (start, end) = (track.start, track.end)
            guard let summit = peak.place else {
                top = (peak.time - 300)...(peak.time + 300)
                return
            }
            // People wander about on the top. Coming back much later is another visit.
            var from = peak.time, to = peak.time
            let close = points.filter { $0.place.map { summit.distance(to: $0) < ChapterSuggestion.near } ?? false }.map(\.time)
            for time in close.reversed() where time < from && from - time < 1200 { from = time }
            for time in close where time > to && time - to < 1200 { to = time }
            top = from...to
        }

        func phase(at time: Double) -> Phase {
            if time < start - 60 { return .before }
            if time > end + 60 { return .after }
            if top.contains(time) { return .top }
            return time < top.lowerBound ? .up : .down
        }
    }
}

extension Project {
    /// Nothing about the chapters was decided by the user yet.
    var chaptersAreUntouched: Bool {
        let only = chapters.count == 1 && chapters[0].title == nil && chapters[0].start == nil
        return cards.isEmpty && musicGroups.isEmpty && (only || chapters.allSatisfy { $0.suggested == true })
    }

    /// Replaces all chapters. Cards go where their footage was filmed. Music that covered the whole film still does.
    mutating func adopt(_ suggested: [Chapter]) {
        guard !suggested.isEmpty else { return }
        let before = shots
        let old = chapterOrder.compactMap(chapterIndex).map { chapters[$0] }
        let whole = musicGroups.count == 1 && Set(musicGroups[0].chapters) == Set(chapters.map(\.id))
        let time = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.time) })
        let part = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0.source) })
        let segment = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.segment) })
        chapters = suggested
        var current = 0
        // Photos and colours stay with the shot in front of them.
        for card in old.flatMap(\.cards) {
            if let source = segment[card].flatMap({ $0 }).flatMap({ part[$0] }), let time = time[source].flatMap({ $0 }) {
                current = chapterIndex(at: time) ?? current
            }
            chapters[current].cards.append(card)
        }
        if whole {
            musicGroups[0].chapters = chapters.map(\.id)
            arrangement = [.group(musicGroups[0].id)]
        } else {
            musicGroups = []
            arrangement = chapters.map { .chapter($0.id) }
        }
        if old.contains(where: { $0.order == .manual }) {
            for index in chapters.indices { chapters[index].order = .manual }
        }
        holdLengths(before)
    }
}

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
        /// Which part of which outing this is.
        var part: Part?
        var day: Int
    }

    private struct Part: Equatable {
        let outing: Int
        let index: Int
        let name: String
    }

    /// Fewer clips than this do not make a chapter of their own. More are needed on a day with hundreds.
    private static let least = 3
    private static func least(on day: Int, _ runs: [Run]) -> Int { max(least, runs.lazy.filter { $0.day == day }.map(\.clips.count).reduce(0, +) / 40) }
    /// The top is everything this close to the highest point, in metres.
    private static let near = 90.0
    /// Filming that starts a little early or ends a little late still belongs to the outing.
    private static let margin = 300.0

    static func chapters(for project: Project, tracks: [UUID: ActivityTrack]) -> [Project.Chapter] {
        let clips = project.sources.compactMap { source in
            source.time.map { Clip(time: $0, folder: source.location.folder, place: source.info?.place) }
        }.sorted { $0.time < $1.time }
        guard clips.count >= 2 * least else { return [] }
        let clock = TripClock(project, tracks: tracks)
        let outings = project.activities.filter { $0.ignored != true }.compactMap { activity in
            tracks[activity.id].flatMap { Outing($0, clock: { clock.clock(Date(timeIntervalSince1970: $0)) }) }
        }

        var runs: [Run] = []
        for clip in clips {
            let day = clock.day(clip.time), time = clip.time.timeIntervalSince1970
            // Of two recordings on one day, the one that covers the moment, or else the closer one.
            let outing = outings.indices.filter { clock.day(Date(timeIntervalSince1970: outings[$0].start)) == day }
                .min { outings[$0].distance(to: time) < outings[$1].distance(to: time) }
            let part = outing.map { index in
                let (place, name) = outings[index].part(at: time)
                return Part(outing: index, index: place, name: name)
            }
            if let last = runs.last, last.day == day, last.part == part, let previous = last.clips.last,
               part != nil || !breaks(previous, clip) {
                runs[runs.count - 1].clips.append(clip)
            } else {
                runs.append(Run(clips: [clip], part: part, day: day))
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
        while runs.count > 1, let index = runs.indices.filter({ runs[$0].clips.count < least(on: runs[$0].day, runs) })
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

    /// "2025.1.31 Somewhere" is Somewhere. The day is shown elsewhere.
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
            var title = run.part.map { "\(day) · \($0.name)" }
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

    /// A recorded outing in parts: the way up, tops, long rests, and what lies between them.
    struct Outing {
        struct Stretch: Equatable {
            var range: ClosedRange<Double>
            var name: String
        }

        /// Time spent in one place at one height.
        struct Stay: Equatable {
            var from: Double, to: Double
            var place: Project.Place
            var height: Double
            var length: Double { to - from }
        }

        private(set) var stretches: [Stretch] = []
        let start: Double, end: Double
        private let onFoot: Bool

        /// Nil when nothing divides it.
        init?(_ track: ActivityTrack, clock: (Double) -> String) {
            let feet: Set = ["hiking", "climbing", "walking", "running"]
            let points = track.points.filter { $0.altitude != nil }
            (start, end) = (track.start, track.end)
            guard let peak = points.max(by: { $0.altitude! < $1.altitude! }), let first = points.first else { return nil }
            let climbs = peak.altitude! - first.altitude! > 250
            onFoot = track.sport.map(feet.contains) ?? (climbs && (track.points.last?.distance ?? 0) < 60_000)

            let stays = Self.stays(points), tops = onFoot ? Self.tops(points) : []
            func holds(_ stay: Stay, _ top: ActivityTrack.Point) -> Bool { stay.from - 300 <= top.time && top.time <= stay.to + 300 }
            let visited = tops.filter { top in stays.contains { holds($0, top) } }
            if onFoot, visited.count < 2 {
                guard climbs else { return nil }
                let top = Self.summit(peak, points)
                stretches = [.init(range: start...top.lowerBound, name: "上山"), .init(range: top, name: "山頂"),
                             .init(range: top.upperBound...end, name: "下山")]
                return
            }
            // Several tops, or a ride: a long rest or a stop on a top is a place of its own. Shorter stops belong to the way.
            let places = stays.filter { stay in stay.length >= 1500 || visited.contains { holds(stay, $0) } }
            guard !places.isEmpty else { return nil }
            func top(of stay: Stay) -> Double? { visited.filter { holds(stay, $0) }.compactMap(\.altitude).max() }
            func metres(_ height: Double) -> String { "\(Int(height.rounded()).formatted(.number.locale(Locale(identifier: "en_US"))))m" }
            var time = start
            for (index, stay) in places.enumerated() {
                if stay.from > time {
                    let next = places[index...].lazy.compactMap(top).first
                    let name = !onFoot ? "騎行 \(clock(time))" : next.map { "往山頂 \(metres($0))" } ?? "下山"
                    stretches.append(.init(range: time...stay.from, name: name))
                }
                stretches.append(.init(range: max(time, stay.from)...max(time, stay.to), name: top(of: stay).map { "山頂 \(metres($0))" } ?? "停留 \(clock(stay.from))"))
                time = max(time, stay.to)
            }
            if end > time { stretches.append(.init(range: time...end, name: onFoot ? "下山" : "騎行 \(clock(time))")) }
        }

        func distance(to time: Double) -> Double { max(start - time, time - end, 0) }

        func part(at time: Double) -> (Int, String) {
            if time < start - ChapterSuggestion.margin { return (-1, "出發前") }
            if time > end + ChapterSuggestion.margin { return (stretches.count, onFoot ? "下山後" : "結束後") }
            let index = stretches.firstIndex { time < $0.range.upperBound } ?? stretches.count - 1
            return (index, stretches[index].name)
        }

        /// The highest point with the time spent around it. Coming back much later is another visit.
        private static func summit(_ peak: ActivityTrack.Point, _ points: [ActivityTrack.Point]) -> ClosedRange<Double> {
            guard let summit = peak.place else { return (peak.time - 300)...(peak.time + 300) }
            var from = peak.time, to = peak.time
            let close = points.filter { $0.place.map { summit.distance(to: $0) < ChapterSuggestion.near } ?? false }.map(\.time)
            for time in close.reversed() where time < from && from - time < 1200 { from = time }
            for time in close where time > to && time - to < 1200 { to = time }
            return from...to
        }

        /// Ten minutes or more within 150 metres and at one height. Climbing slowly is not staying.
        static func stays(_ points: [ActivityTrack.Point]) -> [Stay] {
            let points = points.filter { $0.place != nil && $0.altitude != nil }
            var stays: [Stay] = [], index = 0
            while index < points.count {
                let anchor = points[index], place = anchor.place!
                var last = index
                while last + 1 < points.count, place.distance(to: points[last + 1].place!) <= 150,
                      abs(points[last + 1].altitude! - anchor.altitude!) <= 35 { last += 1 }
                guard points[last].time - anchor.time >= 600 else {
                    index += 1
                    continue
                }
                let stay = Stay(from: anchor.time, to: points[last].time, place: points[(index + last) / 2].place!, height: points[(index + last) / 2].altitude!)
                if let before = stays.last, stay.from - before.to < 180, before.place.distance(to: stay.place) < 225, abs(before.height - stay.height) < 45 {
                    stays[stays.count - 1].to = stay.to
                } else {
                    stays.append(stay)
                }
                index = last + 1
            }
            return stays
        }

        /// Points with at least twenty metres down on both sides.
        static func tops(_ points: [ActivityTrack.Point]) -> [ActivityTrack.Point] {
            let heights = points.indices.map { index -> Double in
                points[max(0, index - 3)...min(points.count - 1, index + 3)].map { $0.altitude! }.sorted()[min(3, index, points.count - 1 - index)]
            }
            var tops: [ActivityTrack.Point] = [], high = 0, low = 0, rising = true
            for index in heights.indices {
                if rising {
                    if heights[index] > heights[high] { high = index }
                    if heights[high] - heights[index] >= 20 {
                        if heights[high] - heights[low] >= 20 { tops.append(points[high]) }
                        rising = false
                        low = index
                    }
                } else {
                    if heights[index] < heights[low] { low = index }
                    if heights[index] - heights[low] >= 20 {
                        rising = true
                        high = index
                    }
                }
            }
            return tops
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

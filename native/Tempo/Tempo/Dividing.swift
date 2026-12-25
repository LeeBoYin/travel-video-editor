import CoreMedia
import Foundation

/// One film becomes two, or two become one. The results are new projects. The ones they come from are not changed.
extension Project {
    /// Sources that no chapter can claim by when they were filmed.
    var undated: Set<UUID> { Set(sources.filter { $0.time.flatMap(chapterIndex(at:)) == nil }.map(\.id)) }

    /// A film of its own from some of the chapters, with the footage, music and recordings that belong to them.
    /// Every video that goes elsewhere is left out of the folders, so it does not come back in.
    func part(_ own: Set<UUID>, withUndated: Bool) -> Project {
        var part = self
        part.id = UUID()
        let before = shots
        part.chapters.removeAll { !own.contains($0.id) }
        let placed = Set(part.chapters.flatMap(\.cards))
        part.cards.removeAll { !placed.contains($0.id) }
        let used = Set(part.cards.compactMap(\.segment)), undated = undated
        let time = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.time) })
        part.segments.removeAll { segment in
            if segment.mark == .keep { return !used.contains(segment.id) }
            if undated.contains(segment.source) { return !withUndated }
            return time[segment.source].flatMap { $0 }.flatMap(chapterIndex(at:)).map { !own.contains(chapters[$0].id) } ?? true
        }
        let filmed = Set(part.segments.map(\.source))
        part.sources.removeAll { !filmed.contains($0.id) }

        part.musicGroups = musicGroups.compactMap { group in
            var group = group
            let whole = group.chapters
            group.chapters.removeAll { !own.contains($0) }
            if whole.isEmpty { return withUndated ? group : nil }
            // Music that is cut starts over on both sides, so its shots are looked at again.
            if group.chapters.count < whole.count { group.id = UUID() }
            return group.chapters.isEmpty ? nil : group
        }
        let renamed = Dictionary(uniqueKeysWithValues: musicGroups.compactMap { old in
            part.musicGroups.first { $0.id == old.id || (!$0.chapters.isEmpty && Set($0.chapters).isSubset(of: old.chapters)) }.map { (old.id, $0.id) }
        })
        part.arrangement = arrangement.compactMap { node in
            switch node {
            case .chapter(let id): own.contains(id) ? node : nil
            case .group(let id): renamed[id].map(Node.group)
            }
        }
        part.holdLengths(before)
        part.startHard()

        // A recording goes where its footage goes. Without footage, to whoever filmed closest to it.
        func distance(_ activity: Activity, _ sources: [Source]) -> TimeInterval {
            sources.compactMap(\.time).map { max(activity.start.timeIntervalSince($0), $0.timeIntervalSince(activity.end), 0) }.min() ?? .infinity
        }
        part.activities.removeAll { distance($0, part.sources) > max(900, distance($0, sources)) }
        part.brief?.moments?.removeAll { $0.chapter.map { !own.contains($0) } ?? false }

        let paths = Dictionary(grouping: part.sources, by: \.location.folder).mapValues { $0.map(\.path).sorted() }
        for index in part.folders.indices { part.folders[index].only = paths[part.folders[index].id] ?? [] }
        part.dropUnusedFolders(except: [])
        return part
    }

    fileprivate var openingCard: UUID? {
        for id in chapterOrder { if let card = chapters.first(where: { $0.id == id })?.cards.first { return card } }
        return nil
    }

    /// The first shot of a film has nothing to cross over from.
    private mutating func startHard() {
        guard let first = openingCard, let index = cards.firstIndex(where: { $0.id == first }), cards[index].transition?.kind == .dissolve else { return }
        cards[index].transition = nil
    }

    /// Cuts a chapter where a day begins, so a film can be divided there. Chapters arranged by hand stay whole.
    mutating func cutChapter(at time: Date, title: String?) {
        guard let index = chapterIndex(at: time) ?? (chapters.count == 1 ? 0 : nil), chapters[index].order == .auto,
              chapters[index].start != time else { return }
        let places = shootingPlaces(), id = chapters[index].id
        if chapters[index].start == nil { chapters[index].start = sources.compactMap(\.time).min() }
        guard let start = chapters[index].start, start < time else { return }
        let later = chapters[index].cards.firstIndex { places[$0]?.source.time.map { $0 >= time } ?? false }
        if let later, later > 0, let new = splitChapter(before: chapters[index].cards[later], title: title).flatMap(chapterIndex) {
            chapters[new].start = time
        } else {
            // All shots are on one side. The other side takes the footage that is still to be reviewed.
            let new = later == 0 ? id : nil, order = chapterOrder
            if let new, let whole = chapterIndex(new) {
                let empty = addChapter(chapters[whole].title, at: .before(new))
                chapters[chapterIndex(empty)!].start = start
                chapters[whole].start = time
                chapters[whole].title = title
            } else if let place = order.firstIndex(of: id) {
                let slot: ChapterSlot = place + 1 < order.count ? .before(order[place + 1]) : groupIndex(ofChapter: id).map { .endOf(group: musicGroups[$0].id) } ?? .end
                let empty = addChapter(title, at: slot)
                chapters[chapterIndex(empty)!].start = time
            }
        }
    }
}

/// Two films as one, and what the user should know about it.
struct JoinedProject {
    enum Choice { case first, second }

    private(set) var project: Project
    /// Things that were decided for the user, in words.
    private(set) var notes: [String] = []
    /// What a bookmark was called, for songs that need a new name in the joined film.
    private(set) var bookmarks: [(old: UUID, new: UUID)] = []
    /// The names of the second film's own music files here.
    private(set) var music: [String: String] = [:]
    private(set) var clocksDiffer = false
    private(set) var briefsDiffer = false

    private var second: Project
    private let folders: [UUID: Place]
    private var sourceOf: [UUID: UUID] = [:]
    private var cardOf: [UUID: UUID] = [:]

    /// Where a folder of the second film lies in the first film.
    struct Place {
        let folder: UUID
        /// The way from there, when it lies inside. Empty when it is the same folder.
        var path = ""
    }

    /// `places` maps folders of the second film that the first one already has. `names` are the names of the films.
    /// `music` are the names already taken by the first film's own music.
    init(_ first: Project, _ second: Project, names: (String, String), places: [UUID: Place] = [:], music taken: Set<String> = [],
         clocks: Choice = .first, brief: Choice = .first) {
        project = first
        self.second = second
        project.id = UUID()
        folders = places.merging(second.folders.filter { folder in first.folders.contains { $0.id == folder.id } }.map { ($0.id, Place(folder: $0.id)) }) { $1 }
        Self.anchor(&project, names.0)
        Self.anchor(&self.second, names.1)
        let before = project.shots

        joinFolders()
        joinSources(clocks)
        renewIDs()
        let joinedShots = before + self.second.shots.map { shot in
            var shot = shot
            shot.card = cardOf[shot.card] ?? shot.card
            return shot
        }
        joinSegments(joinedShots)
        joinBoard(taken)
        joinActivities()
        joinWishes(brief)
        project.holdShots(joinedShots)
    }

    /// Footage finds its chapter by time, so a film without any start would lose its own to the other film.
    private static func anchor(_ project: inout Project, _ name: String) {
        if !project.showsChapters { project.chapters[0].title = name }
        guard !project.chapters.contains(where: { $0.start != nil }), let first = project.chapterOrder.first.flatMap(project.chapterIndex) else { return }
        project.chapters[first].start = project.sources.compactMap(\.time).min()
    }

    private func moved(_ location: Project.Location) -> Project.Location {
        guard let place = folders[location.folder] else { return location }
        return .init(folder: place.folder, path: place.path.isEmpty ? location.path : place.path + "/" + location.path)
    }

    private mutating func joinFolders() {
        for folder in second.folders {
            guard let place = folders[folder.id], let index = project.folders.firstIndex(where: { $0.id == place.folder }) else {
                project.folders.append(folder)
                continue
            }
            guard let only = project.folders[index].only else { continue }
            if folder.only == nil, place.path.isEmpty {
                project.folders[index].only = nil
            } else {
                let more = second.sources.filter { $0.location.folder == folder.id }.map { moved($0.location).path }
                project.folders[index].only = Set(only + more).sorted()
            }
        }
    }

    private mutating func joinSources(_ clocks: JoinedProject.Choice) {
        struct File: Hashable { let name: String, size: Int64, time: Date }
        func file(_ source: Project.Source) -> File? {
            source.fileSize.flatMap { size in source.captured.map { File(name: source.name, size: size, time: $0) } }
        }
        var byPlace = Dictionary(uniqueKeysWithValues: project.sources.enumerated().map { ($1.location, $0) })
        let byID = Dictionary(uniqueKeysWithValues: project.sources.enumerated().map { ($1.id, $0) })
        let byFile = Dictionary(project.sources.enumerated().compactMap { index, source in file(source).map { ($0, index) } }) { first, _ in first }
        for source in second.sources {
            let place = moved(source.location)
            if let index = byID[source.id] ?? byPlace[place] ?? file(source).flatMap({ byFile[$0] }) {
                sourceOf[source.id] = project.sources[index].id
                if project.sources[index].playable == nil { project.sources[index].playable = source.playable }
                if source.wanted == true { project.sources[index].wanted = true }
                if project.sources[index].info == nil { project.sources[index].info = source.info }
                if project.sources[index].captured == nil { project.sources[index].captured = source.captured }
                if (project.sources[index].shift ?? 0) != (source.shift ?? 0) {
                    clocksDiffer = true
                    if clocks == .second { project.sources[index].shift = source.shift }
                }
            } else {
                var source = source
                source.location = place
                sourceOf[source.id] = source.id
                byPlace[place] = project.sources.count
                project.sources.append(source)
            }
        }
    }

    /// A copy of a project has the same names inside. The second film gets new ones where they meet.
    private mutating func renewIDs() {
        func renew(_ ids: [UUID], _ taken: [UUID]) -> [UUID: UUID] {
            let taken = Set(taken)
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, taken.contains($0) ? UUID() : $0) })
        }
        cardOf = renew(second.cards.map(\.id), project.cards.map(\.id))
        let chapter = renew(second.chapters.map(\.id), project.chapters.map(\.id))
        let group = renew(second.musicGroups.map(\.id), project.musicGroups.map(\.id))
        let before = second
        // Shots are worked out from the second film, so its cards change only when they are taken over.
        for index in second.chapters.indices { second.chapters[index].id = chapter[before.chapters[index].id]! }
        for index in second.musicGroups.indices {
            second.musicGroups[index].id = group[before.musicGroups[index].id]!
            second.musicGroups[index].chapters = before.musicGroups[index].chapters.map { chapter[$0]! }
        }
        second.arrangement = before.arrangement.map { node in
            switch node {
            case .chapter(let id): .chapter(chapter[id]!)
            case .group(let id): .group(group[id]!)
            }
        }
        for index in (second.brief?.moments ?? []).indices {
            second.brief!.moments![index].chapter = second.brief!.moments![index].chapter.flatMap { chapter[$0] }
        }
    }

    // MARK: Parts of the footage

    private mutating func joinSegments(_ shots: [Shot]) {
        let start = Dictionary(uniqueKeysWithValues: shots.map { ($0.card, $0.trim.sourceRange) })
        let highest = project.segments.compactMap(\.reviewed).max() ?? 0
        var cards = second.cards
        for index in cards.indices { cards[index].id = cardOf[cards[index].id]! }
        for index in second.segments.indices {
            second.segments[index].source = sourceOf[second.segments[index].source]!
            second.segments[index].reviewed = second.segments[index].reviewed.map { $0 + highest }
        }
        let known = Dictionary(grouping: project.segments, by: \.source)
        var taken = Set(project.segments.map(\.id)), joined: [UUID: [Project.Segment]] = [:], fresh: [Project.Segment] = []
        var twice = 0, titles = 0
        for (source, theirs) in Dictionary(grouping: second.segments, by: \.source).sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let ours = known[source] else {
                for var part in theirs {
                    let old = part.id
                    if !taken.insert(part.id).inserted { part.id = UUID() }
                    for index in cards.indices where cards[index].segment == old { cards[index].segment = part.id }
                    fresh.append(part)
                }
                continue
            }
            let whole = project.sources.first { $0.id == source }?.footage
            let merged = Self.combine(ours, theirs, whole, used: { part, mine in
                (mine ? project.cards : cards).filter { $0.segment == part.id }.map { ($0.id, start[$0.id], $0.start?.time) }
            }, taken: &taken)
            joined[source] = merged.map(\.segment)
            for part in merged {
                for index in project.cards.indices where part.mine.contains(project.cards[index].id) { project.cards[index].segment = part.segment.id }
                for index in cards.indices where part.theirs.contains(cards[index].id) { cards[index].segment = part.segment.id }
                if !part.mine.isEmpty, !part.theirs.isEmpty { twice += 1 }
                if part.titles { titles += 1 }
            }
        }
        var placed = Set<UUID>()
        project.segments = project.segments.flatMap { segment -> [Project.Segment] in
            guard let parts = joined[segment.source] else { return [segment] }
            return placed.insert(segment.source).inserted ? parts : []
        } + fresh
        second.cards = cards
        for index in second.chapters.indices { second.chapters[index].cards = second.chapters[index].cards.map { cardOf[$0]! } }
        if twice > 0 { notes.append("\(twice) 段素材在兩個專案都有留用，兩張卡都保留。") }
        if titles > 0 { notes.append("\(titles) 段素材的標題不同，用前面專案的標題。") }
    }

    private struct Part {
        var segment: Project.Segment
        var mine: Set<UUID>
        var theirs: Set<UUID>
        var titles: Bool
    }

    /// Puts two reviews of the same video together. Both ways of splitting it stay, except through a shot the other film uses.
    private static func combine(_ ours: [Project.Segment], _ theirs: [Project.Segment], _ whole: CMTimeRange?,
                                used: (Project.Segment, Bool) -> [(card: UUID, range: CMTimeRange?, start: CMTime?)],
                                taken: inout Set<UUID>) -> [Part] {
        typealias Use = (card: UUID, range: CMTimeRange?, start: CMTime?)
        // Not read yet, so it was never split either.
        let whole = whole ?? CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
        func range(_ part: Project.Segment) -> CMTimeRange { part.range?.timeRange ?? whole }
        let mine = ours.map { ($0, range($0), used($0, true)) }, other = theirs.map { ($0, range($0), used($0, false)) }
        func cuts(_ parts: [(Project.Segment, CMTimeRange, [Use])]) -> [CMTime] { parts.flatMap { [$0.1.start, $0.1.end] } }
        func inside(_ time: CMTime, _ parts: [(Project.Segment, CMTimeRange, [Use])]) -> Bool {
            parts.contains { $0.2.contains { use in use.range.map { $0.start < time && time < $0.end } ?? false } }
        }
        let a = cuts(mine), b = cuts(other)
        let lines = (a.filter { b.contains($0) || !inside($0, other) } + b.filter { a.contains($0) || !inside($0, mine) }).sorted()
        var times: [CMTime] = []
        // Splits that nearly meet would leave a part too short to pick.
        for time in lines where times.last.map({ time - $0 >= CMTime(value: 1, timescale: 5) }) ?? true { times.append(time) }
        if let last = lines.last, let end = times.last, end < last { if times.count > 1 { times[times.count - 1] = last } else { times.append(last) } }

        let spans = zip(times, times.dropFirst()).map { CMTimeRange(start: $0, end: $1) }.filter { span in
            (mine + other).contains { !$0.1.intersection(span).isEmpty }
        }
        /// Where each shot belongs now: the span its first picture is in.
        func home(_ use: Use, _ own: CMTimeRange) -> Int {
            let start = min(max(use.range?.start ?? use.start ?? own.start, own.start), own.end - RenderPlan.frameDuration)
            return spans.firstIndex { $0.containsTime(start) } ?? spans.lastIndex { $0.start <= start } ?? 0
        }
        func cards(_ parts: [(Project.Segment, CMTimeRange, [Use])], _ index: Int) -> Set<UUID> {
            Set(parts.flatMap { part in part.2.filter { home($0, part.1) == index }.map(\.card) })
        }
        var spent = Set<UUID>()
        return spans.enumerated().map { index, span in
            let first = mine.filter { !$0.1.intersection(span).isEmpty }.map(\.0), second = other.filter { !$0.1.intersection(span).isEmpty }.map(\.0)
            let own = cards(mine, index), their = cards(other, index), all = first + second
            var segment = Project.Segment(source: ours[0].source)
            // A part keeps its name where it stays whole, or else in the first piece of it.
            if let same = first.first(where: { range($0) == span }) ?? first.first(where: { !spent.contains($0.id) && !spans.contains(range($0)) }) {
                spent.insert(same.id)
                segment.id = same.id
            } else if let exact = second.first(where: { range($0) == span }), taken.insert(exact.id).inserted {
                segment.id = exact.id
            }
            segment.range = span == whole ? nil : MediaRange(span)
            // Kept stays with the shot. What is left of a kept part goes by the other review.
            let marks = all.map(\.mark)
            segment.mark = !own.isEmpty || !their.isEmpty ? .keep : [.maybe, .reject].first(where: marks.contains) ?? .unreviewed
            segment.reviewed = segment.mark == .unreviewed ? nil : all.filter { $0.mark == segment.mark }.compactMap(\.reviewed).max()
            let titles = [first, second].compactMap { $0.lazy.compactMap(\.title).first }
            segment.title = titles.first
            let tags = all.compactMap(\.tags)
            segment.tags = tags.isEmpty ? nil : tags.joined().reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
            let notes = all.compactMap(\.note).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            segment.note = notes.isEmpty ? nil : notes.joined(separator: "\n")
            return Part(segment: segment, mine: own, theirs: their, titles: titles.count == 2 && titles[0] != titles[1])
        }
    }

    // MARK: Board and music

    private mutating func joinBoard(_ taken: Set<String>) {
        var names = taken
        let known = Set(project.musicGroups.flatMap(\.tracks).map(\.id))
        func track(_ track: Project.Track) -> Project.Track {
            var track = track
            track.location = track.location.map(moved)
            if known.contains(track.id) {
                let new = UUID()
                if track.location == nil, track.file == nil { bookmarks.append((track.id, new)) }
                track.id = new
            }
            if let file = track.file {
                if music[file] == nil {
                    var name = file, count = 2
                    let base = (file as NSString).deletingPathExtension, type = (file as NSString).pathExtension
                    while !names.insert(name).inserted {
                        name = "\(base) \(count)" + (type.isEmpty ? "" : ".\(type)")
                        count += 1
                    }
                    music[file] = name
                }
                track.file = music[file]
            }
            return track
        }
        for index in second.musicGroups.indices {
            var group = second.musicGroups[index]
            group.tracks = group.tracks.map(track)
            if let draft = group.draft { group.draft?.tracks = draft.tracks.map(track) }
            second.musicGroups[index] = group
        }

        // The first film's look is used for the whole. The second keeps its own on its cards.
        let portrait = second.portrait ?? .init(), style = second.photoStyle ?? .init(), font = second.captionFont ?? .sans
        let otherPortrait = portrait != (project.portrait ?? .init()), otherStyle = style != (project.photoStyle ?? .init())
        let otherFont = font != (project.captionFont ?? .sans)
        for index in second.cards.indices {
            if otherPortrait, second.cards[index].color == nil, second.cards[index].portrait == nil { second.cards[index].portrait = portrait }
            if otherStyle, second.cards[index].photo?.style == nil { second.cards[index].photo?.style = style }
            if otherFont, second.cards[index].photo?.font == nil { second.cards[index].photo?.font = font }
            let place = second.cards[index].photo?.location.map(moved)
            second.cards[index].photo?.location = place
        }
        // The films meet in a hard cut.
        if let first = second.openingCard, let index = second.cards.firstIndex(where: { $0.id == first }) { second.cards[index].transition = nil }

        project.cards += second.cards
        project.chapters += second.chapters
        project.musicGroups += second.musicGroups
        project.arrangement += second.arrangement
    }

    private mutating func joinActivities() {
        let known = Set(project.activities.map(\.id))
        for var activity in second.activities where !project.activities.contains(where: { $0.covers(activity) }) {
            activity.location = activity.location.map(moved)
            if known.contains(activity.id) {
                let new = UUID()
                if activity.location == nil { bookmarks.append((activity.id, new)) }
                activity.id = new
            }
            project.activities.append(activity)
        }
        project.activities.sort { $0.start < $1.start }
    }

    private mutating func joinWishes(_ choice: Choice) {
        let theirs = second.brief, moments = (project.brief?.moments ?? []) + (theirs?.moments ?? []).filter { moment in
            !(project.brief?.moments ?? []).contains { $0.id == moment.id }
        }
        func answers(_ brief: Project.Brief?) -> Project.Brief {
            var brief = brief ?? .init()
            brief.moments = nil
            return brief
        }
        briefsDiffer = answers(project.brief) != answers(theirs) && !answers(theirs).isEmpty
        if choice == .second || answers(project.brief).isEmpty, let theirs { project.brief = theirs }
        if !moments.isEmpty {
            if project.brief == nil { project.brief = .init() }
            project.brief?.moments = moments
        }
    }
}

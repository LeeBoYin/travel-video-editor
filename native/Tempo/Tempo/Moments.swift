import CoreGraphics
import CoreMedia
import Foundation

/// Something the user remembers, as signs that can be checked in the recordings and in the picture.
struct Wish: Equatable {
    enum Sign: String, CaseIterable {
        case start, morning, glow, night, top, ridge, overlook, lodge, water, forest, people

        /// Words that point to it.
        var words: [String] {
            switch self {
            case .start: ["出發", "啟程", "開始走", "起點"]
            case .morning: ["清晨", "早晨", "早上", "日出", "天亮", "晨光"]
            case .glow: ["夕陽", "日落", "晚霞", "黃昏", "傍晚", "夕照", "照紅", "發紅", "染紅", "日出", "晨光"]
            case .night: ["夜", "星空", "星星", "天黑"]
            case .top: ["登頂", "山頂", "攻頂", "最高點", "頂峰"]
            case .ridge: ["稜線", "山脊", "稜"]
            case .overlook: ["俯瞰", "俯視", "往下看", "鳥瞰", "高原", "平原", "眺望"]
            case .lodge: ["山莊", "山屋", "小屋", "旅館", "民宿", "飯店"]
            case .water: ["海", "湖", "河", "溪", "瀑布", "池"]
            case .forest: ["森林", "樹林", "林道"]
            case .people: ["人", "朋友", "合照", "我們", "大家"]
            }
        }
    }

    var words: String
    var signs: Set<Sign>

    init(_ words: String, signs: Set<Sign>? = nil) {
        self.words = words
        self.signs = signs ?? Set(Sign.allCases.filter { $0.words.contains(where: words.contains) })
    }

    /// Two evenings of one sunset are the same moment, two views from a long ridge are not.
    fileprivate var gap: Double {
        if !signs.isDisjoint(with: [.ridge, .overlook]) { return 600 }
        return signs.contains(.start) ? 20 : 150
    }
}

/// What the built-in model says about one picture. No answer counts as no.
struct Sight: Equatable, Sendable {
    enum Kind: String, Sendable { case below = "俯瞰低處", far = "遠山與天空", ridge = "稜線步道", water = "水邊" }

    var redLight = false
    var lodge = false
    /// How much it looks down on a wide plain, from 0 to 1.
    var below = 0.0
    var kind: Kind?
}

/// A clip that may be the moment, with why.
struct Found: Identifiable, Equatable {
    let id: UUID
    let source: UUID
    var score: Double
    var reasons: [String]
    /// Similarity compares whole files. A moment belongs only to the part that matched.
    var wholeSource = false

    func matches(_ clip: Catalog.Clip) -> Bool {
        wholeSource ? source == clip.segment.source : id == clip.id
    }
}

/// Narrows the footage with the recordings and the time of day, then looks at the pictures that are left.
/// The weights held up on one day of 95 clips over five tops. They are a first choice, not a measurement.
struct MomentSearch {
    struct Shot {
        let id: UUID
        let source: UUID
        let time: Date?
        let context: ClipContext?
        /// What is written about it: titles, notes, tags and its chapter.
        let text: String
        var tags: [String] = []
    }

    struct Answer: Equatable {
        var found: [Found]
        /// Why nothing was found.
        var note: String?
    }

    private struct Day {
        let track: ActivityTrack
        let low: Double, high: Double
        /// Each top that was stood on, once.
        let tops: [(place: Project.Place, height: Double, from: Double, to: Double)]

        init(_ track: ActivityTrack) {
            self.track = track
            let points = track.points.filter { $0.altitude != nil && $0.place != nil }, heights = points.map { $0.altitude! }
            (low, high) = (heights.min() ?? 0, heights.max() ?? 0)
            var tops: [(place: Project.Place, height: Double, from: Double, to: Double)] = []
            for top in ChapterSuggestion.Outing.tops(points) + [points.max { $0.altitude! < $1.altitude! }].compactMap(\.self) {
                let place = top.place!
                guard top.altitude! > low + 100, !tops.contains(where: { $0.place.distance(to: place) < 150 }) else { continue }
                let near = points.filter { $0.place!.distance(to: place) < 90 }.map(\.time)
                // Passing over a bump is not a top.
                guard let first = near.first, let last = near.last(where: { $0 - first < 5400 }), last - first >= 240 else { continue }
                tops.append((place, top.altitude!, first, last))
            }
            self.tops = tops
        }
    }

    /// Pictures that are looked at, and those the model is asked about.
    static let most = 160, asked = 40, shown = 5

    let clock: TripClock
    private let days: [Day]
    private let shots: [Shot]

    init(_ shots: [Shot], clock: TripClock, tracks: [ActivityTrack]) {
        self.shots = shots
        self.clock = clock
        days = tracks.map(Day.init)
    }

    /// What this footage makes worth asking for.
    var ideas: [String] {
        let climbs = days.contains { !$0.tops.isEmpty && $0.high - $0.low > 250 }
        return ["清晨出發", "夕陽把山照紅"] + (climbs ? ["登頂看到大景", "走在稜線上", "從高處俯瞰"] : ["海邊或湖邊", "大家的合照"])
    }

    private func day(_ shot: Shot) -> Day? {
        guard let time = shot.time?.timeIntervalSince1970 else { return nil }
        return days.first { $0.track.start - 900 <= time && time <= $0.track.end + 900 }
    }

    // MARK: Recordings

    /// The top it was filmed on. Coming by much later does not count.
    private func top(under shot: Shot) -> (height: Double, from: Double)? {
        guard let place = shot.context?.place, let seconds = shot.time?.timeIntervalSince1970 else { return nil }
        return day(shot)?.tops.first { $0.place.distance(to: place) < 100 && $0.from - 60 <= seconds && seconds <= $0.to + 300 }.map { ($0.height, $0.from) }
    }

    /// Nil when time and place rule it out.
    private func clue(_ sign: Wish.Sign, _ shot: Shot, firstByDay: [Date: Date]) -> (score: Double, reason: String?)? {
        let place = shot.context?.place, day = day(shot), seconds = shot.time?.timeIntervalSince1970
        func sun(_ later: Double = 0) -> Double? {
            guard let time = shot.time, let place else { return nil }
            return TripClock.sunHeight(at: time.addingTimeInterval(later), place)
        }
        var hour: Int? { shot.time.flatMap { Int(clock.clock($0).prefix(2)) } }
        switch sign {
        case .start:
            guard let seconds else { return nil }
            if let day {
                let late = seconds - day.track.start
                guard (-900...900).contains(late), let first = day.track.points.first(where: { $0.place != nil })?.place,
                      place.map({ $0.distance(to: first) < 300 }) ?? true else { return nil }
                return (1 - abs(late) / 900, late < 60 ? "活動開始前後" : "活動開始後 \(Int(late / 60)) 分鐘")
            }
            guard let time = shot.time, let first = firstByDay[clock.dayStart(time)] else { return nil }
            let late = seconds - first.timeIntervalSince1970
            return late < 1800 ? (1 - late / 1800, "當天最早的影片") : nil
        case .morning:
            if let height = sun(), let next = sun(600) { return next > height && (-8...25).contains(height) ? (0.3, "早晨") : nil }
            return hour.map { (4..<9).contains($0) } == true ? (0.3, "早晨") : nil
        case .glow:
            if let height = sun(), let next = sun(600) {
                guard (-6...16).contains(height) else { return nil }
                guard next < height else { return (0, "日出後不久") }
                guard let left = (-60...180).first(where: { TripClock.sunHeight(at: shot.time!.addingTimeInterval(Double($0) * 60), place!) < -0.8 }) else { return (0, nil) }
                return (0, left > 0 ? "日落前 \(left) 分鐘" : "日落前後")
            }
            return hour.map { (16..<20).contains($0) || (4..<7).contains($0) } == true ? (0, "傍晚或清晨") : nil
        case .night:
            if let height = sun() { return height < -6 ? (1, "天黑後") : nil }
            return hour.map { $0 >= 19 || $0 < 4 } == true ? (1, "晚上") : nil
        case .top:
            guard let top = top(under: shot) else { return nil }
            return (0.5, "在 \(Int(top.height.rounded()))m 的山頂")
        case .ridge:
            guard let height = shot.context?.altitude else { return days.isEmpty ? (0, nil) : nil }
            guard let day, let place else { return days.isEmpty ? (0, nil) : nil }
            guard height > day.low + (day.high - day.low) * 0.6, !day.tops.contains(where: { $0.place.distance(to: place) < 60 }) else { return nil }
            let moving = (shot.context?.speed ?? 0) > 0.28
            return (moving ? 0.3 : 0, "海拔 \(Int(height))m\(moving ? "，正在走" : "")")
        case .overlook:
            guard let height = shot.context?.altitude else { return days.isEmpty ? (0, nil) : nil }
            guard let day else { return days.isEmpty ? (0, nil) : nil }
            guard height - day.low > 170 else { return nil }
            return (0, "比當天最低處高 \(Int(height - day.low)) 公尺")
        case .water: return (shot.tags.contains("水") ? 1 : 0, shot.tags.contains("水") ? "有水" : nil)
        case .forest: return (shot.tags.contains("森林") ? 1 : 0, shot.tags.contains("森林") ? "有森林" : nil)
        case .people: return (shot.tags.contains(Looking.person) ? 0.5 : 0, shot.tags.contains(Looking.person) ? "有人" : nil)
        case .lodge: return (0, nil)
        }
    }

    // MARK: Pictures

    private func sight(_ sign: Wish.Sign, _ view: Looking.View, _ seen: Sight?) -> (score: Double, reason: String?) {
        let far = view.hills + view.sky, crowded = view.person > 0.6
        switch sign {
        case .glow:
            return ((view.warm * (view.hills > 0.3 ? 1 : 0.2) + (seen?.redLight == true ? 0.15 : 0)) * 3, view.warm >= 0.05 ? "畫面偏紅" : nil)
        case .top: return (far + (seen?.kind == .far || seen?.kind == .below ? 0.5 : 0) - (crowded ? 1 : 0), far > 1 ? "看得到遠山和天空" : nil)
        case .ridge:
            let walker = view.person > 0 && view.person < 0.45
            return (far / 2 + (seen?.kind == .ridge ? 1.5 : 0) + (walker ? 0.5 : 0), seen?.kind == .ridge ? "看起來在稜線上" : walker ? "有人走在景裡" : nil)
        case .overlook:
            return ((view.hills + min(view.water, 0.5)) / 2 + (seen?.kind == .below ? 1 : 0) + (seen?.below ?? 0) * 1.5 - (crowded ? 1 : 0), seen?.kind == .below ? "看起來是往下看的遠景" : nil)
        case .lodge: return (seen?.lodge == true ? 2 : 0, seen?.lodge == true ? "看得到房子" : nil)
        case .people: return (view.person > 0 ? 0.5 : 0, nil)
        case .water: return (view.water + (seen?.kind == .water ? 0.5 : 0), nil)
        case .start: return (view.person > 0 ? 0.5 : 0, nil)
        case .morning, .night, .forest: return (0, nil)
        }
    }

    /// Two letters at a time, which works without spaces between words.
    private func likeness(_ words: String, _ text: String) -> Double {
        let letters = Array(words.filter { !$0.isWhitespace && !$0.isPunctuation })
        guard letters.count > 1 else { return letters.first.map { text.contains($0) } == true ? 1 : 0 }
        let pairs = zip(letters, letters.dropFirst()).map { String([$0, $1]) }
        return Double(pairs.count { text.contains($0) }) / Double(pairs.count)
    }

    // MARK: Search

    /// `look` measures a picture and `ask` puts it to the model. Either may fail for a clip, which then ranks by the rest.
    /// `draft` gets a first answer before the model has been asked.
    func find(_ wish: Wish, look: @escaping @Sendable (UUID) async -> Looking.View?, ask: (@Sendable (UUID) async -> Sight?)?,
              draft: ([Found]) -> Void = { _ in }, progress: (Int, Int) -> Void = { _, _ in }) async -> Answer {
        struct Candidate {
            let shot: Shot
            var base: Double
            var reasons: [String]
            var score = 0.0
        }
        let signs = Wish.Sign.allCases.filter(wish.signs.contains)
        // Use the trip's 04:00 day boundary. A single pass also works for unsorted imports.
        var firstByDay: [Date: Date] = [:]
        if days.isEmpty, signs.contains(.start) {
            for time in shots.lazy.compactMap(\.time) {
                let day = clock.dayStart(time)
                firstByDay[day] = min(firstByDay[day] ?? time, time)
            }
        }
        var left = shots.compactMap { shot -> Candidate? in
            let written = likeness(wish.words, shot.text)
            var candidate = Candidate(shot: shot, base: written, reasons: written >= 0.5 ? ["標題或註記相符"] : [])
            for sign in signs {
                guard let clue = clue(sign, shot, firstByDay: firstByDay) else { return nil }
                candidate.base += clue.score
                if let reason = clue.reason { candidate.reasons.append(reason) }
            }
            return signs.isEmpty && written < 0.3 ? nil : candidate
        }
        guard !left.isEmpty else { return .init(found: [], note: Self.absent(signs)) }
        if left.count > Self.most {
            // Keep the likely ones, and spread the rest over the day.
            let sorted = left.sorted { $0.base > $1.base }, step = Double(left.count) / Double(Self.most)
            left = sorted[0].base > sorted[Self.most].base ? Array(sorted.prefix(Self.most)) : (0..<Self.most).map { left[Int(Double($0) * step)] }
        }

        var views: [UUID: Looking.View] = [:], seen: [UUID: Sight] = [:]
        await withTaskGroup(of: (UUID, Looking.View?).self) { group in
            var next = left.map(\.shot.id).makeIterator(), done = 0
            func start() { if !Task.isCancelled, let id = next.next() { group.addTask { (id, await look(id)) } } }
            for _ in 0..<4 { start() }
            for await (id, view) in group {
                views[id] = view
                done += 1
                progress(done, left.count)
                start()
            }
        }
        func rank() -> [Candidate] {
            left.map { candidate in
                var candidate = candidate
                candidate.score = candidate.base
                guard let view = views[candidate.shot.id] else { return candidate }
                for sign in signs {
                    let sight = sight(sign, view, seen[candidate.shot.id])
                    candidate.score += sight.score
                    if let reason = sight.reason { candidate.reasons.append(reason) }
                }
                return candidate
            }
            // The light is what makes it the moment. Being there at the right hour is not enough.
            .filter { !signs.contains(.glow) || (views[$0.shot.id]?.warm ?? 0) >= 0.05 }
            .sorted { $0.score > $1.score }
        }
        func best(_ ranked: [Candidate]) -> [Found] {
            var chosen: [Candidate] = [], tops: Set<Double> = []
            for candidate in ranked where chosen.count < Self.shown {
                guard !chosen.contains(where: { $0.shot.source == candidate.shot.source }) else { continue }
                if let time = candidate.shot.time, chosen.contains(where: { $0.shot.time.map { abs($0.timeIntervalSince(time)) < wish.gap } ?? false }) { continue }
                // One view of each top.
                if signs.contains(.top), let top = top(under: candidate.shot), !tops.insert(top.from).inserted { continue }
                chosen.append(candidate)
            }
            return chosen.map { .init(id: $0.shot.id, source: $0.shot.source, score: $0.score, reasons: $0.reasons) }
        }

        var ranked = rank()
        guard !ranked.isEmpty else { return .init(found: [], note: "日出日落前後有 \(left.count) 支影片，但畫面都不夠紅，可能沒拍到。") }
        let pictured = !signs.allSatisfy { [.start, .morning, .night, .water, .forest, .people].contains($0) }
        if let ask, pictured, !Task.isCancelled {
            draft(best(ranked))
            // Neighbours mostly show the same view, so the first round goes to different times.
            var asked: [Candidate] = [], others: [Candidate] = []
            for candidate in ranked {
                if let time = candidate.shot.time, asked.contains(where: { $0.shot.time.map { abs($0.timeIntervalSince(time)) < wish.gap / 4 } ?? false }) {
                    others.append(candidate)
                } else {
                    asked.append(candidate)
                }
            }
            asked = Array((asked + others).prefix(Self.asked))
            for (index, candidate) in asked.enumerated() {
                guard !Task.isCancelled else { break }
                seen[candidate.shot.id] = await ask(candidate.shot.id)
                progress(index + 1, asked.count)
            }
            ranked = rank()
        }
        return .init(found: best(ranked), note: nil)
    }

    private static func absent(_ signs: [Wish.Sign]) -> String {
        if signs.contains(.glow) { return "日出日落前後沒有影片，可能沒拍到。" }
        if signs.contains(.top) { return "沒有在山頂停留時拍的影片。沒有活動記錄時無法判斷山頂。" }
        if signs.contains(.start) { return "出發前後沒有影片，可能沒拍到。" }
        if signs.contains(.night) { return "天黑後沒有影片，可能沒拍到。" }
        return signs.isEmpty ? "標題、註記和標籤裡沒有相近的字。換個說法，或加上時間和地方，例如清晨、山頂。" : "沒有符合的影片，可能沒拍到。"
    }
}

/// Measures and asks about pictures, and remembers the answers while the project is open.
actor Sights {
    typealias Picture = @Sendable (UUID, CGFloat) async throws -> CGImage
    // A split keeps the original ID on the first part, but changes its sample frame.
    private var views: [UUID: (CMTimeRange, Looking.View)] = [:]
    private var sights: [UUID: (CMTimeRange, Sight)] = [:]

    func view(_ id: UUID, range: CMTimeRange, _ picture: Picture) async -> Looking.View? {
        if let (cached, view) = views[id], cached == range { return view }
        guard let image = try? await picture(id, 640) else { return nil }
        let view = await Task.detached(priority: .userInitiated) { Looking.view(image) }.value
        views[id] = (range, view)
        return view
    }

    func sight(_ id: UUID, range: CMTimeRange, _ picture: Picture) async -> Sight? {
        if let (cached, sight) = sights[id], cached == range { return sight }
        guard let image = try? await picture(id, 512), let sight = try? await LocalModel.check(image) else { return nil }
        sights[id] = (range, sight)
        return sight
    }
}

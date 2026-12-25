import CoreMedia
import Foundation

/// When and where a part of the footage was filmed, in words people remember.
struct ClipContext: Equatable {
    var time: Date
    var day: Int
    var clock: String
    var date: String
    var sport: String?
    /// Metres since the start of the activity.
    var distance: Double?
    var altitude: Double?
    var place: Project.Place?
    var speed: Double?
    var heartRate: Double?
    var golden = false

    /// Such as Day 2 · 16:42 · 騎行第 58km · 海拔 420m · 黃金時刻.
    var name: String {
        var parts = ["Day \(day)", clock]
        if let distance { parts.append("\(Self.verb(sport))第 \(Self.kilometres(distance))km") }
        if let altitude { parts.append("海拔 \(Int(altitude.rounded()))m") }
        if golden { parts.append("黃金時刻") }
        return parts.joined(separator: " · ")
    }

    static func verb(_ sport: String?) -> String {
        switch sport {
        case "cycling": "騎行"
        case "hiking", "climbing": "健行"
        case "running": "跑步"
        case "skiing": "滑雪"
        default: "步行"
        }
    }

    static func kilometres(_ metres: Double) -> String {
        metres < 10_000 ? String(format: "%.1f", metres / 1000) : "\(Int((metres / 1000).rounded()))"
    }
}

/// Times of the trip in its own time zone, with the recordings that cover them.
struct TripClock {
    let zone: TimeZone
    private let calendar: Calendar
    private let first: Date?
    private let rides: [(sport: String?, track: ActivityTrack)]

    /// The night belongs to the day before.
    private static let dawn: TimeInterval = 4 * 3600

    init(_ project: Project, tracks: [UUID: ActivityTrack]) {
        zone = TimeZone(secondsFromGMT: project.zoneOffset) ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        self.calendar = calendar
        rides = project.activities.filter { $0.ignored != true }.compactMap { activity in
            tracks[activity.id].map { (activity.sport, $0) }
        }
        first = project.sources.compactMap(\.time).min().map { calendar.startOfDay(for: $0.addingTimeInterval(-Self.dawn)) }
    }

    func dayStart(_ time: Date) -> Date { calendar.startOfDay(for: time.addingTimeInterval(-Self.dawn)) }

    func day(_ time: Date) -> Int {
        guard let first else { return 1 }
        return (calendar.dateComponents([.day], from: first, to: dayStart(time)).day ?? 0) + 1
    }

    private func format(_ time: Date, _ text: String) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: time)
        return text.replacing("Y", with: String(format: "%04d", parts.year ?? 0))
            .replacing("M", with: String(format: "%02d", parts.month ?? 0)).replacing("D", with: String(format: "%02d", parts.day ?? 0))
            .replacing("h", with: String(format: "%02d", parts.hour ?? 0)).replacing("m", with: String(format: "%02d", parts.minute ?? 0))
    }

    func clock(_ time: Date) -> String { format(time, "h:m") }
    func date(_ time: Date) -> String { format(time, "Y.M.D") }
    func shortDate(_ time: Date) -> String {
        let parts = calendar.dateComponents([.month, .day], from: time)
        return "\(parts.month ?? 0)/\(parts.day ?? 0)"
    }

    /// Part of the day, for chapters without anything better to go by.
    func partOfDay(_ time: Date) -> String {
        switch calendar.component(.hour, from: time) {
        case 4..<7: "清晨"
        case 7..<11: "上午"
        case 11..<13: "中午"
        case 13..<17: "下午"
        case 17..<19: "傍晚"
        default: "夜晚"
        }
    }

    func ride(at time: Date) -> (sport: String?, track: ActivityTrack)? {
        let seconds = time.timeIntervalSince1970
        return rides.first { $0.track.start <= seconds && seconds <= $0.track.end }
    }

    func context(at time: Date, place: Project.Place? = nil) -> ClipContext {
        var context = ClipContext(time: time, day: day(time), clock: clock(time), date: date(time))
        context.place = place
        context.altitude = place?.altitude
        if let ride = ride(at: time), let point = ride.track.point(at: time.timeIntervalSince1970) {
            context.sport = ride.sport ?? ride.track.sport
            context.distance = point.distance
            context.altitude = point.altitude ?? context.altitude
            context.place = point.place ?? place
            context.speed = point.speed
            context.heartRate = point.heartRate
        }
        if let place = context.place {
            context.golden = (-4...6).contains(Self.sunHeight(at: time, place))
        }
        return context
    }

    /// Degrees above the horizon, good to about half a degree.
    static func sunHeight(at time: Date, _ place: Project.Place) -> Double {
        let days = time.timeIntervalSince1970 / 86_400 + 2_440_587.5 - 2_451_545, rad = Double.pi / 180
        let anomaly = (357.529 + 0.98560028 * days) * rad
        let longitude = (280.459 + 0.98564736 * days + 1.915 * sin(anomaly) + 0.020 * sin(2 * anomaly)) * rad
        let tilt = 23.439 * rad
        let declination = asin(sin(tilt) * sin(longitude)), ascension = atan2(cos(tilt) * sin(longitude), cos(longitude))
        let sidereal = (280.46061837 + 360.98564736629 * days + place.longitude) * rad
        let latitude = place.latitude * rad
        return asin(sin(latitude) * sin(declination) + cos(latitude) * cos(declination) * cos(sidereal - ascension)) / rad
    }
}

extension Project {
    /// Seconds from GMT. The user's choice, then what most of the footage says, then the recordings, then this Mac.
    var zoneOffset: Int {
        if let zone { return zone }
        let counts = Dictionary(sources.compactMap { source in source.info?.zone.map { ($0, 1) } }, uniquingKeysWith: +)
        if let most = counts.max(by: { ($0.value, $0.key) < ($1.value, $1.key) }) { return most.key }
        if let zone = activities.compactMap(\.zone).first { return zone }
        return TimeZone.current.secondsFromGMT(for: sources.compactMap(\.time).min() ?? .now)
    }

    /// Cameras that wrote local time as GMT are moved to where the clock really was. The user can change it.
    mutating func settleClocks() {
        let zone = zoneOffset
        for index in sources.indices where sources[index].info?.localClock == true && sources[index].shift == nil {
            sources[index].shift = -zone
        }
    }

    /// Videos of one camera in one folder, which share a clock.
    struct Camera: Hashable {
        let folder: UUID
        let model: String?
    }

    func camera(of source: Source) -> Camera { Camera(folder: source.location.folder, model: source.info?.camera) }

    mutating func shift(_ camera: Camera, by seconds: Int?) {
        for index in sources.indices where self.camera(of: sources[index]) == camera {
            sources[index].shift = seconds == 0 ? nil : seconds
            // Zero is an answer too: the clock was right after all.
            if seconds == 0, sources[index].info?.localClock == true { sources[index].shift = 0 }
        }
    }
}

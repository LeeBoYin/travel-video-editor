import CoreLocation
import Foundation

/// What a watch or bike computer recorded. Read from the file on this Mac, never saved or sent anywhere.
struct ActivityTrack: Equatable {
    struct Point: Equatable {
        /// Seconds since 1970.
        var time: Double
        var latitude: Double?
        var longitude: Double?
        var altitude: Double?
        /// Metres since the start.
        var distance: Double?
        /// Metres per second.
        var speed: Double?
        var heartRate: Double?

        var place: Project.Place? {
            guard let latitude, let longitude else { return nil }
            return .init(latitude: latitude, longitude: longitude, altitude: altitude)
        }
    }

    var sport: String?
    /// Seconds from GMT, when the file says so.
    var zone: Int?
    private(set) var points: [Point]

    init?(sport: String? = nil, zone: Int? = nil, points: [Point]) {
        var points = points.filter { $0.time.isFinite }.sorted { $0.time < $1.time }
        guard points.count > 1 else { return nil }
        // GPX has no distance, so it is added up from the positions.
        if !points.contains(where: { $0.distance != nil }) {
            var total = 0.0, last: Project.Place?
            for index in points.indices {
                guard let place = points[index].place else { continue }
                if let last { total += place.distance(to: last) }
                points[index].distance = total
                last = place
            }
        }
        self.sport = sport
        self.zone = zone
        self.points = points
    }

    var start: Double { points[0].time }
    var end: Double { points[points.count - 1].time }

    /// Nil outside the recording. Short gaps are bridged, a long pause keeps the last values.
    func point(at time: Double) -> Point? {
        guard time >= start, time <= end else { return nil }
        var low = 0, high = points.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if points[middle].time <= time { low = middle } else { high = middle }
        }
        let a = points[low], b = points[high], span = b.time - a.time
        guard span > 0, span < 600 else { return time - a.time < b.time - time ? a : b }
        let part = (time - a.time) / span
        func mix(_ key: KeyPath<Point, Double?>) -> Double? {
            guard let x = a[keyPath: key] else { return b[keyPath: key] }
            return b[keyPath: key].map { x + ($0 - x) * part } ?? x
        }
        return Point(time: time, latitude: mix(\.latitude), longitude: mix(\.longitude), altitude: mix(\.altitude),
                     distance: mix(\.distance), speed: mix(\.speed), heartRate: mix(\.heartRate))
    }
}

extension Project.Place {
    /// Metres.
    func distance(to other: Self) -> Double {
        CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude))
    }
}

enum ActivityFile {
    static let types: Set = ["fit", "gpx", "tcx"]

    enum Failure: LocalizedError {
        case unreadable
        var errorDescription: String? { "讀不到活動內容，檔案可能不完整，或沒有時間資料。" }
    }

    static func read(_ url: URL) throws -> ActivityTrack {
        let data = try Data(contentsOf: url)
        let track: ActivityTrack?
        if url.pathExtension.lowercased() == "fit" {
            var reader = FITReader(data)
            track = reader.read()
        } else { track = TrackXML().read(data) }
        guard let track else { throw Failure.unreadable }
        return track
    }
}

/// Reads the few FIT messages Tempo needs. Damaged files end the reading, never crash it.
private struct FITReader {
    private struct Field { let number: UInt8, size: Int, type: UInt8 }
    private struct Definition { let big: Bool, message: UInt16, fields: [Field], extra: Int }

    private let data: [UInt8]
    private var place = 0
    /// FIT counts seconds from 1989-12-31.
    private static let epoch = 631_065_600.0
    private static let sports: [Int: String] = [1: "running", 2: "cycling", 11: "walking", 13: "skiing", 16: "climbing", 17: "hiking"]

    init(_ data: Data) { self.data = Array(data) }

    private mutating func byte() -> UInt8? {
        guard place < data.count else { return nil }
        defer { place += 1 }
        return data[place]
    }

    private func number(_ at: Int, _ size: Int, big: Bool) -> UInt64? {
        guard at >= 0, size > 0, size <= 8, at + size <= data.count else { return nil }
        let bytes = data[at..<at + size]
        return (big ? Array(bytes) : bytes.reversed()).reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func read() -> ActivityTrack? {
        var points: [ActivityTrack.Point] = [], sport: String?, zone: Int?
        // Devices may put several recordings one after another in a file.
        while let header = data.indices.contains(place) ? Int(data[place]) : nil, header >= 12,
              let length = number(place + 4, 4, big: false), place + header <= data.count {
            let end = min(data.count, place + header + Int(min(length, UInt64(data.count))))
            place += header
            var known: [UInt8: Definition] = [:], clock: UInt32 = 0
            while place < end, let head = byte() {
                var kind = head & 15, stamp: UInt32?
                if head & 0x80 != 0 {
                    kind = head >> 5 & 3
                    let offset = UInt32(head & 31)
                    clock = (clock & ~31) &+ offset &+ (offset < clock & 31 ? 32 : 0)
                    stamp = clock
                } else if head & 0x40 != 0 {
                    guard byte() != nil, let order = byte(), let message = number(place, 2, big: order == 1) else { break }
                    place += 2
                    guard let count = byte(), place + Int(count) * 3 <= data.count else { break }
                    var fields: [Field] = []
                    for _ in 0..<count {
                        fields.append(Field(number: data[place], size: Int(data[place + 1]), type: data[place + 2]))
                        place += 3
                    }
                    var extra = 0
                    if head & 0x20 != 0 {
                        guard let count = byte(), place + Int(count) * 3 <= data.count else { break }
                        for _ in 0..<count {
                            extra += Int(data[place + 1])
                            place += 3
                        }
                    }
                    known[kind] = Definition(big: order == 1, message: UInt16(message), fields: fields, extra: extra)
                    continue
                }
                guard let shape = known[kind] else { break }
                var values: [UInt8: Double] = [:]
                for field in shape.fields {
                    if let value = value(of: field, big: shape.big) { values[field.number] = value }
                    if field.number == 253, let raw = number(place, field.size, big: shape.big) { clock = UInt32(truncatingIfNeeded: raw) }
                    place += field.size
                }
                place += shape.extra
                let time = values[253] ?? stamp.map(Double.init)
                switch shape.message {
                case 20:
                    guard let time else { continue }
                    let turn = 180 / 2_147_483_648.0
                    points.append(.init(time: time + Self.epoch, latitude: values[0].map { $0 * turn }, longitude: values[1].map { $0 * turn },
                                        altitude: (values[78] ?? values[2]).map { $0 / 5 - 500 }, distance: values[5].map { $0 / 100 },
                                        speed: (values[73] ?? values[6]).map { $0 / 1000 }, heartRate: values[3]))
                case 18: if let code = values[5] { sport = Self.sports[Int(code)] ?? sport }
                case 34:
                    if let time, let local = values[5] {
                        let away = Int(((local - time) / 900).rounded()) * 900
                        if abs(away) <= 14 * 3600 { zone = away }
                    }
                default: break
                }
            }
            place = end + 2
        }
        return ActivityTrack(sport: sport, zone: zone, points: points)
    }

    private func value(of field: Field, big: Bool) -> Double? {
        let sizes: [UInt8: (Int, Bool)] = [0: (1, false), 1: (1, true), 2: (1, false), 0x83: (2, true), 0x84: (2, false),
                                           0x85: (4, true), 0x86: (4, false), 0x8b: (2, false), 0x8c: (4, false), 0x0a: (1, false)]
        guard let (size, signed) = sizes[field.type], field.size == size, let raw = number(place, size, big: big) else { return nil }
        let all = UInt64.max >> (64 - size * 8)
        // The largest value of a type means there is none.
        guard raw != (signed ? all >> 1 : all) else { return nil }
        if signed, raw > all >> 1 { return Double(Int64(raw) - Int64(all) - 1) }
        return Double(raw)
    }
}

/// GPX and TCX differ in names, not in structure.
private final class TrackXML: NSObject, XMLParserDelegate {
    private var points: [ActivityTrack.Point] = []
    private var current: ActivityTrack.Point?
    private var text = ""
    private var sport: String?
    private var inHeartRate = false

    func read(_ data: Data) -> ActivityTrack? {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = self
        parser.parse()
        return ActivityTrack(sport: sport, points: points)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        text = ""
        switch name {
        case "trkpt": current = .init(time: .nan, latitude: attributes["lat"].flatMap(Double.init), longitude: attributes["lon"].flatMap(Double.init))
        case "Trackpoint": current = .init(time: .nan)
        case "Activity": sport = Self.sport(attributes["Sport"]) ?? sport
        case "HeartRateBpm": inHeartRate = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { text = "" }
        if name == "type", current == nil { sport = Self.sport(value) ?? sport }
        guard current != nil else { return }
        switch name {
        case "time", "Time":
            let date = (try? Date(value, strategy: .iso8601)) ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            if let date { current?.time = date.timeIntervalSince1970 }
        case "ele", "AltitudeMeters": current?.altitude = Double(value)
        case "LatitudeDegrees": current?.latitude = Double(value)
        case "LongitudeDegrees": current?.longitude = Double(value)
        case "DistanceMeters": current?.distance = Double(value)
        case "speed", "Speed": current?.speed = Double(value)
        case "hr": current?.heartRate = Double(value)
        case "Value" where inHeartRate: current?.heartRate = Double(value)
        case "HeartRateBpm": inHeartRate = false
        case "trkpt", "Trackpoint":
            if let point = current, point.time.isFinite { points.append(point) }
            current = nil
        default: break
        }
    }

    private static func sport(_ name: String?) -> String? {
        guard let name = name?.lowercased() else { return nil }
        for (key, sport) in [("cycl", "cycling"), ("bik", "cycling"), ("hik", "hiking"), ("run", "running"), ("walk", "walking"),
                             ("climb", "climbing"), ("ski", "skiing")] where name.contains(key) { return sport }
        return nil
    }
}

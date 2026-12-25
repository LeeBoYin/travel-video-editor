import XCTest
@testable import Tempo

final class MomentTests: XCTestCase {
    /// Noon on the equator at the date line's far side, so the sun is easy to place.
    private let noon = 1_790_000_000.0

    private func shot(_ time: Double, _ height: Double, _ north: Double, speed: Double = 0, text: String = "", tags: [String] = []) -> MomentSearch.Shot {
        let id = UUID(), date = Date(timeIntervalSince1970: time)
        var context = ClipContext(time: date, day: 1, clock: "", date: "")
        context.altitude = height
        context.speed = speed
        context.place = .init(latitude: north, longitude: 0, altitude: height)
        return .init(id: id, source: id, time: date, context: context, text: text, tags: tags)
    }

    /// Up for an hour, twenty minutes on the first top, along to a second one, twenty minutes there, and down.
    private var track: ActivityTrack {
        var points: [ActivityTrack.Point] = []
        for minute in 0...240 {
            let (height, north): (Double, Double) = switch minute {
            case ..<60: (1000 + Double(minute) * 15, Double(minute) * 0.0005)
            case ..<80: (1900, 0.03)
            case ..<110: (1900 - Double(minute - 80) * 5, 0.03 + Double(minute - 80) * 0.0005)
            case ..<140: (1750 + Double(minute - 110) * 5, 0.045 + Double(minute - 110) * 0.0005)
            case ..<160: (1900, 0.06)
            default: (1900 - Double(minute - 160) * 11, 0.06 + Double(minute - 160) * 0.0005)
            }
            points.append(.init(time: noon + Double(minute) * 60, latitude: north, longitude: 0, altitude: height))
        }
        return ActivityTrack(sport: "hiking", points: points)!
    }

    private func search(_ shots: [MomentSearch.Shot]) -> MomentSearch {
        MomentSearch(shots, clock: TripClock(Project(), tracks: [:]), tracks: [track])
    }

    func testWordsPointToWhatCanBeChecked() {
        XCTAssertEqual(Wish("夕陽把山照紅").signs, [.glow])
        XCTAssertEqual(Wish("登頂看到大景").signs, [.top])
        XCTAssertEqual(Wish("走在遼闊的稜線上").signs, [.ridge])
        XCTAssertEqual(Wish("俯瞰整個高原平原").signs, [.overlook])
        XCTAssertEqual(Wish("清晨從山莊出發").signs, [.start, .morning, .lodge])
        XCTAssertEqual(Wish("抽筋").signs, [])
    }

    func testEachTopIsFoundOnce() async {
        let below = shot(noon + 1800, 1450, 0.015), first = shot(noon + 65 * 60, 1900, 0.03), again = shot(noon + 75 * 60, 1900, 0.03)
        let between = shot(noon + 110 * 60, 1750, 0.045), second = shot(noon + 150 * 60, 1900, 0.06)
        let views = [first.id: Looking.View(hills: 0.4, sky: 0.4), again.id: Looking.View(hills: 0.9, sky: 0.9)]
        let answer = await search([below, first, again, between, second]).find(Wish("登頂"), look: { views[$0] ?? .init() }, ask: nil)
        XCTAssertEqual(answer.found.map(\.id), [again.id, second.id])
    }

    func testRidgeIsHighAndAwayFromTheTopsAndTheModelOnlyReorders() async {
        let low = shot(noon + 600, 1150, 0.005), top = shot(noon + 65 * 60, 1900, 0.03)
        let one = shot(noon + 95 * 60, 1825, 0.0375, speed: 1), two = shot(noon + 125 * 60, 1825, 0.0525, speed: 1)
        let search = search([low, top, one, two])
        let plain = await search.find(Wish("稜線"), look: { _ in .init(hills: 0.5, sky: 0.5) }, ask: nil)
        XCTAssertEqual(Set(plain.found.map(\.id)), [one.id, two.id])
        let asked = await search.find(Wish("稜線"), look: { _ in .init(hills: 0.5, sky: 0.5) }, ask: { $0 == low.id || $0 == two.id ? Sight(kind: .ridge) : Sight() })
        XCTAssertEqual(asked.found.map(\.id), [two.id, one.id])
    }

    func testSunsetNeedsTheHourAndTheLight() async {
        // Sunset on the equator comes six hours after noon there, whatever noon is in GMT.
        let place = Project.Place(latitude: 0, longitude: 0)
        let day = stride(from: noon, to: noon + 86_400, by: 60)
        let dusk = day.first { TripClock.sunHeight(at: Date(timeIntervalSince1970: $0), place) > 0 && TripClock.sunHeight(at: Date(timeIntervalSince1970: $0 + 60), place) <= 0 }!
        let early = shot(dusk - 5 * 3600, 0, 0), grey = shot(dusk - 1200, 0, 0), red = shot(dusk - 600, 0, 0)
        let warm = Looking.View(hills: 0.8, warm: 0.4), dull = Looking.View(hills: 0.8, warm: 0.01)
        let search = search([early, grey, red])
        let answer = await search.find(Wish("夕陽"), look: { $0 == grey.id ? dull : warm }, ask: nil)
        XCTAssertEqual(answer.found.map(\.id), [red.id])
        XCTAssertTrue(answer.found[0].reasons.contains("畫面偏紅"))
        let none = await search.find(Wish("夕陽"), look: { _ in dull }, ask: nil)
        XCTAssertTrue(none.found.isEmpty)
        XCTAssertNotNil(none.note)
    }

    func testOtherWordsAreLookedForInWhatIsWritten() async {
        let noted = shot(noon, 0, 0, text: "逆風快抽筋 轉彎看見海"), other = shot(noon + 900, 0, 0, text: "午餐")
        let answer = await search([noted, other]).find(Wish("快抽筋的時候"), look: { _ in nil }, ask: nil)
        XCTAssertEqual(answer.found.map(\.id), [noted.id])
        let none = await search([other]).find(Wish("抽筋"), look: { _ in nil }, ask: nil)
        XCTAssertTrue(none.found.isEmpty)
        XCTAssertNotNil(none.note)
    }
}

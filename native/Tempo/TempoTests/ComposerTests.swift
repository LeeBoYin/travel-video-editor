import XCTest
@testable import Tempo

/// Answers instead of ElevenLabs. No test reaches the network.
private final class FakeService: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var reply = Data()
    nonisolated(unsafe) static var requests: [URLRequest] = []

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeService.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.requests.append(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.reply)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class ComposerTests: XCTestCase {
    private var root: URL!
    private let key = KeychainKey(service: "Tempo.Tests.\(UUID().uuidString)")

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        FakeService.status = 200
        FakeService.reply = Data(count: 2000)
        FakeService.requests = []
    }

    override func tearDown() async throws {
        key.remove()
        try? FileManager.default.removeItem(at: root)
    }

    private func plan(_ seconds: [Double], tempo: Double? = 120, mood: String? = nil) -> ScorePlan {
        var start = 0
        return ScorePlan(sections: seconds.enumerated().map { index, length in
            let end = start + Int(length * 1000)
            defer { start = end }
            return .init(id: UUID(), name: "第 \(index) 章", range: start..<end, energy: .calm, mood: mood, motion: "cycling", light: "morning", originalOnly: false)
        }, tempo: tempo)
    }

    func testAnOrderKeepsTheLengthAndStaysInsideTheServicesLimits() throws {
        for seconds in [[4.0], [1, 20, 2, 30], [250, 10], [121], Array(repeating: 5, count: 40), [599]] {
            let plan = plan(seconds), order = try XCTUnwrap(plan.order(style: "warm piano", .init()), "\(seconds)")
            let chunks = order.composition_plan.chunks
            XCTAssertEqual(order.length, plan.length)
            XCTAssertLessThanOrEqual(chunks.count, 30)
            XCTAssertTrue(chunks.allSatisfy { (3000...120_000).contains($0.duration_ms) }, "\(chunks.map(\.duration_ms))")
            XCTAssertTrue(chunks[0].positive_styles.contains("warm piano"))
        }
        XCTAssertNil(plan([2]).order(style: "", .init()))
        XCTAssertNil(plan([400, 201]).order(style: "", .init()))
    }

    func testOnlyWhatWasTickedIsSent() throws {
        let plan = plan([30, 30], mood: "霧散了")
        let bare = try XCTUnwrap(plan.order(style: "piano", .init())).outline
        for word in ["第 0 章", "霧散了", "cycling", "morning"] { XCTAssertFalse(bare.contains(word), word) }
        let full = try XCTUnwrap(plan.order(style: "piano", .init(names: true, moods: true, motion: true, light: true)))
        for word in ["第 0 章", "霧散了", "cycling", "morning"] { XCTAssertTrue(full.outline.contains(word), word) }
        // What is shown is what is sent.
        let body = try XCTUnwrap(try Composer.request(full, key: "k").httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(Set(body.keys), ["composition_plan", "model_id"])
        XCTAssertEqual(body["model_id"] as? String, "music_v2_5")
        for chunk in full.composition_plan.chunks {
            for style in chunk.positive_styles + chunk.negative_styles + [chunk.text] { XCTAssertTrue(full.outline.contains(style)) }
        }
    }

    func testADraftIsWholeBarsOfHalfAMinuteOrMore() {
        for tempo in [70.0, 86, 104, 120, 128] {
            let length = Double(plan([10], tempo: tempo).draftOrder(style: "lo-fi").length)
            XCTAssertTrue((27_000...45_000).contains(length), "\(tempo): \(length)")
            let bars = length / (240_000 / tempo)
            XCTAssertEqual(bars, bars.rounded(), accuracy: 0.001)
        }
    }

    func testMusicIsKeptInTheProjectAndTheKeyIsNot() async throws {
        let composer = Composer(key: key, session: FakeService.session), group = UUID()
        XCTAssertFalse(composer.hasKey)
        try composer.setKey(" secret \n")
        XCTAssertTrue(composer.hasKey)
        composer.make(plan([30]).draftOrder(style: "lo-fi"), for: group, loops: true, into: root.appending(path: "Music"))
        await composer.finish()
        guard case .done(let url, true) = composer.state else { return XCTFail("\(composer.state)") }
        XCTAssertEqual(try Data(contentsOf: url).count, 2000)
        XCTAssertEqual(composer.group, group)
        XCTAssertEqual(FakeService.requests.count, 1)
        XCTAssertEqual(FakeService.requests[0].value(forHTTPHeaderField: "xi-api-key"), "secret")
        try composer.setKey("")
        XCTAssertFalse(composer.hasKey)
    }

    func testAFailureIsExplainedAndNeverRepeated() async throws {
        FakeService.status = 401
        FakeService.reply = Data(#"{"detail":{"status":"invalid_api_key","message":"Invalid API key"}}"#.utf8)
        let composer = Composer(key: key, session: FakeService.session)
        try composer.setKey("wrong")
        composer.make(plan([30]).draftOrder(style: ""), for: UUID(), loops: true, into: root)
        await composer.finish()
        guard case .failed(let message) = composer.state else { return XCTFail() }
        XCTAssertTrue(message.contains("金鑰"))
        XCTAssertEqual(FakeService.requests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertTrue(Composer.explain(422, Data(#"{"detail":{"status":"bad_composition_plan"}}"#.utf8)).contains("歌手"))
        XCTAssertFalse(Composer.explain(500, Data()).isEmpty)
    }
}

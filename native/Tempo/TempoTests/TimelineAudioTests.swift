import AVFoundation
import XCTest
@testable import Tempo

final class TimelineAudioTests: XCTestCase {
    func testStereoAACWinsAndAPACIsExcluded() throws {
        XCTAssertNil(TimelineAudio.priority(codec: "apac", channels: 4))
        let stereo = try XCTUnwrap(TimelineAudio.priority(codec: "aac", channels: 2))
        XCTAssertLessThan(stereo, try XCTUnwrap(TimelineAudio.priority(codec: "aac", channels: 1)))
        XCTAssertLessThan(stereo, try XCTUnwrap(TimelineAudio.priority(codec: "lpcm", channels: 2)))
    }

    func testMusicSpansCutsAndOriginalAudioKeepsSlipAndSilence() async throws {
        let url = try writePCM()
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try await pcmSource(url)
        let plan = try RenderPlan(clips: [45, 0].map { start in
            .init(sourceID: "pcm", sourcePlaybackRange: CMTimeRange(
                start: RenderPlan.time(atFrame: Int64(start)), duration: RenderPlan.time(atFrame: 30)),
                  geometry: source.geometry, frameCount: 30)
        })
        let composition = AVMutableComposition()
        let result = try await TimelineAudio.build(composition: composition, plan: plan,
                                                   sources: ["pcm": source], music: url)
        let audio = try await composition.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 2)
        let original = try await XCTUnwrap(audio.first).load(.segments).filter { !$0.isEmpty }
        let song = try await XCTUnwrap(audio.last).load(.segments).filter { !$0.isEmpty }
        XCTAssertEqual(original.map(\.timeMapping.source.start), [RenderPlan.time(atFrame: 45), .zero])
        XCTAssertEqual(original.map(\.timeMapping.target.start), [.zero, RenderPlan.time(atFrame: 30)])
        XCTAssertEqual(original.first?.timeMapping.target.duration, RenderPlan.time(atFrame: 15))
        XCTAssertEqual(song.map(\.timeMapping.target), [CMTimeRange(start: .zero, duration: plan.duration)])
        let parameters = result.mix(original: 0.3, music: 0.8).inputParameters
        XCTAssertEqual(parameters.map(\.trackID), audio.map(\.trackID))
        for (parameter, expected) in zip(parameters, [Float(0.3), 0.8]) {
            var volume: Float = 0
            XCTAssertTrue(parameter.getVolumeRamp(for: .zero, startVolume: &volume, endVolume: nil, timeRange: nil))
            XCTAssertEqual(volume, expected)
        }
    }

    func testShortSongIsNotRepeatedAndLongSongIsTrimmed() async throws {
        let url = try writePCM()
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try await pcmSource(url)
        for frames: Int64 in [17, 120] {
            let plan = try RenderPlan(clips: [.init(
                sourceID: "pcm", sourcePlaybackRange: CMTimeRange(
                    start: RenderPlan.time(atFrame: 60), duration: RenderPlan.time(atFrame: frames)),
                geometry: source.geometry, frameCount: frames
            )])
            let composition = AVMutableComposition()
            let result = try await TimelineAudio.build(composition: composition, plan: plan,
                                                       sources: ["pcm": source], music: url)
            let audio = try await composition.loadTracks(withMediaType: .audio)
            XCTAssertEqual(audio.count, 1)
            XCTAssertEqual(result.mix(original: 1, music: 1).inputParameters.count, 1)
            let song = try await XCTUnwrap(audio.first).load(.segments).filter { !$0.isEmpty }
            XCTAssertEqual(song.map(\.timeMapping.target.duration), [RenderPlan.time(atFrame: min(frames, 60))])
        }
    }

    private func pcmSource(_ url: URL) async throws -> OriginalVideo {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let pcm = try XCTUnwrap(tracks.first)
        let geometry = RenderPlan.Geometry(naturalSize: CGSize(width: 64, height: 64), preferredTransform: .identity)
        // Only the source asset is read by the audio builder. Use a WAV fixture
        // so these checks can run without a video encoder.
        return OriginalVideo(asset: asset, track: pcm, timing: .init(mappings: []), geometry: geometry)
    }

    private func writePCM() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        samples.frameLength = samples.frameCapacity
        try file.write(from: samples)
        return url
    }
}

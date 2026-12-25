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
                                                   sources: ["pcm": source], songs: [Song(track: UUID(), url: url, source: 0..<1000, start: 0)])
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
                                                       sources: ["pcm": source], songs: [Song(track: UUID(), url: url, source: 0..<1000, start: 0)])
            let audio = try await composition.loadTracks(withMediaType: .audio)
            XCTAssertEqual(audio.count, 1)
            XCTAssertEqual(result.mix(original: 1, music: 1).inputParameters.count, 1)
            let song = try await XCTUnwrap(audio.first).load(.segments).filter { !$0.isEmpty }
            XCTAssertEqual(song.map(\.timeMapping.target.duration), [RenderPlan.time(atFrame: min(frames, 60))])
        }
    }

    func testVideoEffectsPreserveMusicAndOriginalAudioTiming() async throws {
        let url = try writePCM()
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try await pcmSource(url)
        let clipDuration = RenderPlan.time(atFrame: 30)
        let sourceStarts = [RenderPlan.time(atFrame: 10), RenderPlan.time(atFrame: 20)]
        let playable = CMTimeRange(start: .zero, duration: RenderPlan.time(atFrame: 60))
        let plan = try RenderPlan(clips: sourceStarts.map { start in
            .init(sourceID: "pcm", sourcePlaybackRange: .init(start: start, duration: clipDuration),
                  geometry: source.geometry, frameCount: 30, playableRange: playable)
        }, effects: .init(dissolveFrames: 19, fadeIn: true, fadeOut: true))
        XCTAssertEqual(plan.dissolveCuts, [30: 19])

        let composition = AVMutableComposition()
        let result = try await TimelineAudio.build(composition: composition, plan: plan,
                                                   sources: ["pcm": source], songs: [Song(track: UUID(), url: url, source: 0..<1000, start: 0)])
        let audio = try await composition.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 2)
        let original = try await XCTUnwrap(audio.first).load(.segments).filter { !$0.isEmpty }
        let song = try await XCTUnwrap(audio.last).load(.segments).filter { !$0.isEmpty }
        XCTAssertEqual(original.map(\.timeMapping.source.start), sourceStarts)
        XCTAssertEqual(original.map(\.timeMapping.target.start), [.zero, clipDuration])
        XCTAssertEqual(original.map(\.timeMapping.target.duration), [clipDuration, clipDuration])
        XCTAssertEqual(song.map(\.timeMapping.target), [CMTimeRange(start: .zero, duration: plan.duration)])
        XCTAssertEqual(result.mix(original: 0.3, music: 0.8).inputParameters.map(\.trackID),
                       audio.map(\.trackID))
    }

    func testTransitionCentersShiftsAndShortensWithinAvailableAudio() throws {
        let plan = try renderPlan([(1_100, 1_000), (2_200, 1_000)])
        let cases: [(before: Int64, after: Int64, start: Int64, end: Int64)] = [
            (700, 700, 600, 1_400),
            (700, 100, 300, 1_100),
            (100, 700, 900, 1_700),
            (100, 100, 900, 1_100),
            (0, 0, 1_000, 1_000)
        ]
        for test in cases {
            let spans = [[range(1_100, 2_100 + test.after)], [range(2_200 - test.before, 3_200)]]
            let pieces = transitionPlan(plan, spans: spans).pieces
            XCTAssertEqual(pieces.map(\.index), [0, 1])
            let left = try XCTUnwrap(pieces.first)
            let right = try XCTUnwrap(pieces.last)
            let overlap = test.start < test.end ? range(test.start, test.end) : nil
            XCTAssertEqual(left.fadeOut, overlap)
            XCTAssertEqual(right.fadeIn, overlap)
            XCTAssertNil(left.fadeIn)
            XCTAssertNil(right.fadeOut)
            XCTAssertEqual(left.output, range(0, test.end))
            XCTAssertEqual(right.output, range(test.start, 2_000))
            XCTAssertEqual(left.source, range(1_100, 1_100 + test.end))
            XCTAssertEqual(right.source, range(1_200 + test.start, 3_200))
        }
    }

    func testEarlierCutKeepsItsWindowWhenTheMiddleClipIsShort() throws {
        let plan = try renderPlan([(1_100, 1_000), (2_200, 500), (3_300, 1_000)])
        let pieces = transitionPlan(plan, spans: [
            [range(1_100, 2_600)], [range(1_700, 3_200)], [range(2_800, 4_300)]
        ]).pieces
        let middle = try XCTUnwrap(pieces.first { $0.index == 1 })
        let right = try XCTUnwrap(pieces.first { $0.index == 2 })
        let firstFade = try XCTUnwrap(middle.fadeIn)
        let secondFade = try XCTUnwrap(middle.fadeOut)
        XCTAssertEqual(firstFade, range(600, 1_400))
        XCTAssertEqual(right.fadeIn, secondFade)
        XCTAssertGreaterThanOrEqual(secondFade.start, firstFade.end)
        XCTAssertLessThan(secondFade.duration, ms(800))
        XCTAssertLessThanOrEqual(secondFade.start, ms(1_500))
        XCTAssertGreaterThanOrEqual(secondFade.end, ms(1_500))
        XCTAssertEqual(plan.segments.map(\.outputFrames), [0..<60, 60..<90, 90..<150])
        XCTAssertEqual(plan.duration, ms(2_500))
        XCTAssertTrue(plan.dissolveCuts.isEmpty)
    }

    func testEditBoundariesAndGapsDoNotSupplyHandles() throws {
        let plan = try renderPlan([(1_100, 1_000), (2_200, 1_000)])
        let cases: [(spans: [[CMTimeRange]], output: [CMTimeRange])] = [
            ([[range(1_100, 2_100), range(2_100, 2_600)], [range(1_700, 2_200), range(2_200, 3_200)]],
             [range(0, 1_000), range(1_000, 2_000)]),
            ([[range(1_200, 2_050)], [range(2_250, 3_100)]],
             [range(100, 950), range(1_050, 1_900)])
        ]
        for test in cases {
            let pieces = transitionPlan(plan, spans: test.spans).pieces
            XCTAssertEqual(pieces.map(\.output), test.output)
            XCTAssertTrue(pieces.allSatisfy { $0.fadeIn == nil && $0.fadeOut == nil })
        }
    }

    func testMissingOrMutedSideFadesOnlyTheAudibleClip() throws {
        let plan = try renderPlan([(1_100, 1_000), (2_200, 1_000)])
        let spans = [[range(600, 2_600)], [range(1_700, 3_700)]]
        for mutedIndex in 0...1 {
            let audibleIndex = 1 - mutedIndex
            var missingSpans = spans
            missingSpans[mutedIndex] = []
            let missing = transitionPlan(plan, spans: missingSpans, gains: [audibleIndex: 0.5])
            let muted = transitionPlan(plan, spans: spans, gains: [audibleIndex: 0.5, mutedIndex: 0])
            for planned in [missing, muted] {
                XCTAssertEqual(planned.pieces.map(\.index), [audibleIndex])
                let piece = try XCTUnwrap(planned.pieces.first)
                XCTAssertEqual(piece.gain, 0.5)
                XCTAssertEqual(piece.source, plan.segments[audibleIndex].sourcePlaybackRange)
                XCTAssertEqual(piece.output, plan.segments[audibleIndex].outputRange)
                XCTAssertEqual(piece.fadeIn, audibleIndex == 1 ? range(1_000, 1_400) : nil)
                XCTAssertEqual(piece.fadeOut, audibleIndex == 0 ? range(600, 1_000) : nil)
            }
        }
        XCTAssertTrue(transitionPlan(plan, spans: [[], []]).pieces.isEmpty)
    }

    func testAudioTransitionKeepsSlipOnNonFrameAlignedPlaybackTimeline() throws {
        let playable = range(1_001, 2_501)
        let slip = try XCTUnwrap(SlipTrim(playableRange: playable, frameCount: 60, startFrame: 12))
        let plan = try RenderPlan(clips: [
            .init(sourceID: "left", sourcePlaybackRange: slip.sourceRange, geometry: geometry, frameCount: 60,
                  playableRange: playable),
            .init(sourceID: "right", sourcePlaybackRange: range(3_409, 4_409), geometry: geometry, frameCount: 60,
                  playableRange: range(2_909, 4_909))
        ], effects: .init(dissolveFrames: 24, fadeIn: true, fadeOut: true))
        let pieces = transitionPlan(plan, spans: [[playable], [range(2_909, 4_909)]]).pieces
        XCTAssertEqual(pieces.map(\.source), [range(1_201, 2_501), range(2_909, 4_409)])
        XCTAssertEqual(pieces.map(\.output), [range(0, 1_300), range(500, 2_000)])
        XCTAssertEqual(plan.segments.map(\.sourcePlaybackRange), [range(1_201, 2_201), range(3_409, 4_409)])
        XCTAssertEqual(plan.videoSegment(at: 0).outputFrames, 0..<72)
        XCTAssertEqual(plan.videoSegment(at: 1).outputFrames, 48..<120)
        XCTAssertEqual(plan.fadeInFrames, 30)
        XCTAssertEqual(plan.fadeOutFrames, 30)
        XCTAssertEqual(plan.duration, ms(2_000))
    }

    func testMixedTransitionRampsScalePerClipAndLeaveMusicAtItsOriginalLevel() async throws {
        let url = try writePCM()
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try await pcmSource(url)
        let plan = try renderPlan([(200, 400), (300, 400)], sourceIDs: ["pcm", "pcm"])

        for (curve, midpoint) in [(AudioTransition.Curve.linear, Float(0.5)), (.equalPower, sqrt(Float(0.5)))] {
            let composition = AVMutableComposition()
            let audio = try await TimelineAudio.build(composition: composition, plan: plan, sources: ["pcm": source],
                                                       songs: [Song(track: UUID(), url: url, source: 0..<1000, start: 0)], transition: .init(milliseconds: 300, curve: curve),
                                                       gains: [0: 0.5])
            let tracks = try await composition.loadTracks(withMediaType: .audio)
            XCTAssertEqual(tracks.count, 3)
            var mappings: [CMPersistentTrackID: CMTimeMapping] = [:]
            for track in tracks {
                let edits = try await track.load(.segments).filter { !$0.isEmpty }
                XCTAssertEqual(edits.count, 1)
                mappings[track.trackID] = try XCTUnwrap(edits.first).timeMapping
            }

            let parameters = audio.mix(original: 0.4, music: 0.8).inputParameters
            XCTAssertEqual(parameters.count, 3)
            let left = try XCTUnwrap(parameters.first { mappings[$0.trackID]?.target == range(0, 550) })
            let right = try XCTUnwrap(parameters.first { mappings[$0.trackID]?.target == range(250, 800) })
            let music = try XCTUnwrap(parameters.first { mappings[$0.trackID]?.target == range(0, 800) })
            XCTAssertEqual(mappings[left.trackID]?.source, range(200, 750))
            XCTAssertEqual(mappings[right.trackID]?.source, range(150, 700))
            XCTAssertEqual(mappings[music.trackID]?.source, range(0, 800))
            assertVolume(left, at: 250, equals: 0.2)
            assertVolume(right, at: 250, equals: 0)
            assertVolume(left, at: 400, equals: 0.2 * midpoint)
            assertVolume(right, at: 400, equals: 0.4 * midpoint)
            var leftEnd: Float = -1
            var lastRamp = CMTimeRange.invalid
            XCTAssertTrue(left.getVolumeRamp(for: ms(549), startVolume: nil, endVolume: &leftEnd,
                                             timeRange: &lastRamp))
            XCTAssertEqual(lastRamp.end, ms(550))
            XCTAssertEqual(leftEnd, 0)
            assertVolume(right, at: 550, equals: 0.4)
            for time: Int64 in [0, 400, 799] {
                assertVolume(music, at: time, equals: 0.8)
            }
            XCTAssertEqual(composition.duration, plan.duration)
        }
    }

    // The ramp API alone cannot detect unity gain leaking into the first render
    // buffer of a late-starting track. Decode two seams, reusing the first lane.
    func testDecodedMixKeepsMutedOriginalsSilentAndMusicSampleAligned() async throws {
        let url = try writePCM()
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try await pcmSource(url)
        let plan = try renderPlan(Array(repeating: (250, 500), count: 3),
                                  sourceIDs: ["pcm", "pcm", "pcm"])
        for duration in [0, 300] {
            let composition = AVMutableComposition()
            let audio = try await TimelineAudio.build(composition: composition, plan: plan,
                sources: ["pcm": source], songs: [Song(track: UUID(), url: url, source: 0..<1000, start: 0)], transition: .init(milliseconds: duration))
            let reader = try AVAssetReader(asset: composition)
            let tracks = try await composition.loadTracks(withMediaType: .audio)
            let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
            ])
            output.audioMix = audio.mix(original: 0, music: 0.4)
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            var frames = 0
            var error: Float = 0
            while let sample = output.copyNextSampleBuffer() {
                XCTAssertEqual(sample.presentationTimeStamp, CMTime(value: Int64(frames), timescale: 48_000))
                let block = try XCTUnwrap(sample.dataBuffer)
                var values = [Float](repeating: 0, count: sample.numSamples * 2)
                let status = values.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
                }
                XCTAssertEqual(status, noErr)
                for i in 0..<sample.numSamples {
                    let expected: Float = frames < 48_000 ? 0.1 * sin(2 * .pi * 440 * Float(frames) / 48_000) : 0
                    error = max(error, abs(values[2 * i] - expected), abs(values[2 * i + 1] - expected))
                    frames += 1
                }
            }
            XCTAssertEqual(reader.status, .completed)
            XCTAssertEqual(frames, 72_000)
            XCTAssertLessThan(error, 0.0001)
        }
    }

    private var geometry: RenderPlan.Geometry {
        .init(naturalSize: CGSize(width: 64, height: 64), preferredTransform: .identity)
    }

    private func ms(_ milliseconds: Int64) -> CMTime {
        CMTime(value: milliseconds, timescale: 1_000)
    }

    private func range(_ start: Int64, _ end: Int64) -> CMTimeRange {
        .init(start: ms(start), end: ms(end))
    }

    private func renderPlan(_ edits: [(start: Int64, duration: Int64)],
                            sourceIDs: [String]? = nil) throws -> RenderPlan {
        try RenderPlan(clips: edits.enumerated().map { index, edit in
            .init(sourceID: sourceIDs?[index] ?? String(index),
                  sourcePlaybackRange: range(edit.start, edit.start + edit.duration),
                  geometry: geometry, frameCount: edit.duration * 60 / 1_000)
        })
    }

    private func transitionPlan(_ plan: RenderPlan, spans: [[CMTimeRange]],
                                gains: [Int: Float] = [:]) -> AudioTransitionPlan {
        AudioTransitionPlan(plan: plan, spans: spans, transition: .init(milliseconds: 800, curve: .equalPower),
                            gains: gains)
    }

    private func assertVolume(_ parameters: AVAudioMixInputParameters, at time: Int64, equals expected: Float,
                              file: StaticString = #filePath, line: UInt = #line) {
        var start: Float = 0
        var end: Float = 0
        var ramp = CMTimeRange.invalid
        let position = ms(time)
        XCTAssertTrue(parameters.getVolumeRamp(for: position, startVolume: &start, endVolume: &end, timeRange: &ramp),
                      file: file, line: line)
        let duration = ramp.duration.seconds
        let fraction = duration.isFinite && duration > 0 ? Float((position - ramp.start).seconds / duration) : 0
        XCTAssertEqual(start + (end - start) * fraction, expected, accuracy: 0.002, file: file, line: line)
    }

    private func pcmSource(_ url: URL) async throws -> OriginalVideo {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let pcm = try XCTUnwrap(tracks.first)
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
        for channel in 0..<2 {
            let data = try XCTUnwrap(samples.floatChannelData?[channel])
            for i in 0..<48_000 { data[i] = 0.25 * sin(2 * .pi * 440 * Float(i) / 48_000) }
        }
        try file.write(from: samples)
        return url
    }
}

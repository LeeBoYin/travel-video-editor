import AVFoundation
import VideoToolbox

/// Captured before showing the save panel. Never consult the live player during an export.
struct ExportSnapshot {
    /// Keeps the footage readable when another project is opened during the export.
    let access: [MediaFolderAccess]
    let shots: [TimelineShot]
    let soundtrack: Soundtrack
    let effects: RenderPlan.Effects

    func timeline() async throws -> Timeline {
        try await Timeline.build(shots: shots, music: soundtrack.url, effects: effects,
                                 transition: soundtrack.transition, gains: soundtrack.gains)
    }
}

enum MP4Exporter {
    private enum Failure: String, LocalizedError {
        case destination = "請選擇新的本機 MP4 檔名，Tempo 不會覆寫檔案。"
        case capacity = "可用空間不足，請清出空間或選擇其他磁碟。"
        case settings = "無法使用 4K HEVC Main 10 或 AAC 編碼，請確認裝置支援。"
        case read = "無法完整讀取時間軸，請確認原檔和配樂仍可存取。"
        case write = "MP4 寫入失敗，請確認目的地權限與可用空間。"
        case verify = "MP4 回讀的格式或時間與剪輯計畫不符，未儲存檔案。"

        var errorDescription: String? { rawValue }
    }

    static func export(_ snapshot: ExportSnapshot, to destination: URL, bitRate: Int = 60_000_000,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        let manager = FileManager.default
        let music = [snapshot.soundtrack.url].compactMap { $0 }
        let access = snapshot.access + ([destination] + music).map(MediaFolderAccess.init)
        defer { withExtendedLifetime(access) {} }
        try Task.checkCancellation()
        guard destination.isFileURL, destination.pathExtension.lowercased() == "mp4",
              !manager.fileExists(atPath: destination.path) else { throw Failure.destination }
        for url in snapshot.shots.map(\.file.url) + music {
            guard manager.fileExists(atPath: url.path) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path])
            }
            guard manager.isReadableFile(atPath: url.path) else {
                throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: url.path])
            }
        }
        let timeline = try await snapshot.timeline()
        // A private directory on the destination volume permits an exclusive, atomic final rename.
        let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Tempo.mp4")
        if let available = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage,
           Double(available) < timeline.plan.duration.seconds * Double(bitRate + 256_000) / 8 {
            throw Failure.capacity
        }
        try Task.checkCancellation()
        try await encode(timeline, snapshot.soundtrack, file, bitRate, progress)
        try Task.checkCancellation()
        let hasAudio = !timeline.audio.plan.pieces.isEmpty || !music.isEmpty
        try await validate(file, plan: timeline.plan, hasAudio: hasAudio)
        try Task.checkCancellation()
        guard renamex_np(file.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw Failure.destination }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        progress(1)
    }

    private static func encode(_ timeline: Timeline, _ sound: Soundtrack, _ file: URL, _ bitRate: Int,
                               _ progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = timeline.video.composition
        let reader = try AVAssetReader(asset: asset)
        let film = CMTimeRange(start: .zero, duration: timeline.plan.duration)
        // The picture reader starts on the warm-up frames, so sound needs a reader of its own.
        var passes = timeline.video.warmUps.map { CMTimeRange(start: $0, duration: RenderPlan.frameDuration) } + [film]
        reader.timeRange = passes.removeFirst()
        let soundReader = try AVAssetReader(asset: asset)
        soundReader.timeRange = film
        let readers = [reader, soundReader]
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let video = AVAssetReaderVideoCompositionOutput(videoTracks: try await asset.loadTracks(withMediaType: .video),
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange])
        video.videoComposition = timeline.video.videoComposition
        video.supportsRandomAccess = true
        let size = RenderPlan.renderSize
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel,
                                               AVVideoExpectedSourceFrameRateKey: RenderPlan.framesPerSecond,
                                               AVVideoAverageBitRateKey: bitRate]
        ]
        func connect(_ output: AVAssetReaderOutput, _ reader: AVAssetReader, _ type: AVMediaType,
                     _ settings: [String: Any]) throws -> AVAssetWriterInput {
            guard reader.canAdd(output), writer.canApply(outputSettings: settings, forMediaType: type) else {
                throw Failure.settings
            }
            let input = AVAssetWriterInput(mediaType: type, outputSettings: settings)
            if type == .video { input.mediaTimeScale = RenderPlan.framesPerSecond }
            guard writer.canAdd(input) else { throw Failure.settings }
            output.alwaysCopiesSampleData = false
            reader.add(output)
            writer.add(input)
            return input
        }
        let videoInput = try connect(video, reader, .video, videoSettings)
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: nil)
        var lanes: [(AVAssetReader, AVAssetReaderOutput, AVAssetWriterInput)] = [(reader, video, videoInput)]
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        if !tracks.isEmpty {
            let audio = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
            ])
            audio.audioMix = timeline.audio.mix(original: sound.original, music: sound.music)
            let input = try connect(audio, soundReader, .audio, [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                                                     AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000])
            lanes.append((soundReader, audio, input))
        }
        defer { for reader in readers where reader.status == .reading { reader.cancelReading() } }
        for (reader, _, _) in lanes {
            guard reader.startReading() else { throw reader.error ?? Failure.read }
        }
        while !passes.isEmpty {
            while video.copyNextSampleBuffer() != nil {}
            guard reader.status == .reading else { throw reader.error ?? Failure.read }
            video.reset(forReadingTimeRanges: [NSValue(timeRange: passes.removeFirst())])
        }
        video.markConfigurationAsFinal()
        guard writer.startWriting() else { throw writer.error ?? Failure.write }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        // Separate producers let either track apply backpressure without starving the other.
        let plan = timeline.plan
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (reader, output, input) in lanes {
                group.addTask {
                    func waitForInput() async throws {
                        while !input.isReadyForMoreMediaData {
                            guard writer.status == .writing else { throw writer.error ?? Failure.write }
                            try await Task.sleep(for: .milliseconds(2))
                        }
                        try Task.checkCancellation()
                    }
                    if input.mediaType == .video {
                        // The compositor may omit repeated images (e.g. 30 fps) and return
                        // invalid durations. Sample by PTS, never renumber decoded buffers.
                        let cuts = Set(plan.segments.map { $0.outputFrames.lowerBound })
                        var current: CMSampleBuffer?
                        var next = output.copyNextSampleBuffer()
                        for frame in 0..<plan.frameCount {
                            try await waitForInput()
                            let time = RenderPlan.time(atFrame: frame)
                            while let sample = next, sample.presentationTimeStamp <= time {
                                current = sample
                                next = output.copyNextSampleBuffer()
                            }
                            // Never carry the outgoing shot across a hard cut.
                            if cuts.contains(frame), plan.dissolveCuts[frame] == nil,
                               current?.presentationTimeStamp != time { throw Failure.read }
                            guard reader.status != .failed, let image = current?.imageBuffer else {
                                throw reader.error ?? Failure.read
                            }
                            guard pixels.append(image, withPresentationTime: time) else {
                                throw writer.error ?? Failure.write
                            }
                            if frame % 6 == 0 { progress(0.98 * Double(frame) / Double(plan.frameCount)) }
                        }
                    } else {
                        while let sample = output.copyNextSampleBuffer() {
                            try await waitForInput()
                            guard input.append(sample) else { throw writer.error ?? Failure.write }
                        }
                    }
                    guard reader.status != .failed else { throw reader.error ?? Failure.read }
                    input.markAsFinished()
                }
            }
            while let _ = try await group.next() {}
        }
        for (reader, _, _) in lanes {
            guard reader.status == .completed else { throw reader.error ?? Failure.read }
        }
        try Task.checkCancellation()
        writer.endSession(atSourceTime: plan.duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.write }
    }

    /// Inspect compressed samples in decode order. B frames may arrive out of presentation order.
    private static func validate(_ file: URL, plan: RenderPlan, hasAudio: Bool) async throws {
        let asset = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard try await asset.load(.duration) == plan.duration,
              let video = try await asset.loadTracks(withMediaType: .video).first,
              let format = try await video.load(.formatDescriptions).first,
              format.mediaSubType == .hevc, try await video.load(.naturalSize) == RenderPlan.renderSize,
              try await video.load(.timeRange) == CMTimeRange(start: .zero, duration: plan.duration) else {
            throw Failure.verify
        }
        let colorTags: [(CFString, CFString)] = [
            (kCMFormatDescriptionExtension_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2),
            (kCMFormatDescriptionExtension_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2),
            (kCMFormatDescriptionExtension_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        ]
        for (key, expected) in colorTags {
            guard CMFormatDescriptionGetExtension(format, extensionKey: key) as? String == expected as String
            else { throw Failure.verify }
        }
        if hasAudio {
            guard let audio = try await asset.loadTracks(withMediaType: .audio).first,
                  let desc = try await audio.load(.formatDescriptions).first?.audioStreamBasicDescription,
                  desc.mFormatID == kAudioFormatMPEG4AAC, desc.mSampleRate == 48_000,
                  desc.mChannelsPerFrame == 2 else { throw Failure.verify }
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.verify }
        var seen = IndexSet()
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts = sample.presentationTimeStamp
            if sample.numSamples == 0 { continue } // Empty edit-list markers have no image.
            guard let index = RenderPlan.frame(atAbsoluteBoundary: pts), index >= 0, index < plan.frameCount,
                  RenderPlan.time(atFrame: index) == pts, !seen.contains(Int(index)) else { throw Failure.verify }
            seen.insert(Int(index))
        }
        guard reader.status == .completed, seen.count == plan.frameCount else { throw Failure.verify }
    }
}

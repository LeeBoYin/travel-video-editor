import AVFoundation
import CoreMedia
import Foundation

struct MediaMetadata {
    struct Video {
        let trackID: CMPersistentTrackID
        let formats: [VideoFormat]
        let orientation: Orientation?
        let nominalFPS: Float?
        let timeScale: CMTimeScale?
        let minimumFrameDuration: CMTime?
        let cadence: Cadence?
    }

    struct VideoFormat {
        let codec: String?
        let dimensions: CMVideoDimensions?
        let bitDepth: Int?
        let colorPrimaries: String?
        let transferFunction: String?
        let yCbCrMatrix: String?
        let fullRange: Bool?
        let dolbyVisionProfile: Int?
        let dolbyVisionCompatibilityID: Int?
    }

    struct Orientation {
        let degrees: Int
        let mirrored: Bool

        init?(_ transform: CGAffineTransform) {
            guard transform.a.isFinite, transform.b.isFinite,
                  transform.c.isFinite, transform.d.isFinite else { return nil }
            let determinant = transform.a * transform.d - transform.b * transform.c
            guard determinant.isFinite, determinant != 0 else { return nil }
            mirrored = determinant < 0
            // For reflected tracks, factor out a horizontal mirror before reading the angle.
            let sign: CGFloat = mirrored ? -1 : 1
            let angle = atan2(sign * transform.b, sign * transform.a) * 180 / .pi
            degrees = (Int(angle.rounded()) + 360) % 360
        }
    }

    struct Cadence {
        static let maxIntervals = 240

        let intervalCount: Int
        let shortestInterval: CMTime
        let longestInterval: CMTime
        let hasVariationBeyondTimebase: Bool?
    }

    struct Audio {
        let trackID: CMPersistentTrackID
        let formats: [AudioFormat]
    }

    struct AudioFormat {
        let codec: String?
        let channelCount: UInt32?
        let sampleRate: Double?
        let bitsPerChannel: UInt32?
    }

    let videos: [Video]
    let audios: [Audio]
}

enum MediaMetadataReader {
    static func read(_ url: URL) async throws -> MediaMetadata {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.load(.tracks)
        var videos: [MediaMetadata.Video] = []
        var audios: [MediaMetadata.Audio] = []

        for track in tracks {
            try Task.checkCancellation()
            switch track.mediaType {
            case .video:
                videos.append(await videoTrack(track))
            case .audio:
                let formats = try? await track.load(.formatDescriptions)
                audios.append(.init(trackID: track.trackID, formats: (formats ?? []).map(audioFormat)))
            default:
                break
            }
        }

        try Task.checkCancellation()
        return MediaMetadata(videos: videos, audios: audios)
    }

    private static func videoTrack(_ track: AVAssetTrack) async -> MediaMetadata.Video {
        let formats = try? await track.load(.formatDescriptions)
        let transform = try? await track.load(.preferredTransform)
        let fps = try? await track.load(.nominalFrameRate)
        let scale = try? await track.load(.naturalTimeScale)
        let minimumDuration = try? await track.load(.minFrameDuration)
        let cadence = await sampleCadence(track, timeScale: scale)
        return .init(
            trackID: track.trackID,
            formats: (formats ?? []).map(videoFormat),
            orientation: transform.flatMap(MediaMetadata.Orientation.init),
            nominalFPS: fps.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
            timeScale: scale.flatMap { $0 > 0 ? $0 : nil },
            minimumFrameDuration: minimumDuration.flatMap { $0.isNumeric && $0.value > 0 ? $0 : nil },
            cadence: cadence
        )
    }

    static func videoFormat(_ description: CMFormatDescription) -> MediaMetadata.VideoFormat {
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        let atoms = extensionValue(description, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            as? [String: Data]
        let dolby = atoms?["dvcC"] ?? atoms?["dvvC"] ?? atoms?["dvwC"]
        // The configuration record packs the 7-bit profile after the version bytes.
        let profile = dolby.flatMap { $0.count >= 5 && $0[0] == 1 ? Int($0[2] >> 1) : nil }
        let compatibilityID = profile.flatMap { _ in dolby.map { Int($0[4] >> 4) } }
        return .init(
            codec: fourCC(description.mediaSubType.rawValue),
            dimensions: dimensions.width > 0 && dimensions.height > 0 ? dimensions : nil,
            bitDepth: extensionValue(description, kCMFormatDescriptionExtension_BitsPerComponent) as? Int,
            colorPrimaries: extensionValue(description, kCMFormatDescriptionExtension_ColorPrimaries) as? String,
            transferFunction: extensionValue(description, kCMFormatDescriptionExtension_TransferFunction) as? String,
            yCbCrMatrix: extensionValue(description, kCMFormatDescriptionExtension_YCbCrMatrix) as? String,
            fullRange: extensionValue(description, kCMFormatDescriptionExtension_FullRangeVideo) as? Bool,
            dolbyVisionProfile: profile,
            dolbyVisionCompatibilityID: compatibilityID
        )
    }

    static func audioFormat(_ description: CMFormatDescription) -> MediaMetadata.AudioFormat {
        let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        return .init(
            codec: fourCC(description.mediaSubType.rawValue),
            channelCount: stream.flatMap { $0.mChannelsPerFrame > 0 ? $0.mChannelsPerFrame : nil },
            sampleRate: stream.flatMap { $0.mSampleRate.isFinite && $0.mSampleRate > 0 ? $0.mSampleRate : nil },
            bitsPerChannel: stream.flatMap { $0.mBitsPerChannel > 0 ? $0.mBitsPerChannel : nil }
        )
    }

    private static func sampleCadence(
        _ track: AVAssetTrack,
        timeScale: CMTimeScale?
    ) async -> MediaMetadata.Cadence? {
        guard (try? await track.load(.canProvideSampleCursors)) == true,
              let edits = try? await track.load(.segments),
              let edit = VideoTrackTiming(mappings: edits.filter { !$0.isEmpty }.map(\.timeMapping)).edits.first,
              let cursor = track.makeSampleCursor(presentationTimeStamp: edit.mediaRange.start) else { return nil }
        if cursor.presentationTimeStamp < edit.mediaRange.start,
           cursor.stepInPresentationOrder(byCount: 1) != 1 { return nil }
        guard edit.mediaRange.containsTime(cursor.presentationTimeStamp) else { return nil }
        var intervals: [CMTime] = []
        var previous = cursor.presentationTimeStamp
        for _ in 0..<MediaMetadata.Cadence.maxIntervals {
            guard !Task.isCancelled, cursor.stepInPresentationOrder(byCount: 1) == 1 else { break }
            let timestamp = cursor.presentationTimeStamp
            guard edit.mediaRange.containsTime(timestamp) else { break }
            let delta = timestamp - previous
            if delta.isNumeric && delta.value > 0 {
                intervals.append(delta)
            }
            previous = timestamp
        }

        guard let shortest = intervals.min(), let longest = intervals.max() else { return nil }
        // A one-tick spread can occur when a constant cadence is rounded to the track timebase.
        let variation = timeScale.flatMap { scale in
            intervals.count >= 2 && scale > 0 ? longest - shortest > CMTime(value: 1, timescale: scale) : nil
        }
        return .init(
            intervalCount: intervals.count,
            shortestInterval: shortest,
            longestInterval: longest,
            hasVariationBeyondTimebase: variation
        )
    }

    private static func extensionValue(_ description: CMFormatDescription, _ key: CFString) -> Any? {
        CMFormatDescriptionGetExtension(description, extensionKey: key)
    }

    private static func fourCC(_ value: FourCharCode) -> String? {
        guard value != 0 else { return nil }
        let bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
        guard bytes.allSatisfy({ (32...126).contains($0) }) else {
            return String(format: "0x%08X", value)
        }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}

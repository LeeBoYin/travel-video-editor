import AVFoundation
import SwiftUI

/// Small pictures for the grid, the filmstrip and storyboard cards. Reads the camera's proxy when there is one.
actor Thumbnails {
    static let shared = Thumbnails()

    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private struct Waiter {
        let id: UUID
        let resume: CheckedContinuation<Bool, Never>
    }

    private static let size: CGFloat = 480
    private static let parallel = 4
    private let cache = NSCache<NSString, Entry>()
    private var running = 0
    private var waiters: [Waiter] = []

    init() { cache.totalCostLimit = 400 << 20 }

    /// `slack` is how far from the time a picture may lie. It never leaves `range`.
    func image(of file: MediaFile, at time: CMTime, in range: CMTimeRange, slack: CMTime) async -> CGImage? {
        let key = "\(file.url.path)|\(file.fileSize ?? 0)|\(Int((time.seconds * 1000).rounded()))" as NSString
        if let entry = cache.object(forKey: key) { return entry.image }
        guard await enter() else { return nil }
        defer { leave() }
        if let entry = cache.object(forKey: key) { return entry.image }
        var video = await VideoCache.shared.proxy(of: file)
        if video == nil { video = try? await VideoCache.shared.video(at: file.url) }
        guard let video, !Task.isCancelled else { return nil }
        let generator = AVAssetImageGenerator(asset: video.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: Self.size, height: Self.size)
        generator.requestedTimeToleranceBefore = max(.zero, min(slack, time - range.start))
        generator.requestedTimeToleranceAfter = max(.zero, min(slack, range.end - time - CMTime(value: 1, timescale: 600)))
        let result = await withTaskCancellationHandler {
            try? await generator.image(at: time).image
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
        guard let result else { return nil }
        cache.setObject(Entry(result), forKey: key, cost: result.bytesPerRow * result.height)
        return result
    }

    /// The newest request goes first, since it is the one on screen. False when cancelled while waiting.
    private func enter() async -> Bool {
        if running < Self.parallel {
            running += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: false) }
                else { waiters.append(Waiter(id: id, resume: continuation)) }
            }
        } onCancel: {
            Task { await self.abandon(id) }
        }
    }

    private func leave() {
        if let next = waiters.popLast() { next.resume.resume(returning: true) }
        else { running -= 1 }
    }

    private func abandon(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).resume.resume(returning: false)
    }
}

struct Thumbnail: View {
    let file: MediaFile
    let time: CMTime
    let range: CMTimeRange
    var slack = CMTime(value: 1, timescale: 4)
    @State private var image: CGImage?

    private struct Request: Equatable {
        let file: URL
        let time: CMTime
    }

    var body: some View {
        Theme.raised.overlay {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            }
        }
        .clipped()
        .task(id: Request(file: file.url, time: time)) {
            if let next = await Thumbnails.shared.image(of: file, at: time, in: range, slack: slack) { image = next }
        }
    }
}

/// Pictures at equal steps through a clip, filling the row.
struct Filmstrip: View {
    let file: MediaFile
    let range: CMTimeRange

    var body: some View {
        GeometryReader { geometry in
            let count = max(1, Int((geometry.size.width / (geometry.size.height * 16 / 9)).rounded(.up)))
            let spacing = range.duration.seconds / Double(count)
            // Snapping to a power of two reuses pictures while the row is being resized.
            let step = pow(2, (log2(max(spacing, 0.01)) - 1).rounded(.down))
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { index in
                    let wanted = range.start.seconds + (Double(index) + 0.5) * spacing
                    let time = CMTime(seconds: (wanted / step).rounded() * step, preferredTimescale: 60_000)
                    Thumbnail(file: file, time: min(max(time, range.start), range.end), range: range,
                              slack: CMTime(seconds: spacing / 2, preferredTimescale: 600))
                        .frame(width: geometry.size.width / CGFloat(count))
                }
            }
        }
    }
}

/// Obsidian Studio, docs/DESIGN_SYSTEM.md §2.
enum Theme {
    static let workspace = Color(rgb: 0x0c0d10)
    static let panel = Color(rgb: 0x121418)
    static let card = Color(rgb: 0x171a20)
    static let raised = Color(rgb: 0x1e222a)
    static let text = Color(rgb: 0xeceff4)
    static let secondary = Color(rgb: 0x9aa3b2)
    static let highlight = Color(rgb: 0xe6ebf2)
    static let playhead = Color(rgb: 0xf5f7fa)
    static let keep = Color(rgb: 0x6fa88b)
    static let maybe = Color(rgb: 0xc9a66b)
    static let reject = Color(rgb: 0xa86b70)
    static let free = Color(rgb: 0x8e9cc4)
    static let snap = Color(rgb: 0x8fd6bd)
}

extension Color {
    init(rgb: UInt32) {
        self.init(.sRGB, red: Double(rgb >> 16 & 0xff) / 255, green: Double(rgb >> 8 & 0xff) / 255,
                  blue: Double(rgb & 0xff) / 255)
    }
}

extension Project.Mark {
    var name: String {
        switch self {
        case .unreviewed: "未審"
        case .keep: "留用"
        case .maybe: "備用"
        case .reject: "排除"
        }
    }

    var symbol: String {
        switch self {
        case .unreviewed: "circle"
        case .keep: "checkmark"
        case .maybe: "bookmark.fill"
        case .reject: "xmark"
        }
    }

    var color: Color {
        switch self {
        case .unreviewed: Theme.secondary
        case .keep: Theme.keep
        case .maybe: Theme.maybe
        case .reject: Theme.reject
        }
    }

    var key: String {
        switch self {
        case .unreviewed: "Z"
        case .keep: "V"
        case .maybe: "C"
        case .reject: "X"
        }
    }
}

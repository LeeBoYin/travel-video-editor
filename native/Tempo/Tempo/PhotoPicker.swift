import CoreLocation
import MapKit
import SwiftUI
import UniformTypeIdentifiers

/// Photos of the project's folders in shooting order, starting near the shots around the chosen place.
struct PhotoPicker: View {
    let reviewer: Reviewer
    let slot: Reviewer.Slot
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: [URL] = []

    private var near: Date? {
        let catalog = reviewer.store.catalog
        let shots = slot.chapter.map { id in catalog.shots.filter { $0.chapter == id } } ?? catalog.shots
        let index = shots.firstIndex { $0.card == slot.before } ?? shots.count
        let before = shots[..<index].last { !$0.isStill }, after = shots[index...].first { !$0.isStill }
        return (before ?? after).flatMap { catalog.clip(ofCard: $0.card)?.context?.time }
    }

    var body: some View {
        let store = reviewer.store, photos = store.photos, clock = store.clock
        let closest = near.flatMap { near in
            photos.filter { $0.captured != nil }.min { abs($0.captured!.timeIntervalSince(near)) < abs($1.captured!.timeIntervalSince(near)) }?.url
        }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("插入照片").font(.title3.weight(.semibold))
                Text("\(photos.count) 張").foregroundStyle(Theme.secondary)
                Spacer()
                Button("從其他位置選…") { choose() }
            }
            if photos.isEmpty {
                Text("素材資料夾裡沒有照片。可以從其他位置選，或直接把照片從 Finder 拖到故事板。")
                    .foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                            ForEach(photos, id: \.url) { photo in
                                let place = chosen.firstIndex(of: photo.url)
                                VStack(spacing: 4) {
                                    PhotoThumbnail(url: photo.url).aspectRatio(4 / 3, contentMode: .fit).clipShape(.rect(cornerRadius: 5))
                                        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(place != nil ? Theme.highlight : .clear, lineWidth: 2) }
                                        .overlay(alignment: .topTrailing) {
                                            if let place { Text("\(place + 1)").font(.caption).padding(5).background(Theme.highlight, in: .circle).foregroundStyle(Theme.workspace).padding(4) }
                                        }
                                    Text(photo.captured.map { "\(clock.shortDate($0)) \(clock.clock($0))" } ?? photo.name)
                                        .font(.caption).monospacedDigit().foregroundStyle(photo.url == closest ? Theme.text : Theme.secondary).lineLimit(1)
                                }
                                .id(photo.url)
                                .contentShape(.rect)
                                .onTapGesture { if let place { chosen.remove(at: place) } else { chosen.append(photo.url) } }
                                .help(photo.name)
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(place != nil ? [.isButton, .isSelected] : .isButton)
                            }
                        }
                        .padding(2)
                    }
                    .onAppear { if let closest { scroll.scrollTo(closest, anchor: .center) } }
                }
            }
            HStack {
                Text("照片只會被讀取，不會複製或更動。").font(.caption).foregroundStyle(Theme.secondary)
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(chosen.count > 1 ? "插入 \(chosen.count) 張" : "插入") {
                    dismiss()
                    reviewer.insertPhotos(chosen, at: slot)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 760, height: 560)
        .background(Theme.panel)
        .foregroundStyle(Theme.text)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        panel.prompt = "插入"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        dismiss()
        reviewer.insertPhotos(panel.urls, at: slot)
    }
}

struct PhotoThumbnail: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        Theme.raised
            .overlay { if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() } }
            .clipped()
            .task(id: url) {
                let url = url
                image = await Task.detached(priority: .userInitiated) {
                    let access = MediaFolderAccess(url)
                    return withExtendedLifetime(access) {
                        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap {
                            CGImageSourceCreateThumbnailAtIndex($0, 0, [
                                kCGImageSourceCreateThumbnailFromImageIfAbsent: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                kCGImageSourceThumbnailMaxPixelSize: 320
                            ] as CFDictionary)
                        }
                    }
                }.value
            }
    }
}

extension ProjectStore {
    /// Such as 2026.10.08 · 龜老山展望台 · 307m. The name of the place needs the network and is left out without it.
    func captionDraft(for photo: Project.Photo) async -> String? {
        guard let url = url(of: photo) else { return nil }
        let zone = project.zoneOffset
        var file = photos.first { $0.url == url }
        if file?.captured == nil {
            file = await MediaFolder.readingPhotos([PhotoFile(url: url, location: photo.location ?? .init(folder: UUID(), path: url.lastPathComponent))], zone: zone).first
        }
        guard let file, file.captured != nil || file.place != nil else { return nil }
        let context = file.captured.map { clock.context(at: $0, place: file.place) }
        let place = context?.place ?? file.place
        var parts = [context?.date].compactMap { $0 }
        if let place, let name = await Self.name(of: place) { parts.append(name) }
        if let altitude = context?.altitude ?? place?.altitude { parts.append("\(Int(altitude.rounded()))m") }
        return parts.joined(separator: " · ")
    }

    private static func name(of place: Project.Place) async -> String? {
        guard let request = MKReverseGeocodingRequest(location: CLLocation(latitude: place.latitude, longitude: place.longitude)) else { return nil }
        return try? await request.mapItems.first?.name
    }
}

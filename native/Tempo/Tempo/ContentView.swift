import AppKit
import AVFoundation
import CoreMedia
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    private enum Mode: Hashable {
        case pick
        case board
        case comparison
        case editTrial
        case timeline
    }

    let store: ProjectStore
    let reviewer: Reviewer
    @Environment(\.undoManager) private var undoManager
    @State private var effects = RenderPlan.Effects()
    /// Mix settings under test. The song itself belongs to the project.
    @State private var mix = Soundtrack()
    @State private var mode = Mode.pick
    @State private var trialSelection: TrialSelection?
    @State private var export = ExportController()

    @State private var showingImporter = false
    @State private var selection: Set<MediaFile> = []
    @State private var importError: String?
    @State private var editingMusic = false

    private var soundtrack: Binding<Soundtrack> {
        Binding {
            var value = mix
            value.url = store.songURL
            return value
        } set: { value in
            mix = value
        }
    }

    var body: some View {
        let folder = store.folder
        let files = store.files
        let catalog = store.catalog
        let soundtrack = self.soundtrack
        let selectedFiles = files.filter(selection.contains)
        // With nothing selected, playback follows the storyboard, so cuts land on the beat.
        let onBoard = catalog.shots.compactMap { shot in
            catalog.clip(ofCard: shot.card)?.file.map { TimelineShot(file: $0, trim: shot.trim) }
        }
        let played = selectedFiles.isEmpty ? onBoard : selectedFiles.map { file in
            TimelineShot(file: file, trim: catalog.shots.first { $0.source.path == file.relativePath }?.trim)
        }
        Group {
            if mode == .pick || mode == .board, folder != nil, store.isReady, !files.isEmpty {
                WorkspaceView(reviewer: reviewer, soundtrack: soundtrack.wrappedValue, effects: effects) { editingMusic = true }
            } else {
                trialViews(folder, files, catalog, soundtrack, selectedFiles, onBoard, played)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if export.status != .idle {
                ExportStatusView(export: export)
            }
        }
        .navigationTitle(folder?.lastPathComponent ?? "Tempo")
        .toolbar {
            Picker("模式", selection: $mode) {
                Text("挑片").tag(Mode.pick)
                Text("故事板").tag(Mode.board)
                Text("試剪").tag(Mode.editTrial)
                Text("連播").tag(Mode.timeline)
                Text("對照").tag(Mode.comparison)
            }
            .pickerStyle(.segmented)

            // A toolbar item that starts out empty never appears, so the condition stays out here.
            if store.isReady { SaveStatusView(store: store) }
            Button("開啟資料夾", systemImage: "folder") { showingImporter = true }
                .keyboardShortcut("o")
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.folder]) { result in
            switch result {
            case let .success(url):
                importError = nil
                Task { await store.open(url) }
            case let .failure(error):
                importError = error.localizedDescription
            }
        }
        .sheet(item: Binding(get: { store.recovery }, set: { _ in })) { recovery in
            RecoveryView(recovery: recovery, store: store)
        }
        .sheet(isPresented: $editingMusic) { MusicEditor(store: store) }
        .onChange(of: store.folder) {
            editingMusic = false
            selection = []
            effects = RenderPlan.Effects()
            mix = Soundtrack()
            trialSelection = nil
        }
        .onChange(of: mode) {
            if mode == .pick || mode == .board { reviewer.open(mode == .board ? .board : .pick) }
        }
        .onChange(of: reviewer.workspace) {
            if mode == .pick || mode == .board { mode = reviewer.workspace == .board ? .board : .pick }
        }
        .onChange(of: undoManager, initial: true) { store.undoManager = undoManager }
        .task { await store.reopenLast() }
    }

    /// The Phase 0 views, kept until the finished film is checked and exported from the storyboard.
    private func trialViews(_ folder: URL?, _ files: [MediaFile], _ catalog: Catalog, _ soundtrack: Binding<Soundtrack>,
                            _ selectedFiles: [MediaFile], _ onBoard: [TimelineShot], _ played: [TimelineShot]) -> some View {
        NavigationSplitView {
            Group {
                if mode == .editTrial, let folder {
                    List(catalog.clips.filter { $0.file != nil }) { clip in
                        TrialClipCard(folder: folder, clip: clip, selected: trialSelection?.segment == clip.id) {
                            trialSelection = TrialSelection(clip: clip, fraction: $0)
                        }
                    }
                    .id(folder)
                } else {
                    List(files, selection: $selection) { file in
                        Text(file.relativePath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file.relativePath)
                            .tag(file)
                    }
                }
            }
            .overlay {
                if store.opening {
                    ProgressView("正在讀取素材資料夾")
                } else if let error = store.error ?? importError {
                    ContentUnavailableView("無法開啟專案", systemImage: "exclamationmark.triangle",
                                           description: Text(error))
                } else if folder != nil && files.isEmpty {
                    ContentUnavailableView("沒有影片", systemImage: "film",
                                           description: Text("支援 MOV、MP4"))
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 290)
        } detail: {
            if mode == .editTrial, let folder, let trialSelection {
                let place = catalog.shots.firstIndex { catalog.clip(ofCard: $0.card)?.id == trialSelection.segment }
                TrialPreviewView(folder: folder, selection: trialSelection, trim: place.map { catalog.shots[$0].trim },
                                 sequence: place == nil ? onBoard + [TimelineShot(file: trialSelection.file)] : onBoard,
                                 position: place ?? onBoard.count, soundtrack: soundtrack, effects: $effects,
                                 setTrim: { trim in
                                     store.edit("調整取景", gesture: trialSelection.segment.uuidString) {
                                         $0.setTrim(trim, for: trialSelection.segment)
                                     }
                                 }, endTrim: store.endGesture)
                    .id(trialSelection.segment)
            } else if mode == .timeline, let folder, !played.isEmpty {
                TimelineView(folder: folder, shots: played, soundtrack: soundtrack,
                             effects: $effects, export: export) { editingMusic = true }
                    .id(ComparisonView.Request(folder: folder, files: played.map(\.file)))
            } else if mode == .comparison, let folder, !selectedFiles.isEmpty {
                ComparisonView(folder: folder, files: selectedFiles)
                    .id(ComparisonView.Request(folder: folder, files: selectedFiles))
            } else {
                ContentUnavailableView(
                    folder == nil ? "開啟素材資料夾" : "選取影片",
                    systemImage: folder == nil ? "folder" : "film",
                    description: folder != nil && mode != .editTrial ? Text("可選多部影片，依清單順序串接") : nil
                )
            }
        }
    }
}

@MainActor
@Observable
final class ExportController {
    typealias Operation = @Sendable (ExportSnapshot, URL, @escaping @Sendable (Double) -> Void) async throws -> Void

    enum Status: Equatable {
        case idle, exporting, cancelling, cancelled
        case failed(String)
        case completed(URL)
    }

    private(set) var status = Status.idle
    private(set) var progress = 0.0
    private(set) var startedAt: Date?
    var isRunning: Bool { status == .exporting || status == .cancelling }

    private let operation: Operation
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var requestID: UUID?

    init(operation: @escaping Operation = { snapshot, destination, progress in
        try await MP4Exporter.export(snapshot, to: destination, progress: progress)
    }) {
        self.operation = operation
    }

    deinit { task?.cancel() }

    @discardableResult
    func start(_ snapshot: ExportSnapshot, to destination: URL) -> Bool {
        guard !isRunning else { return false }
        let id = UUID()
        requestID = id
        status = .exporting
        startedAt = .now
        progress = 0
        task = Task { [weak self, operation] in
            let result: Status
            do {
                try await operation(snapshot, destination) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, self.requestID == id, self.status == .exporting, fraction.isFinite else { return }
                        self.progress = min(1, max(self.progress, fraction))
                    }
                }
                result = .completed(destination)
            } catch is CancellationError {
                result = .cancelled
            } catch {
                result = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
            }
            // A successful exporter has already published the file, even if cancellation arrived at the end.
            guard let self, self.requestID == id else { return }
            self.requestID = nil
            self.task = nil
            self.status = result
            if case .completed = result { self.progress = 1 }
        }
        return true
    }

    func cancel() {
        guard status == .exporting else { return }
        status = .cancelling
        task?.cancel()
    }

    func dismiss() {
        guard !isRunning else { return }
        status = .idle
    }
}

private struct SaveStatusView: View {
    let store: ProjectStore

    var body: some View {
        Group {
            switch store.saveState {
            case .saved:
                Label("已儲存", systemImage: "checkmark").foregroundStyle(.secondary)
            case .pending:
                Label("儲存中…", systemImage: "ellipsis").foregroundStyle(.secondary)
            case .failed(let message):
                Menu {
                    Text(message)
                    Button("再試一次") { Task { await store.flush() } }
                    Button("放棄修改，重新載入檔案", role: .destructive) { Task { await store.reload() } }
                } label: {
                    Label("未儲存", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .help(message)
            }
        }
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 8)
    }
}

private struct RecoveryView: View {
    let recovery: ProjectStore.Recovery
    let store: ProjectStore
    @State private var chosen: ProjectDisk.Candidate.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("選擇要還原的版本", systemImage: "clock.arrow.circlepath").font(.headline)
            Text(recovery.reason + "原本的專案檔會改名保留，素材不受影響。").foregroundStyle(.secondary)
            if recovery.candidates.isEmpty {
                Text("沒有可用的備份。")
            } else {
                List(recovery.candidates, selection: $chosen) { candidate in
                    HStack {
                        Text(candidate.date, format: .dateTime.year().month().day().hour().minute().second())
                        Spacer()
                        Text("留用 \(candidate.project.cards.count) 段").foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                }
                .frame(height: 180)
            }
            HStack {
                Button("建立新專案", role: .destructive) { Task { await store.recover(with: nil) } }
                Spacer()
                Button("還原") {
                    guard let candidate = recovery.candidates.first(where: { $0.id == chosen }) else { return }
                    Task { await store.recover(with: candidate) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen == nil)
            }
        }
        .padding(20)
        .frame(width: 440)
        .interactiveDismissDisabled()
        .onAppear { chosen = recovery.candidates.first?.id }
    }
}

private struct ExportStatusView: View {
    let export: ExportController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                switch export.status {
                case .idle:
                    EmptyView()
                case .exporting, .cancelling:
                    ProgressView(value: export.progress) {
                        Text(export.status == .cancelling ? "正在取消匯出…" : "正在匯出 MP4")
                    }
                    Text(export.progress, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                    if let startedAt = export.startedAt {
                        Text(startedAt, style: .timer)
                            .monospacedDigit()
                            .accessibilityLabel("匯出耗時")
                    }
                    Button("取消") { export.cancel() }
                        .disabled(export.status == .cancelling)
                case .cancelled:
                    Label("已取消匯出", systemImage: "xmark.circle")
                case .failed(let message):
                    Label("匯出失敗。\(message)", systemImage: "exclamationmark.triangle")
                        .textSelection(.enabled)
                case .completed(let url):
                    Label("已匯出 \(url.lastPathComponent)", systemImage: "checkmark.circle")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(url.path)
                    Spacer()
                    Button("開啟") { NSWorkspace.shared.open(url) }
                    Button("在 Finder 顯示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                if !export.isRunning {
                    Button("關閉匯出狀態", systemImage: "xmark") { export.dismiss() }
                        .labelStyle(.iconOnly)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
        .background(.bar)
    }
}

private struct ComparisonView: View {
    struct Request: Hashable {
        let folder: URL
        let files: [MediaFile]
    }

    let folder: URL
    let files: [MediaFile]
    @State private var playback = ComparisonPlayback()
    @State private var scrubFrame: Double?
    @State private var metadataFile: MediaFile?

    var body: some View {
        Group {
            if let plan = playback.plan, let position = playback.position {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .top, spacing: 12) {
                            monitor("原檔", player: playback.originalPlayer,
                                    visible: playback.showingOriginal)
                            monitor("Rec.709 SDR 合成", player: playback.composedPlayer,
                                    visible: !playback.seeking)
                        }
                        if let error = playback.error {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                        controls(plan: plan, position: position)
                        timeDetails(position)
                        if playback.truncatedSources.contains(position.sourceID) {
                            Text("原檔有不連續區間，目前只預覽最長的連續區間")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(16)
                }
            } else if let error = playback.error {
                ContentUnavailableView("無法預覽影片", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                ProgressView("正在準備雙預覽")
            }
        }
        .task { await playback.load(folder: folder, files: files) }
        .onDisappear { playback.close() }
        .sheet(item: $metadataFile) { file in
            MetadataSheet(folder: folder, file: file)
        }
    }

    private func monitor(_ title: String, player: AVPlayer, visible: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Color.black
                .aspectRatio(16.0 / 9, contentMode: .fit)
                .overlay {
                    PlayerSurface(player: player)
                        .opacity(visible ? 1 : 0)
                    if !visible { ProgressView().controlSize(.small) }
                }
                .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity)
    }

    private func controls(plan: RenderPlan, position: ComparisonPlayback.Position) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    playback.togglePlay()
                } label: {
                    Label(playback.playing ? "暫停" : "播放",
                          systemImage: playback.playing ? "pause.fill" : "play.fill")
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(playback.seeking || scrubFrame != nil)

                Button { playback.step(-1) } label: {
                    Label("上一幀", systemImage: "backward.frame")
                        .labelStyle(.iconOnly)
                }
                .help("上一幀")
                .disabled(position.frame == 0 || scrubFrame != nil)

                Button { playback.step(1) } label: {
                    Label("下一幀", systemImage: "forward.frame")
                        .labelStyle(.iconOnly)
                }
                .help("下一幀")
                .disabled(position.frame == plan.frameCount - 1 || scrubFrame != nil)

                Slider(value: Binding(
                    get: { scrubFrame ?? Double(position.frame) },
                    set: { value in
                        if scrubFrame != nil { scrubFrame = value }
                        else { playback.seek(to: Int64(value)) }
                    }
                ), in: 0...Double(max(1, plan.frameCount - 1)), step: 1) { editing in
                    if editing {
                        scrubFrame = Double(playback.position?.frame ?? position.frame)
                        playback.pause()
                    } else if let value = scrubFrame {
                        scrubFrame = nil
                        playback.seek(to: Int64(value))
                    }
                }
                .accessibilityLabel("成片影格")
                .disabled(plan.frameCount < 2)

                Text("\(Int64(scrubFrame ?? Double(position.frame))) / \(plan.frameCount - 1)")
                    .monospacedDigit()
            }

            HStack {
                Button("標記對照點", systemImage: "bookmark") { playback.addMarker() }
                    .disabled(playback.playing || playback.seeking || scrubFrame != nil
                              || playback.markers.contains(where: { $0.id == position.frame }))
                Menu("跳回標記") {
                    ForEach(playback.markers) { marker in
                        Button("第 \(marker.id) 幀 · \(marker.position.sourceID)") {
                            playback.seek(to: marker.id)
                        }
                    }
                }
                .fixedSize()
                .disabled(playback.markers.isEmpty || scrubFrame != nil)

                Spacer()

                Button("中繼資料", systemImage: "info.circle") {
                    metadataFile = files.first { $0.relativePath == position.sourceID }
                }
            }
        }
    }

    private func timeDetails(_ position: ComparisonPlayback.Position) -> some View {
        let outputTime = RenderPlan.time(atFrame: position.frame)
        return VStack(alignment: .leading, spacing: 6) {
            LabeledContent("目前原檔", value: position.sourceID)
            LabeledContent("來源 PTS", value: position.samplePTS.map {
                "\($0.value) · timebase 1/\($0.timescale) 秒"
            } ?? "無法取得")
            LabeledContent("計畫來源時間", value: "\(position.targetPlaybackTime.value) / \(position.targetPlaybackTime.timescale) 秒")
            LabeledContent("成片時間", value: "\(outputTime.value) / \(outputTime.timescale) 秒")
        }
        .monospacedDigit()
        .textSelection(.enabled)
    }
}

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    /// Shows HDR footage like the stills and the finished film, which are SDR.
    var standardRange = false
    /// A layer that outlives the view, for a film that has been prepared on it.
    var layer: AVPlayerLayer?

    func makeCoordinator() -> Bool { layer == nil }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(), layer = layer ?? AVPlayerLayer()
        layer.player = player
        layer.videoGravity = .resizeAspect
        if standardRange { layer.preferredDynamicRange = .standard }
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let layer = view.layer as? AVPlayerLayer, layer.player !== player else { return }
        layer.player = player
    }

    static func dismantleNSView(_ view: NSView, coordinator ownsLayer: Bool) {
        // A shared layer keeps its film for the next view.
        if ownsLayer { (view.layer as? AVPlayerLayer)?.player = nil }
    }
}

private struct MetadataSheet: View {
    @Environment(\.dismiss) private var dismiss
    let folder: URL
    let file: MediaFile
    @State private var metadata: MediaMetadata?
    @State private var error: String?

    var body: some View {
        VStack {
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding([.top, .horizontal], 16)
            Group {
                if let metadata {
                    MetadataView(title: file.relativePath, metadata: metadata)
                } else if let error {
                    ContentUnavailableView("無法讀取中繼資料", systemImage: "exclamationmark.triangle",
                                           description: Text(error))
                } else {
                    ProgressView("正在讀取中繼資料")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 560, height: 480)
        .task {
            let hasAccess = folder.startAccessingSecurityScopedResource()
            defer { if hasAccess { folder.stopAccessingSecurityScopedResource() } }
            do {
                let result = try await MediaMetadataReader.read(file.url)
                try Task.checkCancellation()
                metadata = result
            } catch where !Task.isCancelled {
                self.error = error.localizedDescription
            } catch {}
        }
    }
}

private struct MetadataView: View {
    let title: String
    let metadata: MediaMetadata

    private let unknown = "未知"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(title).font(.title2).textSelection(.enabled)

                if metadata.videos.isEmpty {
                    Text("沒有視訊軌").foregroundStyle(.secondary)
                }
                ForEach(metadata.videos, id: \.trackID) { track in
                    GroupBox("視訊軌 \(track.trackID)") {
                        rows {
                            LabeledContent("旋轉", value: orientationText(track.orientation))
                            LabeledContent("名義幀率", value: track.nominalFPS.map {
                                "\($0.formatted(.number.precision(.fractionLength(0...3)))) fps"
                            } ?? unknown)
                            LabeledContent("軌道時間基準", value: track.timeScale.map { "1 / \($0) 秒" } ?? unknown)
                            LabeledContent("最短影格時長", value: track.minimumFrameDuration.map(timeText) ?? unknown)
                            LabeledContent("VFR", value: track.cadence?.hasVariationBeyondTimebase == true
                                           ? "觀察到 PTS 間隔變動" : unknown)
                            LabeledContent("PTS 取樣", value: cadenceText(track.cadence))
                            if track.formats.isEmpty {
                                videoFormat(nil)
                            }
                            ForEach(track.formats.indices, id: \.self) { index in
                                Divider()
                                if track.formats.count > 1 { Text("格式 \(index + 1)").font(.headline) }
                                videoFormat(track.formats[index])
                            }
                        }
                    }
                }
                if metadata.audios.isEmpty {
                    Text("沒有音軌").foregroundStyle(.secondary)
                }
                ForEach(metadata.audios, id: \.trackID) { track in
                    GroupBox("音軌 \(track.trackID)") {
                        rows {
                            if track.formats.isEmpty {
                                audioFormat(nil)
                            }
                            ForEach(track.formats.indices, id: \.self) { index in
                                if track.formats.count > 1 { Text("格式 \(index + 1)").font(.headline) }
                                audioFormat(track.formats[index])
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private func rows<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(8)
            .textSelection(.enabled)
    }

    @ViewBuilder
    private func videoFormat(_ format: MediaMetadata.VideoFormat?) -> some View {
        LabeledContent("編碼", value: format?.codec ?? unknown)
        LabeledContent("編碼尺寸", value: format?.dimensions.map { "\($0.width) × \($0.height)" } ?? unknown)
        LabeledContent("位深", value: format?.bitDepth.map { "\($0) bit" } ?? unknown)
        LabeledContent("色彩原色", value: format?.colorPrimaries ?? unknown)
        LabeledContent("轉移函數", value: format?.transferFunction ?? unknown)
        LabeledContent("YCbCr 矩陣", value: format?.yCbCrMatrix ?? unknown)
        LabeledContent("色彩範圍", value: format?.fullRange.map { $0 ? "Full" : "Video" } ?? unknown)
        LabeledContent("Dolby Vision Profile", value: format?.dolbyVisionProfile.map(String.init) ?? unknown)
        LabeledContent("DV 相容性 ID", value: format?.dolbyVisionCompatibilityID.map(String.init) ?? unknown)
    }

    @ViewBuilder
    private func audioFormat(_ format: MediaMetadata.AudioFormat?) -> some View {
        LabeledContent("編碼", value: format?.codec ?? unknown)
        LabeledContent("聲道", value: format?.channelCount.map(String.init) ?? unknown)
        LabeledContent("取樣率", value: format?.sampleRate.map { "\($0.formatted()) Hz" } ?? unknown)
        LabeledContent("每聲道位深", value: format?.bitsPerChannel.map { "\($0) bit" } ?? unknown)
    }

    private func orientationText(_ orientation: MediaMetadata.Orientation?) -> String {
        guard let orientation else { return unknown }
        return "\(orientation.degrees)°\(orientation.mirrored ? "，水平鏡像" : "")"
    }

    private func timeText(_ time: CMTime) -> String {
        "\(time.value) / \(time.timescale) 秒"
    }

    private func cadenceText(_ cadence: MediaMetadata.Cadence?) -> String {
        guard let cadence else { return unknown }
        return "前 \(cadence.intervalCount) 個有效間隔，\(timeText(cadence.shortestInterval)) ～ \(timeText(cadence.longestInterval))"
    }
}

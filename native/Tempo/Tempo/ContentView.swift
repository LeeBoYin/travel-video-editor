import AppKit
import AVFoundation
import CoreMedia
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    let store: ProjectStore
    @Bindable var reviewer: Reviewer
    @Environment(\.undoManager) private var undoManager
    @State private var export = ExportController()
    @State private var checking: ExportCheck?

    private var isEditing: Bool { store.isReady && !store.project.sources.isEmpty }

    var body: some View {
        // Stacked rather than inset: the split views inside ignore safe areas, so a bar would cover them.
        VStack(spacing: 0) {
            if store.isReady, store.scanning || !store.missingFolders.isEmpty { FolderStatusView(store: store) }
            Group {
                if isEditing { WorkspaceView(reviewer: reviewer) } else { StartView(store: store).background(Theme.panel) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if export.status != .idle { ExportStatusView(export: export) }
            if reviewer.composer.state != .idle { ComposerStatusView(reviewer: reviewer) }
        }
        .navigationTitle(store.name ?? "Tempo")
        .toolbar { toolbar }
        .alert("無法完成", isPresented: Binding(get: { store.problem != nil }, set: { if !$0 { store.problem = nil } })) {
        } message: {
            Text(store.problem ?? "")
        }
        .sheet(item: Binding(get: { store.recovery }, set: { _ in })) { recovery in
            RecoveryView(recovery: recovery, store: store)
        }
        .sheet(item: $reviewer.sheet) { sheet in
            Group {
                switch sheet {
                case .brief: BriefView(store: store)
                case .footage: FootageView(store: store)
                case .note(let clip): NoteView(store: store, id: clip)
                case .photos(let slot): PhotoPicker(reviewer: reviewer, slot: slot)
                case .music(let target): MusicEditor(reviewer: reviewer, target: target)
                case .score(let group): ScoreView(reviewer: reviewer, id: group)
                case .names(let chapter): ChapterNames(store: store, id: chapter)
                case .divide(let chapters): DivideView(store: store, chosen: chapters)
                }
            }
            .background(Theme.panel)
        }
        .sheet(item: Binding(get: { store.splitter }, set: { store.splitter = $0 })) { splitter in
            TripSplitView(splitter: splitter) { url in Task { await store.open(url) } }.background(Theme.panel)
        }
        .sheet(item: Binding(get: { store.joiner }, set: { store.joiner = $0 })) { JoinView(joiner: $0).background(Theme.panel) }
        .sheet(item: $checking) { check in
            ExportCheckView(check: check) { save() }
        }
        .onChange(of: store.session) { reviewer.reset() }
        .onChange(of: store.added) {
            guard store.added > 0, store.project.brief == nil, reviewer.sheet == nil else { return }
            reviewer.sheet = .brief
        }
        .onChange(of: undoManager, initial: true) { store.undoManager = undoManager }
        .task {
            store.analyzer?.busy = { [film = reviewer.film, finder = reviewer.finder, export] in film.playing || finder.busy || export.isRunning }
            await store.reopenLast()
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("工作區", selection: Binding(get: { reviewer.workspace }, set: { reviewer.open($0) })) {
                ForEach(Reviewer.Workspace.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(!isEditing)
        }
        ToolbarItemGroup {
            // A toolbar item that starts out empty never appears, so the condition stays out here.
            if store.isReady { SaveStatusView(store: store) }
            Button("復原", systemImage: "arrow.uturn.backward") { undoManager?.undo() }
                .help("復原　⌘Z")
                .disabled(!isEditing)
            Menu("素材", systemImage: "folder") { ProjectMenu(store: store, reviewer: reviewer) }
                .disabled(!store.isReady)
            Button("匯出 MP4", systemImage: "square.and.arrow.up") { startExport() }
                .help("匯出 MP4")
                .disabled(!isEditing || export.isRunning || store.catalog.film.isEmpty)
            Button("快捷鍵", systemImage: "questionmark") { reviewer.help.toggle() }
                .help("目前工作區的快捷鍵　?")
                .disabled(!isEditing)
        }
    }

    // MARK: Export

    private func startExport() {
        reviewer.finishRefining()
        let check = ExportCheck(store)
        if check.isClear { save() } else { checking = check }
    }

    private func save() {
        guard !export.isRunning else { return }
        reviewer.film.pause()
        let snapshot = ExportSnapshot(access: store.holdings, shots: store.catalog.film.map(\.picture),
                                      soundtrack: store.soundtrack, effects: store.effects)
        let panel = NSSavePanel()
        let delegate = NewFilePanelDelegate(store: store)
        panel.delegate = delegate
        panel.title = "匯出 MP4"
        panel.prompt = "匯出"
        panel.message = "4K、60 fps。請選擇新的檔名，不會覆寫既有檔案。"
        panel.nameFieldStringValue = (store.name ?? "Tempo") + ".mp4"
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        guard withExtendedLifetime(delegate, { panel.runModal() }) == .OK, let destination = panel.url else { return }
        export.start(snapshot, to: destination)
    }
}

/// What the user should know before exporting. Nothing here stops them.
struct ExportCheck: Identifiable {
    let id = UUID()
    var missing = 0
    var short = 0
    var silent: [String] = []
    /// Chapters whose music stops before the pictures.
    var ends: [String] = []

    var isClear: Bool { missing == 0 && short == 0 && silent.isEmpty && ends.isEmpty }

    @MainActor init(_ store: ProjectStore) {
        let shots = store.catalog.shots
        missing = shots.count - store.catalog.film.count
        short = shots.filter { $0.status == .short }.count
        silent = store.project.musicGroups.flatMap(\.tracks).filter { store.url(of: $0) == nil }.map(\.name)
        for group in store.project.musicGroups {
            let frames = shots.filter { $0.group == group.id }.map(\.frames).reduce(0, +)
            guard let length = group.musicLength, frames * 1000 / 60 > length + 500 else { continue }
            ends.append("\(group.name) 少 \(((Int(frames) * 1000 / 60 - length) + 999) / 1000) 秒")
        }
    }
}

private struct ExportCheckView: View {
    let check: ExportCheck
    let export: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("匯出前看一下", systemImage: "exclamationmark.triangle").font(.headline)
            if check.missing > 0 { Text("\(check.missing) 段找不到檔案，會從成片略過。") }
            if check.short > 0 { Text("\(check.short) 段長度待調整，切點可能偏離拍子。") }
            if !check.silent.isEmpty { Text("找不到這些配樂，會沒有聲音：\(check.silent.joined(separator: "、"))") }
            ForEach(check.ends, id: \.self) { Text("配樂比畫面短：\($0)") }
            HStack {
                Spacer()
                Button("回去調整", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("照樣匯出") {
                    dismiss()
                    // The panel has to wait for the sheet to leave.
                    Task { export() }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440, alignment: .leading)
    }
}

/// Everything about where the footage comes from.
struct ProjectMenu: View {
    let store: ProjectStore
    let reviewer: Reviewer

    var body: some View {
        Button("加入素材資料夾…", systemImage: "folder.badge.plus") { ProjectPanels.addFolders(to: store) }.disabled(store.scanning)
        Button("加入活動記錄…", systemImage: "figure.hiking") { ProjectPanels.addActivities(to: store) }.disabled(store.scanning)
        Divider()
        Button("素材、時間與活動記錄…", systemImage: "clock") { reviewer.sheet = .footage }
        Button("影片方向…", systemImage: "scope") { reviewer.sheet = .brief }
        Button("重新建議章節", systemImage: "wand.and.stars") {
            if !store.suggestChapters() { store.problem = "目前的素材看不出可以分成幾章。" }
        }
        .disabled(store.project.sources.isEmpty)
    }
}

private struct SaveStatusView: View {
    @State private var confirmingReload = false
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
                    Button("另存副本…") {
                        guard let directory = NewProjects.choosePlace(near: store.url, for: 1) else { return }
                        Task {
                            do {
                                let copy = try await store.saveCopy(in: directory)
                                NSWorkspace.shared.activateFileViewerSelecting([copy])
                            } catch { store.problem = error.localizedDescription }
                        }
                    }
                    Button("放棄修改，重新載入檔案", role: .destructive) { confirmingReload = true }
                } label: {
                    Label("未儲存", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .help(message)
            }
        }
        .confirmationDialog("放棄尚未儲存的修改並重新載入專案？", isPresented: $confirmingReload, titleVisibility: .visible) {
            Button("放棄修改並重新載入", role: .destructive) { Task { await store.reload() } }
            Button("取消", role: .cancel) {}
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

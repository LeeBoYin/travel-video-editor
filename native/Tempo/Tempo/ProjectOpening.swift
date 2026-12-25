import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The panels that choose where a project is and which folders it uses.
@MainActor
enum ProjectPanels {
    static let type = UTType(exportedAs: "local.tempo.project", conformingTo: .package)

    static func create(in store: ProjectStore) {
        let panel = NSSavePanel()
        let delegate = NewFilePanelDelegate(store: store)
        panel.delegate = delegate
        panel.title = "新專案"
        panel.prompt = "建立"
        panel.message = "一部片一個專案檔。請放在素材資料夾以外的位置，素材不會被複製或更動。"
        panel.nameFieldStringValue = "未命名影片"
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        guard withExtendedLifetime(delegate, { panel.runModal() }) == .OK, let url = panel.url else { return }
        Task { await store.create(at: url) }
    }

    static func open(in store: ProjectStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [type]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await store.open(url) }
    }

    static func addFolders(to store: ProjectStore) {
        let urls = chooseFolders("可以一次選多個資料夾。Tempo 只讀取，不會更動素材。", prompt: "加入", several: true)
        guard !urls.isEmpty else { return }
        Task { await store.add(urls) }
    }

    static func addActivities(to store: ProjectStore) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = ActivityFile.types.sorted().compactMap { UTType(filenameExtension: $0) }
        panel.message = "選擇手錶或車錶匯出的 FIT、GPX、TCX 檔。只在這台 Mac 上讀取。"
        panel.prompt = "加入"
        guard panel.runModal() == .OK else { return }
        Task { await store.addActivities(panel.urls) }
    }

    static func splitTrips(in store: ProjectStore) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.folder] + ActivityFile.types.sorted().compactMap { UTType(filenameExtension: $0) }
        panel.message = "選擇一趟或好幾趟的素材資料夾，也可以一起選活動記錄。Tempo 會先建議怎麼分成幾部片，不會更動素材。"
        panel.prompt = "讀取"
        guard panel.runModal() == .OK else { return }
        store.splitTrips(in: panel.urls)
    }

    static func join(in store: ProjectStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [type]
        panel.allowsMultipleSelection = true
        panel.message = store.isReady ? "選擇要和目前專案合併的專案檔，可以選好幾個。" : "選擇兩個以上的專案檔。"
        panel.prompt = "選擇"
        guard panel.runModal() == .OK else { return }
        Task { await store.joinProjects(panel.urls) }
    }

    static func relink(_ folder: Project.Folder, in store: ProjectStore) {
        guard let url = chooseFolders("「\(folder.name)」現在在哪裡？", prompt: "指定", several: false).first else { return }
        Task { await store.relink(folder, to: url) }
    }

    private static func chooseFolders(_ message: String, prompt: String, several: Bool) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = several
        panel.message = message
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.urls : []
    }
}

struct ProjectCommands: View {
    let store: ProjectStore
    let reviewer: Reviewer

    var body: some View {
        Button("新專案…") { ProjectPanels.create(in: store) }.keyboardShortcut("n")
        Button("開啟專案…") { ProjectPanels.open(in: store) }.keyboardShortcut("o")
        Button("把大量素材分成幾部片…") { ProjectPanels.splitTrips(in: store) }
        Divider()
        Button("加入素材資料夾…") { ProjectPanels.addFolders(to: store) }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(!store.isReady || store.scanning)
        Divider()
        Button("拆成新專案…") { reviewer.sheet = .divide(reviewer.pickedChapters) }
            .disabled(!store.isReady || store.scanning || store.project.sources.isEmpty)
        Button("與其他專案合併…") { ProjectPanels.join(in: store) }.disabled(store.opening || store.scanning)
    }
}

/// Shown until the project has something to pick from.
struct StartView: View {
    let store: ProjectStore

    var body: some View {
        if store.opening || store.scanning {
            ProgressView("正在讀取素材").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.isReady {
            ContentUnavailableView {
                Label("加入素材資料夾", systemImage: "folder.badge.plus")
            } description: {
                Text(store.project.folders.isEmpty ? "可以加入多個資料夾，例如不同天或不同人拍的。支援 MOV、MP4。"
                     : "目前的資料夾裡沒有 MOV 或 MP4 影片。")
            } actions: {
                Button("加入素材資料夾…") { ProjectPanels.addFolders(to: store) }.buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView {
                Label(store.error == nil ? "開始一部影片" : "無法開啟專案",
                      systemImage: store.error == nil ? "film.stack" : "exclamationmark.triangle")
            } description: {
                if let error = store.error { Text(error) }
            } actions: {
                Button("新專案…") { ProjectPanels.create(in: store) }.buttonStyle(.borderedProminent)
                Button("開啟專案…") { ProjectPanels.open(in: store) }
                Button("把大量素材分成幾部片…") { ProjectPanels.splitTrips(in: store) }
            }
        }
    }
}

struct FolderStatusView: View {
    let store: ProjectStore

    var body: some View {
        let missing = store.missingFolders
        HStack {
            if store.scanning {
                ProgressView().controlSize(.small)
                Text("正在讀取素材資料夾")
            } else {
                Label("找不到素材資料夾「\(missing.map(\.name).joined(separator: "」「"))」", systemImage: "folder.badge.questionmark")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                Spacer()
                if missing.count == 1 {
                    Button("重新指定…") { ProjectPanels.relink(missing[0], in: store) }
                } else {
                    Menu("重新指定") {
                        ForEach(missing) { folder in
                            Button(folder.name) { ProjectPanels.relink(folder, in: store) }
                        }
                    }
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }
}

/// Never replaces a file, and never writes among the footage.
final class NewFilePanelDelegate: NSObject, NSOpenSavePanelDelegate {
    private let store: ProjectStore?

    init(store: ProjectStore?) { self.store = store }

    func panel(_ sender: Any, validate url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) == false else {
            throw CocoaError(.fileWriteFileExists, userInfo: [
                NSLocalizedDescriptionKey: "這個檔名已存在，請改用新的檔名。"
            ])
        }
        if let folder = MainActor.assumeIsolated({ store?.folder(containing: url) }) {
            throw CocoaError(.fileWriteNoPermission, userInfo: [
                NSLocalizedDescriptionKey: "「\(folder.name)」是素材資料夾，Tempo 不會寫入。請選擇其他位置。"
            ])
        }
    }
}

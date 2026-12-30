import SwiftUI

@main
struct TempoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // One window: two editors on one project file would overwrite each other.
        Window("Tempo", id: "main") {
            ContentView(store: delegate.store, reviewer: delegate.reviewer)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) { ProjectCommands(store: delegate.store, reviewer: delegate.reviewer) }
            CommandGroup(after: .pasteboard) {
                Button("尋找時刻…") { delegate.reviewer.startFinding() }
                    .keyboardShortcut("f")
                    .disabled(!delegate.store.isReady || delegate.store.project.sources.isEmpty)
            }
        }
        Settings { SettingsView(composer: delegate.reviewer.composer).preferredColorScheme(.dark) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = ProjectStore(analyzer: Analyzer())
    private(set) lazy var reviewer = Reviewer(store: store)

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.pathExtension == ProjectPanels.type.preferredFilenameExtension }) else { return }
        Task { await store.open(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        store.commitDraft()
        guard store.saveState != .saved else { return .terminateNow }
        Task {
            await store.flush()
            guard case .failed(let message) = store.saveState else {
                sender.reply(toApplicationShouldTerminate: store.saveState == .saved)
                return
            }
            let alert = NSAlert()
            alert.messageText = "專案尚未儲存"
            alert.informativeText = message
            alert.addButton(withTitle: "回到 Tempo")
            alert.addButton(withTitle: "放棄修改並結束").hasDestructiveAction = true
            sender.reply(toApplicationShouldTerminate: alert.runModal() == .alertSecondButtonReturn)
        }
        return .terminateLater
    }
}

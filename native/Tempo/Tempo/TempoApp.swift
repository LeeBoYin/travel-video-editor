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
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = ProjectStore()
    private(set) lazy var reviewer = Reviewer(store: store)

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard store.saveState != .saved else { return .terminateNow }
        Task {
            await store.flush()
            guard case .failed(let message) = store.saveState else {
                sender.reply(toApplicationShouldTerminate: true)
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

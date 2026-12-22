import SwiftUI

@main
struct TempoApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 900, height: 650)
    }
}

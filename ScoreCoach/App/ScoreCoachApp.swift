import SwiftUI

@main
struct ScoreCoachApp: App {
    @StateObject private var library = ScoreLibrary.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
        }
    }
}


import SwiftUI
import SwiftData

@main
struct FilmSlateApp: App {
    @StateObject private var timecodeEngine = TimecodeEngine()
    @StateObject private var clapDetector = ClapDetector()

    var body: some Scene {
        WindowGroup {
            SlateRootView(timecodeEngine: timecodeEngine, clapDetector: clapDetector)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
        }
        .modelContainer(for: TakeLogEntry.self)
    }
}

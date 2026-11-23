import SwiftUI

@main
struct TranscribatorApp: App {
    init() {
        AppSettings.migrateToAppGroup()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

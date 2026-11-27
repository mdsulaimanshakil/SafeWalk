import SwiftUI
import FirebaseCore

@main
struct SafeWalkApp: App {
    init() {
        FirebaseApp.configure()
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

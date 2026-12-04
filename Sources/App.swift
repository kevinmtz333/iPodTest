import SwiftUI

@main
struct MiPodApp: App {
    @StateObject private var library = Library()
    @StateObject private var player = Player()
    var body: some Scene {
        WindowGroup {
            PodView()
                .environmentObject(library)
                .environmentObject(player)
                .task { await library.scan() }
        }
    }
}

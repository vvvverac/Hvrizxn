import SwiftUI

@main
struct RemotePCApp: App {
    @StateObject private var session = RemoteSession()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(session)
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase) { phase in
                    session.scenePhaseChanged(phase)
                }
        }
    }
}

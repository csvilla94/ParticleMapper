import SwiftUI

@main
struct ParticleMapperStudioApp: App {
    @StateObject private var root = Root()

    var body: some Scene {
        WindowGroup("ParticleMapper Studio") {
            if let model = root.model {
                MainView()
                    .environmentObject(model)
                    .environmentObject(model.registry)
                    .frame(minWidth: 1100, minHeight: 700)
                    .preferredColorScheme(.dark)
            } else {
                Text(root.error ?? "Starting…").padding(40)
            }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Screen") { root.model?.addScreen() }.keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandMenu("Output") {
                Button("Blackout All") { root.model?.setGlobalBlackout(!(root.model?.isGlobalBlackout ?? false)) }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
            }
        }
    }
}

@MainActor
final class Root: ObservableObject {
    let model: AppModel?
    let error: String?
    /// Stops App Nap and timer throttling while Studio runs (it streams with the window hidden).
    private let activity: NSObjectProtocol

    init() {
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
                                                         reason: "Streaming to projectors")
        do {
            model = try AppModel()
            error = nil
        } catch {
            model = nil
            self.error = "ParticleMapper Studio could not start: \(error)"
        }
    }
}

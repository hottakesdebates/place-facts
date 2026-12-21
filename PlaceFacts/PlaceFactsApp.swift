import AppIntents
import MWDATCore
import SwiftUI

/// Holds the result of configuring Meta's SDK at launch, so the screen can show a failure.
enum SDKBoot {
    static var configError: String?
}

@main
struct PlaceFactsApp: App {
    @StateObject private var model = AppModel.shared

    init() {
        do {
            try Wearables.configure()
        } catch {
            SDKBoot.configError = "\(error)"
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.glasses)
                .environmentObject(model.conversation)
                .environmentObject(model.speaker)
                .onOpenURL { url in
                    // Only Meta AI's callbacks go to the SDK.
                    guard
                        let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                        components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
                    else { return }
                    Task { await model.glasses.handleCallback(url) }
                }
        }
    }
}

/// What the Action Button runs: the same as a double tap on the glasses. Starts a session if there is none.
struct AskAboutPlaceIntent: AppIntent {
    static var title: LocalizedStringResource = "What am I looking at?"
    static var description = IntentDescription("Talk to Claude through your glasses. Say nothing and it tells you what you are looking at.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.boot()
        AppModel.shared.tap()
        return .result()
    }
}

struct PlaceFactsShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskAboutPlaceIntent(),
            phrases: [
                "Ask \(.applicationName) what this is",
                "What am I looking at in \(.applicationName)",
            ],
            shortTitle: "What am I looking at?",
            systemImageName: "building.columns"
        )
    }
}

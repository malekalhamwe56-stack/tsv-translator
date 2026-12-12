import SwiftUI
import Translation

/// Holds the configuration that starts SwiftUI's translationTask.
@available(iOS 18.0, *)
@MainActor
final class AppleTranslator: ObservableObject {
    static let shared = AppleTranslator()
    @Published var config: TranslationSession.Configuration?

    func start() {
        if config == nil {
            config = TranslationSession.Configuration(source: Locale.Language(identifier: "en"),
                                                      target: Locale.Language(identifier: "ar"))
        } else {
            config?.invalidate()
        }
    }
}

@available(iOS 18.0, *)
struct AppleHost: View {
    @ObservedObject private var translator = AppleTranslator.shared

    var body: some View {
        PageView()
            .ignoresSafeArea(.container, edges: .bottom)
            .translationTask(translator.config) { session in
                await Runner.shared.appleWork(session)
            }
    }
}

import SwiftUI
import WebKit

@main
struct TSVTranslatorApp: App {
    var body: some Scene {
        WindowGroup {
            if #available(iOS 18.0, *) {
                AppleHost()
            } else {
                PageView().ignoresSafeArea(.container, edges: .bottom)
            }
        }
    }
}

struct PageView: UIViewRepresentable {
    func makeCoordinator() -> Bridge { Bridge() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let controller = config.userContentController
        controller.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "native")
        if let url = Bundle.main.url(forResource: "native", withExtension: "js", subdirectory: "Web"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        Runner.shared.web = web
        web.scrollView.keyboardDismissMode = .interactive
        if let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") {
            web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        return web
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}

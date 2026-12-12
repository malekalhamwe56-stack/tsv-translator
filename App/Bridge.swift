import UIKit
import WebKit

/// Everything the web page asks the phone to do.
@MainActor
final class Bridge: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    private let store = Store()
    private let claude = Claude()
    private var running: [UUID: Task<Void, Never>] = [:]
    private var exportURL: URL?
    private var exportFile: FileHandle?
    private var results: [Substring] = []
    private var originalFile: FileHandle?

    override init() {
        super.init()
        _ = Runner.shared
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String else {
            replyHandler(nil, "bad_request|")
            return
        }
        if op == "cancel" {
            running.values.forEach { $0.cancel() }
            replyHandler(true, nil)
            return
        }
        let id = UUID()
        running[id] = Task { @MainActor in
            do {
                replyHandler(try await self.handle(op, body), nil)
            } catch let error as ClaudeError {
                replyHandler(nil, "\(error.code)|\(error.message)")
            } catch is CancellationError {
                replyHandler(nil, "cancelled|")
            } catch {
                replyHandler(nil, "upstream_error|\(error.localizedDescription)")
            }
            self.running[id] = nil
            UIApplication.shared.isIdleTimerDisabled = !self.running.isEmpty
        }
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    private func handle(_ op: String, _ body: [String: Any]) async throws -> Any {
        let text: (String) -> String = { body[$0] as? String ?? "" }
        switch op {
        case "hasKey":
            return Keychain.read() != nil
        case "setKey":
            return Keychain.save(text("key"))
        case "complete":
            return try await claude.complete(Data(text("body").utf8))
        case "put":
            store.put(body["pairs"] as? [[Any]] ?? [])
            return true
        case "all":
            return try store.all(prefix: text("prefix"))
        case "batchCreate":
            let reply = try await claude.json("messages/batches", body: Data(text("body").utf8))
            return ["id": reply["id"] as? String ?? ""]
        case "batchStatus":
            let reply = try await claude.json("messages/batches/\(text("id"))")
            let counts = reply["request_counts"] as? [String: Int] ?? [:]
            let total = counts.values.reduce(0, +)
            return ["status": reply["processing_status"] as? String ?? "",
                    "done": total - (counts["processing"] ?? 0),
                    "total": total] as [String: Any]
        case "batchFetch":
            let reply = try await claude.json("messages/batches/\(text("id"))")
            guard let link = reply["results_url"] as? String else {
                throw ClaudeError(code: "upstream_error", message: "no results")
            }
            let data = try await claude.send(link)
            results = String(decoding: data, as: UTF8.self).split(separator: "\n")
            return results.count
        case "batchLines":
            let from = min(max(body["from"] as? Int ?? 0, 0), results.count)
            let to = min(from + (body["count"] as? Int ?? 0), results.count)
            return results[from..<to].map(String.init)
        case "origBegin":
            try originalFile?.close()
            let url = Runner.originals.appendingPathComponent((text("name") as NSString).lastPathComponent)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            originalFile = try FileHandle(forWritingTo: url)
            return true
        case "origChunk":
            if let data = Data(base64Encoded: text("data")) { try originalFile?.write(contentsOf: data) }
            return true
        case "origEnd":
            try originalFile?.close()
            originalFile = nil
            return true
        case "jobStart":
            let data = try JSONSerialization.data(withJSONObject: body["config"] ?? [:])
            return Runner.shared.start(try JSONDecoder().decode(Runner.Config.self, from: data))
        case "jobAdd":
            try Runner.shared.add(text("items"))
            return true
        case "jobRun":
            Runner.shared.run()
            return true
        case "jobStop":
            Runner.shared.stop()
            return true
        case "backup":
            return try Exporter.backup(for: text("name")) ?? ""
        case "jobState":
            return Runner.shared.state()
        case "fileBegin":
            let name = (text("name") as NSString).lastPathComponent
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            exportURL = url
            exportFile = try FileHandle(forWritingTo: url)
            return true
        case "fileChunk":
            if let data = Data(base64Encoded: text("data")) {
                try exportFile?.write(contentsOf: data)
            }
            return true
        case "fileEnd":
            try exportFile?.close()
            exportFile = nil
            guard let url = exportURL else { return false }
            return await share(url)
        default:
            throw ClaudeError(code: "bad_request", message: op)
        }
    }

    private func share(_ url: URL) async -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard var top = scenes.first?.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return false }
        while let next = top.presentedViewController { top = next }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            sheet.completionWithItemsHandler = { _, completed, _, _ in
                continuation.resume(returning: completed)
            }
            sheet.popoverPresentationController?.sourceView = top.view
            top.present(sheet, animated: true)
        }
    }
}

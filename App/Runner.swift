import UIKit
import WebKit
import BackgroundTasks
import Translation

/// Runs a translation job natively, so it keeps going when the app is in the
/// background, and writes the translated file to Files automatically.
@MainActor
final class Runner {
    static let shared = Runner()
    weak var web: WKWebView?

    struct Config: Codable, Sendable {
        var name: String
        var scope: String
        var textCol: Int
        var header: Bool
        var catCol: Int
        var skipCats: [String]
        var total: Int
        var mode: String?
    }

    private struct Item: Decodable {
        let body: String?
        let texts: [String]?
        let srcs: [String]
        let codes: [[String]]
    }

    nonisolated static var originals: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("originals", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private let store = Store()
    private let claude = Claude()
    private(set) var config: Config?
    private var items: [Item] = []
    private var next = 0
    private var done = 0
    private var fails = 0
    private var appleError: String?
    private var retry: [Item] = []
    private var target = 6
    private var streak = 0
    private var limited = 0
    private static let maxWorkers = 6
    private(set) var running = false
    private var stopping = false
    private var fatal: String?
    private var workers: [Task<Void, Never>] = []
    private var generation = 0
    private var exporting = false
    private var lastExport = Date()
    private var savedName: String?
    private var backgroundID: UIBackgroundTaskIdentifier = .invalid
    private var continued: AnyObject?

    private var dirty: Bool {
        get { UserDefaults.standard.bool(forKey: "dirty") }
        set { UserDefaults.standard.set(newValue, forKey: "dirty") }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: "config") {
            config = try? JSONDecoder().decode(Config.self, from: data)
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { _ in
            Task { @MainActor in Runner.shared.save() }
        }
        // A run that was cut off last time: write its file now.
        if dirty { save() }
    }

    // MARK: - Job

    func start(_ config: Config) -> Bool {
        guard !running else { return false }
        self.config = config
        UserDefaults.standard.set(try? JSONEncoder().encode(config), forKey: "config")
        items = []
        next = 0
        done = 0
        fails = 0
        retry = []
        target = Runner.maxWorkers
        streak = 0
        limited = 0
        fatal = nil
        stopping = false
        return true
    }

    func add(_ json: String) throws {
        items += try JSONDecoder().decode([Item].self, from: Data(json.utf8))
    }

    func run() {
        guard !running, config != nil, !items.isEmpty else { return }
        running = true
        if config?.mode == "apple" {
            // Apple's translator works only while the app is open, so no background request here.
            if #available(iOS 18.0, *) {
                AppleTranslator.shared.start()
                post(["state": "running"])
            } else {
                fatal = "apple_old"
                finish()
            }
            return
        }
        beginBackground()
        workers = (0..<Runner.maxWorkers).map { index in Task { await self.work(index) } }
        let all = workers
        Task {
            for worker in all { await worker.value }
            self.finish()
        }
        post(["state": "running"])
    }

    func stop() {
        guard running else { return }
        stopping = true
        workers.forEach { $0.cancel() }
    }

    func state() -> [String: Any] {
        var out: [String: Any] = ["running": running, "done": done, "total": config?.total ?? 0]
        if let savedName { out["saved"] = savedName }
        if let config { out["scope"] = config.scope; out["name"] = config.name }
        return out
    }

    private func take() -> Item? {
        if let item = retry.popLast() { return item }
        guard next < items.count else { return nil }
        next += 1
        return items[next - 1]
    }

    /// Up to six requests at once; fewer while the API account is being rate limited.
    private func work(_ index: Int) async {
        while !stopping, fatal == nil {
            if index >= target {
                if next >= items.count && retry.isEmpty { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                continue
            }
            guard let item = take() else { return }
            do {
                let seen = Seen()
                guard let body = item.body else { continue }
                _ = try await claude.stream(Data(body.utf8)) { line in
                    Runner.shared.apply(line, item: item, seen: seen)
                }
                flush()
                fails = 0
                limited = 0
                streak += 1
                if streak >= 8 && target < Runner.maxWorkers { target += 1; streak = 0 }
            } catch let error as ClaudeError {
                switch error.code {
                case "refused": continue
                case "rate_limited":
                    retry.append(item)
                    streak = 0
                    limited += 1
                    if target > 1 { target -= 1 }
                    if limited >= 30 { fatal = "rate_limited"; return }
                    post(["state": "running", "note": "limited"])
                    let wait = min(max(error.retryAfter ?? 15, 2), 60)
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                case "no_key", "not_granted", "billing": fatal = error.code
                default:
                    retry.insert(item, at: 0)
                    fails += 1
                    if fails >= 4 { fatal = "upstream_error" }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            } catch {
                if Task.isCancelled || stopping { return }
                retry.insert(item, at: 0)
                fails += 1
                if fails >= 4 { fatal = "upstream_error" }
            }
        }
    }

    private final class Seen { var numbers = Set<Int>() }
    private var pendingStore: [[Any]] = []
    private var pendingShown: [[String]] = []
    private var lastFlush = Date()

    /// One line of an answer, "NUMBER|translation", stored as soon as it arrives.
    private func apply(_ line: String, item: Item, seen: Seen) {
        guard let config, let bar = line.firstIndex(of: "|"),
              let n = Int(line[..<bar].trimmingCharacters(in: .whitespaces)),
              n >= 1, n <= item.srcs.count, !seen.numbers.contains(n) else { return }
        let raw = line[line.index(after: bar)...]
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "\t", with: " ")
        guard !raw.isEmpty, let ar = Runner.unmask(raw, item.codes[n - 1]) else { return }
        seen.numbers.insert(n)
        record(item.srcs[n - 1], ar)
    }

    private func record(_ src: String, _ ar: String) {
        guard let config else { return }
        pendingStore.append([config.scope + src, ar])
        pendingShown.append([src, ar])
        done += 1
        generation += 1
        updateContinued()
        if pendingStore.count >= 20 || Date().timeIntervalSince(lastFlush) > 0.7 { flush() }
    }

    private func flush() {
        lastFlush = Date()
        guard !pendingStore.isEmpty else { return }
        store.put(pendingStore)
        dirty = true
        post(["state": "running", "pairs": pendingShown])
        pendingStore = []
        pendingShown = []
        if Date().timeIntervalSince(lastExport) > 180 { save() }
    }

    // MARK: - Apple's on-device translator

    /// Called from SwiftUI's translationTask with a live session.
    @available(iOS 18.0, *)
    func appleWork(_ session: TranslationSession) async {
        guard running, config?.mode == "apple" else { return }
        appleError = nil
        post(["note": "apple_started"])
        do {
            try await session.prepareTranslation()
        } catch {
            appleError = error.localizedDescription
            fatal = "apple"
            finish()
            return
        }
        var badBatches = 0
        while !stopping, fatal == nil, let item = take() {
            guard let texts = item.texts else { continue }
            var requests: [TranslationSession.Request] = []
            var plans: [[(String, Bool)]] = []
            for (k, text) in texts.enumerated() {
                let parts = Runner.appleParts(text, item.codes[k])
                for (j, part) in parts.enumerated() where part.1 {
                    let core = part.0.trimmingCharacters(in: .whitespacesAndNewlines)
                    requests.append(TranslationSession.Request(sourceText: core, clientIdentifier: "\(k).\(j)"))
                }
                plans.append(parts)
            }
            do {
                var out: [String: String] = [:]
                do {
                    for response in try await session.translations(from: requests) {
                        if let id = response.clientIdentifier { out[id] = response.targetText }
                    }
                } catch where !stopping && UIApplication.shared.applicationState == .active {
                    // One bad piece can fail the whole group: try them one by one.
                    for request in requests {
                        guard !stopping, let id = request.clientIdentifier else { continue }
                        if let one = try? await session.translate(request.sourceText) { out[id] = one.targetText }
                    }
                    if out.isEmpty {
                        appleError = error.localizedDescription
                        badBatches += 1
                        if badBatches >= 3 { fatal = "apple" }
                        continue
                    }
                }
                badBatches = 0
                for (k, parts) in plans.enumerated() {
                    var result = ""
                    var complete = true
                    for (j, part) in parts.enumerated() {
                        guard part.1 else { result += part.0; continue }
                        guard let target = out["\(k).\(j)"] else { complete = false; break }
                        let lead = part.0.prefix { $0.isWhitespace }
                        let trail = String(part.0.reversed().prefix { $0.isWhitespace }.reversed())
                        result += lead + target + trail
                    }
                    if complete { record(item.srcs[k], result) }
                }
                flush()
            } catch {
                if stopping { break }
                if UIApplication.shared.applicationState != .active {
                    // iOS paused Apple's translator; carry on once the app is open again.
                    retry.append(item)
                    post(["state": "running", "note": "apple_wait"])
                    while UIApplication.shared.applicationState != .active && !stopping {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                    continue
                }
                appleError = error.localizedDescription
                fatal = "apple"
            }
        }
        finish()
    }

    /// Splits masked text into plain pieces (to translate) and game codes (kept as they are).
    static func appleParts(_ masked: String, _ codes: [String]) -> [(String, Bool)] {
        let ns = masked as NSString
        var parts: [(String, Bool)] = []
        var last = 0
        func text(_ s: String) {
            guard !s.isEmpty else { return }
            parts.append((s, s.range(of: "[A-Za-z]", options: .regularExpression) != nil))
        }
        for match in marker.matches(in: masked, range: NSRange(location: 0, length: ns.length)) {
            text(ns.substring(with: NSRange(location: last, length: match.range.location - last)))
            let k = Int(ns.substring(with: match.range(at: 1))) ?? 0
            parts.append((k >= 1 && k <= codes.count ? codes[k - 1] : ns.substring(with: match.range), false))
            last = match.range.location + match.range.length
        }
        text(ns.substring(from: last))
        return parts
    }

    private func finish() {
        flush()
        running = false
        workers = []
        items = []
        endContinued(success: fatal == nil && !stopping)
        var message: [String: Any] = ["state": stopping ? "stopped" : (fatal == nil ? "done" : "error")]
        if let fatal { message["code"] = fatal }
        if fatal == "apple", let appleError { message["detail"] = appleError }
        post(message)
        save()
    }

    // MARK: - Saving the file

    func save() {
        flush()
        guard !exporting, dirty, let config else {
            if !running && !exporting { endBackground() }
            return
        }
        exporting = true
        lastExport = Date()
        let startGeneration = generation
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "save") {
            UIApplication.shared.endBackgroundTask(task)
        }
        Task.detached(priority: .utility) {
            let result = Result { try Exporter.write(config) }
            await MainActor.run {
                let runner = Runner.shared
                runner.exporting = false
                if case .success(let url) = result {
                    runner.savedName = url.lastPathComponent
                    if runner.generation == startGeneration { runner.dirty = false }
                    runner.post(["saved": url.lastPathComponent])
                    if runner.dirty && !runner.running { runner.save() }
                }
                if !runner.running && !runner.exporting { runner.endBackground() }
                UIApplication.shared.endBackgroundTask(task)
            }
        }
    }

    // MARK: - Staying alive in the background

    private func beginBackground() {
        if backgroundID == .invalid {
            backgroundID = UIApplication.shared.beginBackgroundTask(withName: "translate") {
                Task { @MainActor in Runner.shared.backgroundExpired() }
            }
        }
        if #available(iOS 26.0, *) { startContinued() }
    }

    private func backgroundExpired() {
        // Without the iOS 26 progress task, iOS gives only a short while.
        if continued == nil && running {
            fatal = "background"
            stop()
            save()
        }
        endBackground()
    }

    private func endBackground() {
        if backgroundID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundID)
            backgroundID = .invalid
        }
    }

    @available(iOS 26.0, *)
    private func startContinued() {
        let id = (Bundle.main.bundleIdentifier ?? "tsv") + ".translate.run\(Int(Date().timeIntervalSince1970))"
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask, Runner.shared.running else {
                    task.setTaskCompleted(success: true)
                    return
                }
                Runner.shared.continued = task
                task.expirationHandler = {
                    Task { @MainActor in Runner.shared.continuedExpired() }
                }
                Runner.shared.updateContinued()
            }
        }
        guard ok else { post(["note": "bg_failed"]); return }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "ترجمة الملف", subtitle: "عم يبلّش…")
        request.strategy = .fail
        do { try BGTaskScheduler.shared.submit(request) } catch { post(["note": "bg_failed"]) }
    }

    private func continuedExpired() {
        fatal = "background"
        stop()
        save()
        endContinued(success: false)
    }

    private func updateContinued() {
        guard #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask, let config else { return }
        task.progress.totalUnitCount = Int64(config.total)
        task.progress.completedUnitCount = Int64(min(done, config.total))
        task.updateTitle("ترجمة الملف", subtitle: "\(done) من \(config.total)")
    }

    private func endContinued(success: Bool) {
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.setTaskCompleted(success: success)
        }
        continued = nil
    }

    // MARK: - Helpers

    private func post(_ message: [String: Any]) {
        guard let web, let data = try? JSONSerialization.data(withJSONObject: message),
              let json = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript("window.__native&&window.__native(\(json))", completionHandler: nil)
    }

    private static let marker = try! NSRegularExpression(pattern: "⟦\\s*([0-9٠-٩]+)\\s*⟧")

    /// Puts the game codes back; nil if any marker is missing, repeated or unknown.
    static func unmask(_ text: String, _ codes: [String]) -> String? {
        let ns = text as NSString
        var seen = Array(repeating: 0, count: codes.count)
        var out = ""
        var last = 0
        for match in marker.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let digits = ns.substring(with: match.range(at: 1)).unicodeScalars.map { scalar -> Character in
                if (0x0660...0x0669).contains(scalar.value), let ascii = UnicodeScalar(scalar.value - 0x0660 + 48) {
                    return Character(ascii)
                }
                return Character(scalar)
            }
            guard let k = Int(String(digits)), k >= 1, k <= codes.count else { return nil }
            seen[k - 1] += 1
            out += ns.substring(with: NSRange(location: last, length: match.range.location - last)) + codes[k - 1]
            last = match.range.location + match.range.length
        }
        out += ns.substring(from: last)
        guard seen.allSatisfy({ $0 == 1 }), !out.contains("⟦"), !out.contains("⟧") else { return nil }
        return out
    }
}

/// Rebuilds the original file with the text column translated. Every other
/// byte (ids, columns, line endings, untranslated rows) stays as it was.
enum Exporter {
    static func write(_ c: Runner.Config) throws -> URL {
        let original = Runner.originals.appendingPathComponent(c.name)
        var bytes = [UInt8](try Data(contentsOf: original))
        var utf16 = false
        var prefix: [UInt8] = []
        if bytes.starts(with: [0xFF, 0xFE]) {
            utf16 = true
            let text = String(data: Data(bytes.dropFirst(2)), encoding: .utf16LittleEndian) ?? ""
            bytes = Array(text.utf8)
        } else if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            prefix = [0xEF, 0xBB, 0xBF]
            bytes.removeFirst(3)
        }
        let translations = Store().map(prefix: c.scope)
        var out = prefix
        out.reserveCapacity(bytes.count * 2)
        for (i, line) in bytes.split(separator: 10, omittingEmptySubsequences: false).enumerated() {
            if i > 0 { out.append(10) }
            var body = line
            let cr = body.last == 13
            if cr { body = body.dropLast() }
            if let row = translate(body, index: i, c, translations) { out += row } else { out += body }
            if cr { out.append(13) }
        }
        var data = Data(out)
        if utf16 {
            data = Data([0xFF, 0xFE]) + (String(decoding: out, as: UTF8.self).data(using: .utf16LittleEndian) ?? Data())
        }
        var base = (c.name as NSString).deletingPathExtension
        if base.lowercased().hasSuffix(".tsv") { base = (base as NSString).deletingPathExtension }
        if base.hasSuffix("_ar") { base.removeLast(3) }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(base + "_ar.tsv")
        try data.write(to: url, options: .atomic)
        return url
    }

    private static func translate(_ line: ArraySlice<UInt8>, index: Int, _ c: Runner.Config,
                                  _ translations: [String: String]) -> [UInt8]? {
        if c.header && index == 0 { return nil }
        let cells = line.split(separator: 9, omittingEmptySubsequences: false)
        guard c.textCol < cells.count else { return nil }
        if c.catCol >= 0, c.catCol < cells.count,
           c.skipCats.contains(String(decoding: cells[c.catCol], as: UTF8.self)) { return nil }
        let raw = cells[c.textCol]
        let quoted = raw.count > 1 && raw.first == 34 && raw.last == 34
        var src = String(decoding: raw, as: UTF8.self)
        if quoted {
            src = String(decoding: raw.dropFirst().dropLast(), as: UTF8.self)
                .replacingOccurrences(of: "\"\"", with: "\"")
        }
        guard let ar = translations[src] else { return nil }
        let cell = quoted || ar.hasPrefix("\"") ? "\"" + ar.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : ar
        var row: [UInt8] = []
        for (k, part) in cells.enumerated() {
            if k > 0 { row.append(9) }
            if k == c.textCol { row += Array(cell.utf8) } else { row += part }
        }
        return row
    }
}

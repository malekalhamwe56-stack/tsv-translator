import Foundation
import Security

struct ClaudeError: Error {
    let code: String
    let message: String
    var retryAfter: Double? = nil
}

struct Claude {
    private let base = "https://api.anthropic.com/v1/"
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }()

    func send(_ path: String, body: Data? = nil, retries: Int = 3) async throws -> Data {
        guard let key = Keychain.read() else { throw ClaudeError(code: "no_key", message: "") }
        // The key only ever goes to api.anthropic.com.
        guard let url = URL(string: path.hasPrefix("https://") ? path : base + path),
              url.scheme == "https", url.host == "api.anthropic.com" else {
            throw ClaudeError(code: "upstream_error", message: "bad url")
        }
        var attempt = 0
        while true {
            var request = URLRequest(url: url)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let body {
                request.httpMethod = "POST"
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "content-type")
            }
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if status == 200 { return data }
            if (status == 429 || status == 529) && attempt < retries {
                attempt += 1
                let wait = Double(http?.value(forHTTPHeaderField: "retry-after") ?? "") ?? Double(attempt * 10)
                try await Task.sleep(nanoseconds: UInt64(min(wait, 60) * 1_000_000_000))
                continue
            }
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = (json?["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(status)"
            let code: String
            if status == 401 || status == 403 { code = "not_granted" }
            else if status == 429 || status == 529 { code = "rate_limited" }
            else if message.contains("credit balance") { code = "billing" }
            else { code = "upstream_error" }
            let after = Double(http?.value(forHTTPHeaderField: "retry-after") ?? "")
            throw ClaudeError(code: code, message: message, retryAfter: after)
        }
    }

    func json(_ path: String, body: Data? = nil, retries: Int = 3) async throws -> [String: Any] {
        let data = try await send(path, body: body, retries: retries)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaudeError(code: "upstream_error", message: "bad reply")
        }
        return object
    }

    func complete(_ body: Data) async throws -> [String: Any] {
        let (text, truncated) = try await reply(body)
        return ["text": text, "truncated": truncated]
    }

    /// Streams the answer and hands over each finished line as it arrives.
    /// Returns true when the answer was cut off by the length limit.
    func stream(_ body: Data, onLine: @escaping @MainActor (String) -> Void) async throws -> Bool {
        guard let key = Keychain.read() else { throw ClaudeError(code: "no_key", message: "") }
        guard var params = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw ClaudeError(code: "bad_request", message: "body")
        }
        params["stream"] = true
        var request = URLRequest(url: URL(string: base + "messages")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: params)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let (bytes, response) = try await session.bytes(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status != 200 {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = (json?["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(status)"
            let code: String
            if status == 401 || status == 403 { code = "not_granted" }
            else if status == 429 || status == 529 { code = "rate_limited" }
            else if message.contains("credit balance") { code = "billing" }
            else { code = "upstream_error" }
            throw ClaudeError(code: code, message: message,
                              retryAfter: Double(http?.value(forHTTPHeaderField: "retry-after") ?? ""))
        }
        var buffer = ""
        var stop: String?
        for try await line in bytes.lines {
            guard line.hasPrefix("data:"),
                  let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any]
            else { continue }
            switch event["type"] as? String {
            case "content_block_delta":
                guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                      let text = delta["text"] as? String else { continue }
                buffer += text
                while let newline = buffer.firstIndex(of: "\n") {
                    let done = String(buffer[..<newline])
                    buffer = String(buffer[buffer.index(after: newline)...])
                    await onLine(done)
                }
            case "message_delta":
                stop = (event["delta"] as? [String: Any])?["stop_reason"] as? String ?? stop
            case "error":
                let error = event["error"] as? [String: Any]
                let overloaded = error?["type"] as? String == "overloaded_error"
                throw ClaudeError(code: overloaded ? "rate_limited" : "upstream_error",
                                  message: error?["message"] as? String ?? "stream error")
            default:
                continue
            }
        }
        if stop == "refusal" { throw ClaudeError(code: "refused", message: "") }
        if stop != "max_tokens" && !buffer.isEmpty { await onLine(buffer) }
        return stop == "max_tokens"
    }

    func reply(_ body: Data, retries: Int = 3) async throws -> (String, Bool) {
        let reply = try await json("messages", body: body, retries: retries)
        let stop = reply["stop_reason"] as? String
        if stop == "refusal" { throw ClaudeError(code: "refused", message: "") }
        let blocks = reply["content"] as? [[String: Any]] ?? []
        let text = blocks.filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
        return (text, stop == "max_tokens")
    }
}

enum Keychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "anthropic-api-key"
    ]

    static func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// An empty value removes the key.
    static func save(_ value: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        if value.isEmpty { return true }
        var q = query
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}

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

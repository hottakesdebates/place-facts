import Foundation
import Security

/// The owner's Claude API key. It lives only in this phone's Keychain.
enum ClaudeKey {
    private static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "placefacts.claude",
        kSecAttrAccount as String: "api-key",
    ]

    static func looksValid(_ key: String) -> Bool {
        key.hasPrefix("sk-ant-") && key.count > 20 && !key.contains(where: { $0.isWhitespace })
    }

    static func save(_ key: String) -> Bool {
        delete()
        var item = base
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> String? {
        var query = base
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() {
        SecItemDelete(base as CFDictionary)
    }
}

struct ClaudeReply {
    let text: String
    /// Every block exactly as Claude sent it.
    let content: [[String: Any]]
    let stopReason: String
    let cents: Double
}

/// A Claude model with its price in dollars per million tokens.
struct ClaudeModel {
    let id: String
    let input: Double
    let output: Double

    /// Talks with the owner and looks at photos.
    static let talker = ClaudeModel(id: "claude-sonnet-5-5", input: 2, output: 10)
    /// Only shortens old conversations into notes.
    static let noteTaker = ClaudeModel(id: "claude-haiku-5-5", input: 0.10, output: 0.50)
}

enum ClaudeClient {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral // nothing cached on disk
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config)
    }()

    static func send(_ model: ClaudeModel, system: String, messages: [[String: Any]],
                     tools: [[String: Any]]) async throws -> ClaudeReply {
        guard let key = ClaudeKey.load() else { throw Problem("Add your Claude API key first. Tap Setup.") }
        var body: [String: Any] = [
            "model": model.id,
            "max_tokens": 4000,
            "output_config": ["effort": "low"],
            // Makes back and forth cheaper: the earlier conversation is reused for five minutes.
            "cache_control": ["type": "ephemeral"],
            "system": system,
            "messages": messages,
        ]
        if !tools.isEmpty { body["tools"] = tools }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Problem("I could not reach Claude. Check your internet signal and try again.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status == 200 else { throw Problem(plainError(status, json)) }
        let stopReason = json["stop_reason"] as? String ?? ""
        if stopReason == "refusal" {
            throw Problem("Claude chose not to answer that one. Try asking in a different way.")
        }

        let content = json["content"] as? [[String: Any]] ?? []
        let text = content
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let usage = json["usage"] as? [String: Any] ?? [:]
        func tokens(_ name: String) -> Double { Double(usage[name] as? Int ?? 0) }
        // Saving the conversation for reuse costs a quarter more. Reusing it costs a twentieth.
        let input = tokens("input_tokens") + tokens("cache_creation_input_tokens") * 1.25
            + tokens("cache_read_input_tokens") * 0.05
        let cents = (input * model.input + tokens("output_tokens") * model.output) / 10_000
        return ClaudeReply(text: text, content: content, stopReason: stopReason, cents: cents)
    }

    private static func plainError(_ status: Int, _ json: [String: Any]) -> String {
        let detail = (json["error"] as? [String: Any])?["message"] as? String ?? "no details"
        if detail.localizedCaseInsensitiveContains("credit balance") {
            return "Your Claude API account is out of credit. Add some in the Claude Console."
        }
        switch status {
        case 401:
            return "Claude did not accept the API key. Tap Setup and paste it again."
        case 429:
            return "Claude says too many questions at once, or a spending limit was reached. Wait a minute and try again."
        case 500...599:
            return "Claude is busy right now. Try again in a minute."
        default:
            return "Claude returned error \(status): \(detail)"
        }
    }
}

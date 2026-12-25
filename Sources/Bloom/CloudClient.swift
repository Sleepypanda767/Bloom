import Foundation

struct CloudToolCall {
    let id: String?
    let name: String
    let args: [String: Any]
}

enum CloudTurnResult {
    case ok(
        calls: [CloudToolCall],
        text: String,
        rawAssistantMessage: Any?,
        modelUsed: String,
        promptTokens: Int,
        outputTokens: Int
    )
    case rateLimited
    case failed(String)
}

/// Provider-agnostic cloud dispatcher supporting Google, OpenAI, OpenRouter, Anthropic, and Custom endpoints.
enum CloudClient {
    /// Recursively converts Gemini-style uppercase JSON Schema types ("OBJECT", "STRING", ...) to lowercase.
    static func normalizeSchema(_ node: Any) -> Any {
        if let dict = node as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                if k == "type", let str = v as? String {
                    out[k] = str.lowercased()
                } else {
                    out[k] = normalizeSchema(v)
                }
            }
            return out
        }
        if let arr = node as? [Any] {
            return arr.map { normalizeSchema($0) }
        }
        return node
    }

    /// Converts Gemini functionDeclarations into OpenAI chat completions `tools` array.
    static func openAITools(from declarations: [[String: Any]]) -> [[String: Any]] {
        declarations.compactMap { decl in
            guard let name = decl["name"] as? String else { return nil }
            let description = decl["description"] as? String ?? ""
            let params = decl["parameters"].map { normalizeSchema($0) } ?? ["type": "object", "properties": [:]]
            return [
                "type": "function",
                "function": [
                    "name": name,
                    "description": description,
                    "parameters": params
                ]
            ]
        }
    }

    /// Converts Gemini functionDeclarations into Anthropic `tools` array (`input_schema`).
    static func anthropicTools(from declarations: [[String: Any]]) -> [[String: Any]] {
        declarations.compactMap { decl in
            guard let name = decl["name"] as? String else { return nil }
            let description = decl["description"] as? String ?? ""
            let schema = decl["parameters"].map { normalizeSchema($0) } ?? ["type": "object", "properties": [:]]
            return [
                "name": name,
                "description": description,
                "input_schema": schema
            ]
        }
    }

    static func sendTurn(
        provider: CloudProvider,
        baseURL: String,
        model: String,
        apiKey overrideAPIKey: String? = nil,
        systemInstruction: String,
        declarations: [[String: Any]],
        geminiContents: [[String: Any]],
        googleModelWaterfall: [String]
    ) async -> CloudTurnResult {
        // Read Keychain data (kSecReturnData) ONLY right before sending an actual cloud HTTP request.
        guard let apiKey = overrideAPIKey ?? KeychainStore.readKeyInternal(for: provider.rawValue), !apiKey.isEmpty else {
            return .failed("API key not set for \(provider.title)")
        }
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBase = trimmedBase.isEmpty
            ? provider.defaultBaseURL
            : (trimmedBase.hasSuffix("/") ? String(trimmedBase.dropLast()) : trimmedBase)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)

        switch provider {
        case .google:
            let models: [String]
            if !trimmedModel.isEmpty {
                models = [trimmedModel]
            } else {
                models = googleModelWaterfall.isEmpty ? [provider.suggestedModel] : googleModelWaterfall
            }
            return await callGoogle(
                baseURL: effectiveBase,
                models: models,
                apiKey: apiKey,
                systemInstruction: systemInstruction,
                declarations: declarations,
                contents: geminiContents
            )

        case .openai, .openrouter, .custom:
            let chosenModel = trimmedModel.isEmpty ? provider.suggestedModel : trimmedModel
            return await callOpenAICompatible(
                baseURL: effectiveBase,
                model: chosenModel,
                apiKey: apiKey,
                systemInstruction: systemInstruction,
                declarations: declarations,
                geminiContents: geminiContents
            )

        case .anthropic:
            let chosenModel = trimmedModel.isEmpty ? provider.suggestedModel : trimmedModel
            return await callAnthropic(
                baseURL: effectiveBase,
                model: chosenModel,
                apiKey: apiKey,
                systemInstruction: systemInstruction,
                declarations: declarations,
                geminiContents: geminiContents
            )
        }
    }

    // MARK: - Google Gemini (x-goog-api-key header, full waterfall)

    private static let cloudSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 55
        config.waitsForConnectivity = true
        return URLSession(configuration: config)
    }()

    private static func performWithRetry(_ req: URLRequest) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        var attemptReq = req
        attemptReq.setValue("close", forHTTPHeaderField: "Connection")
        do {
            let (data, resp) = try await cloudSession.data(for: attemptReq)
            if let http = resp as? HTTPURLResponse, http.statusCode == 503 {
                try Task.checkCancellation()
                print("[Cloud] Transient HTTP 503 — retrying once after 1.0s")
                try await Task.sleep(for: .seconds(1))
                try Task.checkCancellation()
                return try await cloudSession.data(for: attemptReq)
            }
            return (data, resp)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw urlErr
        } catch let urlErr as URLError where urlErr.code == .networkConnectionLost || urlErr.code == .timedOut {
            try Task.checkCancellation()
            print("[Cloud] Transient \(urlErr.code.rawValue) — retrying once after 1.0s")
            try await Task.sleep(for: .seconds(1))
            try Task.checkCancellation()
            return try await cloudSession.data(for: attemptReq)
        }
    }

    private static func callGoogle(
        baseURL: String,
        models: [String],
        apiKey: String,
        systemInstruction: String,
        declarations: [[String: Any]],
        contents: [[String: Any]]
    ) async -> CloudTurnResult {
        var lastError = "Google request failed"
        var sawRateLimit = false

        for model in models {
            var genConfig: [String: Any] = ["temperature": 0.1]
            if model.lowercased().hasPrefix("gemini-2.5") {
                genConfig["thinkingConfig"] = ["thinkingBudget": 0]
            }
            let payload: [String: Any] = [
                "systemInstruction": ["parts": [["text": systemInstruction]]],
                "contents": contents,
                "tools": [["functionDeclarations": declarations]],
                "generationConfig": genConfig
            ]
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
                return .failed("Failed to serialize Google request")
            }

            let endpoint = "\(baseURL)/v1beta/models/\(model):generateContent"
            guard let url = URL(string: endpoint) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 45
            req.assumesHTTP3Capable = false
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            req.httpBody = body

            do {
                let (data, resp) = try await performWithRetry(req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if status == 429 {
                    sawRateLimit = true
                    lastError = "HTTP 429 on \(model)"
                    print("[Cloud] Google rate-limited (host=\(url.host ?? ""), model=\(model), bytes=\(body.count), status=429)")
                    continue
                }
                guard (200...299).contains(status),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    lastError = "HTTP \(status) on \(model)"
                    let errPreview = String(data: data, encoding: .utf8)?.prefix(200) ?? "<non-utf8>"
                    print("[Cloud] Google failed (host=\(url.host ?? ""), model=\(model), bytes=\(body.count), status=\(status), body=\(errPreview))")
                    continue
                }
                guard let candidates = json["candidates"] as? [[String: Any]],
                      let content = candidates.first?["content"] as? [String: Any],
                      let parts = content["parts"] as? [[String: Any]] else {
                    print("[Cloud] Google no candidate (host=\(url.host ?? ""), model=\(model), bytes=\(body.count), status=\(status))")
                    return .failed("No candidate returned by \(model)")
                }
                let calls: [CloudToolCall] = parts.compactMap { part in
                    guard let fc = part["functionCall"] as? [String: Any],
                          let name = fc["name"] as? String else { return nil }
                    return CloudToolCall(id: nil, name: name, args: fc["args"] as? [String: Any] ?? [:])
                }
                let text = parts.compactMap { $0["text"] as? String }.joined(separator: " ")
                let usage = json["usageMetadata"] as? [String: Any]
                let pTok = (usage?["promptTokenCount"] as? NSNumber)?.intValue ?? 0
                let oTok = (usage?["candidatesTokenCount"] as? NSNumber)?.intValue ?? 0
                return .ok(calls: calls, text: text, rawAssistantMessage: content, modelUsed: model, promptTokens: pTok, outputTokens: oTok)
            } catch is CancellationError {
                return .failed("Cancelled")
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                return .failed("Cancelled")
            } catch {
                let nsErr = error as NSError
                lastError = "\(nsErr.domain)(\(nsErr.code)): \(error.localizedDescription)"
                print("[Cloud] Google failed (host=\(url.host ?? ""), model=\(model), bytes=\(body.count), error=\(lastError))")
            }
        }
        return sawRateLimit ? .rateLimited : .failed(lastError)
    }

    // MARK: - OpenAI / OpenRouter / Custom (Chat Completions)

    private static func callOpenAICompatible(
        baseURL: String,
        model: String,
        apiKey: String,
        systemInstruction: String,
        declarations: [[String: Any]],
        geminiContents: [[String: Any]]
    ) async -> CloudTurnResult {
        guard let url = URL(string: "\(baseURL)/chat/completions") else {
            return .failed("Invalid base URL: \(baseURL)")
        }

        var messages: [[String: Any]] = [["role": "system", "content": systemInstruction]]
        var callCounter = 0
        var lastCallIDs: [String] = []

        for item in geminiContents {
            let role = item["role"] as? String ?? "user"
            let parts = item["parts"] as? [[String: Any]] ?? []
            if role == "model" {
                let text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                var tcs: [[String: Any]] = []
                lastCallIDs = []
                for part in parts {
                    if let fc = part["functionCall"] as? [String: Any],
                       let name = fc["name"] as? String {
                        callCounter += 1
                        let cid = "call_\(callCounter)"
                        lastCallIDs.append(cid)
                        let argsData = (try? JSONSerialization.data(withJSONObject: fc["args"] ?? [:])) ?? Data("{}".utf8)
                        let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                        tcs.append(["id": cid, "type": "function", "function": ["name": name, "arguments": argsStr]])
                    }
                }
                var msg: [String: Any] = ["role": "assistant"]
                if !text.isEmpty { msg["content"] = text }
                if !tcs.isEmpty { msg["tool_calls"] = tcs }
                messages.append(msg)
            } else {
                let funcResponses = parts.compactMap { $0["functionResponse"] as? [String: Any] }
                if !funcResponses.isEmpty {
                    for (idx, fr) in funcResponses.enumerated() {
                        let cid = idx < lastCallIDs.count ? lastCallIDs[idx] : "call_\(idx + 1)"
                        let resObj = fr["response"] ?? [:]
                        let resData = (try? JSONSerialization.data(withJSONObject: resObj)) ?? Data("{}".utf8)
                        messages.append([
                            "role": "tool",
                            "tool_call_id": cid,
                            "content": String(data: resData, encoding: .utf8) ?? "{}"
                        ])
                    }
                }
                var contentBlocks: [[String: Any]] = []
                for part in parts {
                    if let t = part["text"] as? String, !t.isEmpty {
                        contentBlocks.append(["type": "text", "text": t])
                    } else if let inline = part["inlineData"] as? [String: Any],
                              let b64 = inline["data"] as? String {
                        let mime = inline["mimeType"] as? String ?? "image/jpeg"
                        contentBlocks.append([
                            "type": "image_url",
                            "image_url": ["url": "data:\(mime);base64,\(b64)"]
                        ])
                    }
                }
                if !contentBlocks.isEmpty {
                    messages.append(["role": "user", "content": contentBlocks])
                }
            }
        }

        let payload: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "messages": messages,
            "tools": openAITools(from: declarations)
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failed("Failed to serialize OpenAI-compatible request")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.assumesHTTP3Capable = false
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body

        do {
            let (data, resp) = try await performWithRetry(req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 429 { return .rateLimited }
            guard (200...299).contains(status),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any] else {
                return .failed("HTTP \(status) from \(model)")
            }
            let text = message["content"] as? String ?? ""
            var calls: [CloudToolCall] = []
            var geminiParts: [[String: Any]] = []
            if !text.isEmpty { geminiParts.append(["text": text]) }
            if let tcs = message["tool_calls"] as? [[String: Any]] {
                for tc in tcs {
                    guard let fn = tc["function"] as? [String: Any],
                          let name = fn["name"] as? String else { continue }
                    let rawArgs = fn["arguments"] as? String ?? "{}"
                    let parsedArgs = (try? JSONSerialization.jsonObject(with: Data(rawArgs.utf8)) as? [String: Any]) ?? [:]
                    calls.append(CloudToolCall(id: tc["id"] as? String, name: name, args: parsedArgs))
                    geminiParts.append(["functionCall": ["name": name, "args": parsedArgs]])
                }
            }
            let usage = json["usage"] as? [String: Any]
            let pTok = (usage?["prompt_tokens"] as? NSNumber)?.intValue ?? 0
            let oTok = (usage?["completion_tokens"] as? NSNumber)?.intValue ?? 0
            return .ok(calls: calls, text: text, rawAssistantMessage: ["role": "model", "parts": geminiParts], modelUsed: model, promptTokens: pTok, outputTokens: oTok)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Anthropic Messages API

    private static func callAnthropic(
        baseURL: String,
        model: String,
        apiKey: String,
        systemInstruction: String,
        declarations: [[String: Any]],
        geminiContents: [[String: Any]]
    ) async -> CloudTurnResult {
        guard let url = URL(string: "\(baseURL)/messages") else {
            return .failed("Invalid Anthropic base URL: \(baseURL)")
        }

        var messages: [[String: Any]] = []
        var callCounter = 0
        var lastToolIDs: [String] = []

        for item in geminiContents {
            let role = item["role"] as? String ?? "user"
            let parts = item["parts"] as? [[String: Any]] ?? []
            var blocks: [[String: Any]] = []

            if role == "model" {
                lastToolIDs = []
                for part in parts {
                    if let t = part["text"] as? String, !t.isEmpty {
                        blocks.append(["type": "text", "text": t])
                    } else if let fc = part["functionCall"] as? [String: Any],
                              let name = fc["name"] as? String {
                        callCounter += 1
                        let tid = "toolu_\(callCounter)"
                        lastToolIDs.append(tid)
                        blocks.append(["type": "tool_use", "id": tid, "name": name, "input": fc["args"] ?? [:]])
                    }
                }
                if !blocks.isEmpty { messages.append(["role": "assistant", "content": blocks]) }
            } else {
                var rIdx = 0
                for part in parts {
                    if let fr = part["functionResponse"] as? [String: Any] {
                        let tid = rIdx < lastToolIDs.count ? lastToolIDs[rIdx] : "toolu_\(rIdx + 1)"
                        rIdx += 1
                        let resData = (try? JSONSerialization.data(withJSONObject: fr["response"] ?? [:])) ?? Data("{}".utf8)
                        blocks.append([
                            "type": "tool_result",
                            "tool_use_id": tid,
                            "content": String(data: resData, encoding: .utf8) ?? "{}"
                        ])
                    } else if let t = part["text"] as? String, !t.isEmpty {
                        blocks.append(["type": "text", "text": t])
                    } else if let inline = part["inlineData"] as? [String: Any],
                              let b64 = inline["data"] as? String {
                        let mime = inline["mimeType"] as? String ?? "image/jpeg"
                        blocks.append([
                            "type": "image",
                            "source": ["type": "base64", "media_type": mime, "data": b64]
                        ])
                    }
                }
                if !blocks.isEmpty { messages.append(["role": "user", "content": blocks]) }
            }
        }

        let payload: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            "system": systemInstruction,
            "tools": anthropicTools(from: declarations),
            "messages": messages
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failed("Failed to serialize Anthropic request")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.assumesHTTP3Capable = false
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.httpBody = body

        do {
            let (data, resp) = try await performWithRetry(req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 429 { return .rateLimited }
            guard (200...299).contains(status),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let content = json["content"] as? [[String: Any]] else {
                return .failed("HTTP \(status) from Anthropic (\(model))")
            }
            var calls: [CloudToolCall] = []
            var textParts: [String] = []
            var geminiParts: [[String: Any]] = []
            for block in content {
                switch block["type"] as? String {
                case "text":
                    if let t = block["text"] as? String {
                        textParts.append(t)
                        geminiParts.append(["text": t])
                    }
                case "tool_use":
                    if let name = block["name"] as? String {
                        let args = block["input"] as? [String: Any] ?? [:]
                        calls.append(CloudToolCall(id: block["id"] as? String, name: name, args: args))
                        geminiParts.append(["functionCall": ["name": name, "args": args]])
                    }
                default:
                    break
                }
            }
            let usage = json["usage"] as? [String: Any]
            let pTok = (usage?["input_tokens"] as? NSNumber)?.intValue ?? 0
            let oTok = (usage?["output_tokens"] as? NSNumber)?.intValue ?? 0
            return .ok(calls: calls, text: textParts.joined(separator: " "), rawAssistantMessage: ["role": "model", "parts": geminiParts], modelUsed: model, promptTokens: pTok, outputTokens: oTok)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

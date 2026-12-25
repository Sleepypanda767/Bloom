import Foundation

/// App routing profiles configured in Bloom Control.
enum RoutingProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case fullyLocal = "fully_local"
    case hybrid = "hybrid"
    case fullAPIMCP = "full_api_mcp"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fullyLocal: return "Fully Local"
        case .hybrid: return "Hybrid"
        case .fullAPIMCP: return "Full API + MCP"
        }
    }

    var subtitle: String {
        switch self {
        case .fullyLocal: return "Private on-device routing. Zero cloud calls."
        case .hybrid: return "Local-first speed with cloud fallback when needed."
        case .fullAPIMCP: return "Continuous BYOK cloud turns with MCP servers."
        }
    }

    var specTag: String {
        switch self {
        case .fullyLocal: return "0 CLOUD CALLS"
        case .hybrid: return "LOCAL + BYOK"
        case .fullAPIMCP: return "SKYDIVE + MCP"
        }
    }

    var icon: String {
        switch self {
        case .fullyLocal: return "lock.shield"
        case .hybrid: return "bolt.horizontal.circle"
        case .fullAPIMCP: return "cloud"
        }
    }
}

/// Provider-agnostic Cloud BYOK options (no provider forced until user selects one).
enum CloudProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case anthropic
    case openai
    case openrouter
    case google
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .openrouter: return "OpenRouter"
        case .google: return "Google"
        case .custom: return "Custom"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .anthropic: return "https://api.anthropic.com/v1"
        case .openai: return "https://api.openai.com/v1"
        case .openrouter: return "https://openrouter.ai/api/v1"
        case .google: return "https://generativelanguage.googleapis.com"
        case .custom: return "http://127.0.0.1:1234/v1"
        }
    }

    var suggestedModel: String {
        switch self {
        case .anthropic: return "claude-sonnet-4"
        case .openai: return "gpt-4.1-mini"
        case .openrouter: return "openai/gpt-4.1-mini"
        case .google: return "gemini-3.5-flash-lite"
        case .custom: return "model-id"
        }
    }
}

enum MCPTransportType: String, Codable, CaseIterable, Identifiable, Sendable {
    case stdio
    case http

    var id: String { rawValue }

    static func infer(from commandOrURL: String) -> MCPTransportType {
        let lower = commandOrURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (lower.hasPrefix("http://") || lower.hasPrefix("https://")) ? .http : .stdio
    }
}

struct MCPServerEntry: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var transport: MCPTransportType
    var command: String
    var env: [String: String]
    var enabled: Bool

    init(
        id: UUID = UUID(),
        name: String,
        transport: MCPTransportType? = nil,
        command: String,
        env: [String: String] = [:],
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.transport = transport ?? MCPTransportType.infer(from: command)
        self.command = command
        self.env = env
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case id, name, transport, command, env, enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        self.name = try c.decode(String.self, forKey: .name)
        let cmd = try c.decode(String.self, forKey: .command)
        self.command = cmd
        self.transport = (try? c.decode(MCPTransportType.self, forKey: .transport)) ?? MCPTransportType.infer(from: cmd)
        self.env = (try? c.decode([String: String].self, forKey: .env)) ?? [:]
        self.enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
    }
}

enum BloomPaths {
    static var appSupportRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("Bloom", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var modelsDirectory: URL {
        let dir = appSupportRoot.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var configFileURL: URL {
        appSupportRoot.appendingPathComponent("config.json")
    }

    static var mcpFileURL: URL {
        appSupportRoot.appendingPathComponent("mcp.json")
    }

    static var legacyMCPFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".bloom_mcp.json")
    }
}

/// Universal backend + Bloom Control configuration stored strictly in
/// ~/Library/Application Support/Bloom/config.json (never inside Bloom.app).
struct ModelConfig: Sendable {
    static let defaultBaseURL = "http://127.0.0.1:1234/v1"
    static let defaultFallbackModelID = "qwen3-vl-8b-instruct-mlx"
    static let defaultTimeoutSeconds: TimeInterval = 20.0

    let baseURL: String
    let model: String?
    /// Strictly for explicit local server auth (BLOOM_API_KEY env var only) — never populated with Cloud BYOK keys.
    let localAPIKey: String?
    let timeoutSeconds: TimeInterval
    let routingProfile: RoutingProfile
    let cloudProvider: CloudProvider?
    let cloudBaseURL: String
    let cloudModel: String
    let providerModels: [String: String]
    let localModelFilePath: String?
    let localMMProjPath: String?

    struct DiskConfig: Codable, Sendable {
        var baseURL: String?
        var model: String?
        var timeoutSeconds: Double?
        var routingProfile: RoutingProfile?
        var cloudProvider: CloudProvider?
        var cloudBaseURL: String?
        var cloudModel: String?
        var providerModels: [String: String]?
        var localModelFilePath: String?
        var localMMProjPath: String?
    }

    private static let lock = NSLock()
    private static var _shared: ModelConfig = load()

    static var shared: ModelConfig {
        lock.lock()
        defer { lock.unlock() }
        return _shared
    }

    @discardableResult
    static func reload() -> ModelConfig {
        let fresh = load()
        lock.lock()
        _shared = fresh
        lock.unlock()
        return fresh
    }

    /// Lazy Keychain read — called only right before a cloud request is actually executed.
    static func cloudAPIKey(for provider: CloudProvider) -> String? {
        KeychainStore.readKeyInternal(for: provider.rawValue)
    }

    /// Lazy Keychain existence check — never exposes or caches key material.
    static func hasCloudAPIKey(for provider: CloudProvider) -> Bool {
        KeychainStore.hasKey(for: provider.rawValue)
    }

    static func loadDiskConfig() -> DiskConfig {
        if let data = try? Data(contentsOf: BloomPaths.configFileURL),
           let decoded = try? JSONDecoder().decode(DiskConfig.self, from: data) {
            return decoded
        }
        return DiskConfig()
    }

    static func update(_ mutate: (inout DiskConfig) -> Void) {
        var disk = loadDiskConfig()
        mutate(&disk)
        if let rawURL = disk.cloudBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines) {
            disk.cloudBaseURL = rawURL.isEmpty ? nil : (rawURL.hasSuffix("/") ? String(rawURL.dropLast()) : rawURL)
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(disk) {
            try? data.write(to: BloomPaths.configFileURL, options: [.atomic])
        }
        _ = reload()
    }

    static func loadMCPServers() -> [MCPServerEntry] {
        let fm = FileManager.default
        let primary = BloomPaths.mcpFileURL
        if let data = try? Data(contentsOf: primary),
           let decoded = try? JSONDecoder().decode([MCPServerEntry].self, from: data) {
            return decoded
        }
        // One-time migration from legacy ~/.bloom_mcp.json into Application Support/Bloom/mcp.json.
        if fm.fileExists(atPath: BloomPaths.legacyMCPFileURL.path),
           let data = try? Data(contentsOf: BloomPaths.legacyMCPFileURL),
           let decoded = try? JSONDecoder().decode([MCPServerEntry].self, from: data) {
            saveMCPServers(decoded)
            return decoded
        }
        return []
    }

    static func saveMCPServers(_ list: [MCPServerEntry]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(list) {
            try? data.write(to: BloomPaths.mcpFileURL, options: [.atomic])
        }
    }

    static func load() -> ModelConfig {
        let disk = loadDiskConfig()
        let env = ProcessInfo.processInfo.environment
        let rawBase = [env["BLOOM_BASE_URL"], disk.baseURL]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? defaultBaseURL
        let normalizedBase = rawBase.hasSuffix("/") ? String(rawBase.dropLast()) : rawBase
        let resolvedModel = [env["BLOOM_MODEL"], disk.model]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let localKey = env["BLOOM_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLocalKey = (localKey?.isEmpty == false) ? localKey : nil
        let provider = disk.cloudProvider
        let cleanCloudBase: String
        if let rawDiskCloudBase = disk.cloudBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDiskCloudBase.isEmpty {
            cleanCloudBase = rawDiskCloudBase.hasSuffix("/") ? String(rawDiskCloudBase.dropLast()) : rawDiskCloudBase
        } else {
            cleanCloudBase = provider?.defaultBaseURL ?? ""
        }
        let savedModels = disk.providerModels ?? [:]
        let resolvedCloudModel: String = {
            if let p = provider, let perProvider = savedModels[p.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines), !perProvider.isEmpty {
                if p == .google && perProvider == "gemini-2.5-flash" {
                    return "gemini-3.5-flash-lite"
                }
                return perProvider
            }
            if let legacy = disk.cloudModel?.trimmingCharacters(in: .whitespacesAndNewlines), !legacy.isEmpty {
                if provider == .google && legacy == "gemini-2.5-flash" {
                    return "gemini-3.5-flash-lite"
                }
                return legacy
            }
            return provider?.suggestedModel ?? ""
        }()
        // Migrate any saved UserDefaults cloud model still set to gemini-2.5-flash.
        if UserDefaults.standard.string(forKey: "CLOUD_MODEL") == "gemini-2.5-flash" {
            UserDefaults.standard.set("gemini-3.5-flash-lite", forKey: "CLOUD_MODEL")
        }
        let resolvedTimeout = max(3.0, min(disk.timeoutSeconds ?? defaultTimeoutSeconds, 120.0))

        return ModelConfig(
            baseURL: normalizedBase,
            model: resolvedModel,
            localAPIKey: resolvedLocalKey,
            timeoutSeconds: resolvedTimeout,
            routingProfile: disk.routingProfile ?? .hybrid,
            cloudProvider: provider,
            cloudBaseURL: cleanCloudBase,
            cloudModel: resolvedCloudModel,
            providerModels: savedModels,
            localModelFilePath: disk.localModelFilePath,
            localMMProjPath: disk.localMMProjPath
        )
    }

    var modelsURL: URL {
        URL(string: "\(baseURL)/models") ?? URL(string: "\(Self.defaultBaseURL)/models")!
    }

    var completionsURL: URL {
        URL(string: "\(baseURL)/chat/completions") ?? URL(string: "\(Self.defaultBaseURL)/chat/completions")!
    }

    var isLocalEndpoint: Bool {
        guard let host = URL(string: baseURL)?.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "0.0.0.0"
    }

    /// Attaches Authorization header ONLY when an explicit local server key (BLOOM_API_KEY) is set.
    func applyHeaders(to request: inout URLRequest) {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let localAPIKey, !localAPIKey.isEmpty {
            request.setValue("Bearer \(localAPIKey)", forHTTPHeaderField: "Authorization")
        }
    }

    private static let nonChatSubstrings = ["embed", "bge", "nomic", "e5", "rerank", "whisper", "tts", "parakeet"]
    private static let visionPreferredSubstrings = ["qwen3-vl", "qwen2.5-vl", "vl", "vision", "llava", "pixtral", "gemma-3"]

    static func filterChatModelIDs(from candidateIDs: [String]) -> [String] {
        candidateIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { id in
                !id.isEmpty && !nonChatSubstrings.contains(where: { id.lowercased().contains($0) })
            }
    }

    static func pickBestModelID(from candidateIDs: [String]) -> String? {
        let valid = filterChatModelIDs(from: candidateIDs)
        guard !valid.isEmpty else { return nil }
        for preferred in visionPreferredSubstrings {
            if let match = valid.first(where: { $0.lowercased().contains(preferred) }) { return match }
        }
        return valid.first
    }
}

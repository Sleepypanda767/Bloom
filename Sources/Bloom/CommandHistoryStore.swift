import Foundation
import Observation

enum CommandEngineBadge: String, Codable, CaseIterable, Identifiable, Sendable {
    case fastGrammar = "Fast"
    case localLLM = "Local LLM"
    case cloudAPI = "Cloud API"
    case hybrid = "Local → Cloud"
    case cloudMCP = "API + MCP"

    var id: String { rawValue }
    var label: String { rawValue }
}

enum CommandHistoryStatus: String, Codable, Sendable {
    case done
    case skipped
    case failed
}

struct CommandTraceStep: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var tool: String
    var summary: String
    var engine: String // "local", "cloud", "mcp", "fast"

    init(id: UUID = UUID(), tool: String, summary: String, engine: String) {
        self.id = id
        self.tool = tool
        self.summary = String(summary.prefix(120))
        self.engine = engine
    }
}

struct CommandHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var transcript: String
    var engine: CommandEngineBadge
    var providerLabel: String
    var mcpTools: [String]
    var steps: [CommandTraceStep]
    var status: CommandHistoryStatus
    var durationMs: Int
}

/// Persistent command history stored at ~/Library/Application Support/Bloom/history.json
/// (capped at the latest 200 entries, atomic writes).
@MainActor
@Observable
final class CommandHistoryStore {
    static let shared = CommandHistoryStore()

    private static let maxEntries = 200
    private static var historyFileURL: URL {
        BloomPaths.appSupportRoot.appendingPathComponent("history.json")
    }

    var entries: [CommandHistoryEntry] = []

    var latestEntry: CommandHistoryEntry? {
        entries.first
    }

    private init() {
        load()
    }

    func record(_ entry: CommandHistoryEntry) {
        var sanitized = entry
        sanitized.transcript = String(entry.transcript.prefix(240))
        sanitized.steps = entry.steps.map {
            CommandTraceStep(id: $0.id, tool: $0.tool, summary: String($0.summary.prefix(120)), engine: $0.engine)
        }
        entries.insert(sanitized, at: 0)
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
        save()
    }

    func delete(_ id: UUID) {
        entries.removeAll { $0.id == id }
        save()
    }

    func clearAll() {
        entries = []
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.historyFileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([CommandHistoryEntry].self, from: data) {
            entries = Array(decoded.prefix(Self.maxEntries))
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(entries) {
            try? data.write(to: Self.historyFileURL, options: [.atomic])
        }
    }
}

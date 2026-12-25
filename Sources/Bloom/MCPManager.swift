import Foundation
import MCP
import Observation
import System

enum MCPConnectionState: Equatable {
    case disconnected
    case connecting
    case connected(toolCount: Int)
    case failed(String)
}

struct MCPRegisteredTool {
    let namespacedName: String
    let serverID: UUID
    let serverName: String
    let originalName: String
    let description: String
    let inputSchema: [String: Any]
    let readOnlyHint: Bool?
    let destructiveHint: Bool?
}

/// Manages live Model Context Protocol (MCP) server connections over Stdio and Streamable HTTP.
@MainActor
@Observable
final class MCPManager {
    static let shared = MCPManager()

    var serverStates: [UUID: MCPConnectionState] = [:]
    var totalToolCount: Int = 0

    var connectedServerCount: Int {
        serverStates.values.filter {
            if case .connected = $0 { return true }
            return false
        }.count
    }

    private struct ActiveConnection {
        let entry: MCPServerEntry
        let client: Client
        let transport: any Transport
        let process: Process?
        let stdinPipe: Pipe?
        let stdoutPipe: Pipe?
        let stderrPipe: Pipe?
        var tools: [MCPRegisteredTool]
    }

    private var connections: [UUID: ActiveConnection] = [:]
    private var toolRegistry: [String: MCPRegisteredTool] = [:]
    private static let maxOutputChars = 12_000
    nonisolated private static let perCallTimeoutSeconds: Double = 30.0

    private init() {}

    func state(for serverID: UUID) -> MCPConnectionState {
        serverStates[serverID] ?? .disconnected
    }

    func toolInfo(for namespacedName: String) -> MCPRegisteredTool? {
        toolRegistry[namespacedName]
    }

    func isMCPTool(_ name: String) -> Bool {
        name.hasPrefix("mcp__") && toolRegistry[name] != nil
    }

    /// Exports all connected MCP tools as normalized declarations compatible with CloudClient.
    func exportedToolDeclarations() -> [[String: Any]] {
        toolRegistry.values
            .sorted { $0.namespacedName < $1.namespacedName }
            .map { tool in
                var schema = tool.inputSchema
                if schema["type"] == nil { schema["type"] = "object" }
                if schema["properties"] == nil { schema["properties"] = [String: Any]() }
                return [
                    "name": tool.namespacedName,
                    "description": "[\(tool.serverName)] \(tool.description)",
                    "parameters": schema
                ]
            }
    }

    func connectEnabledServersIfNeeded() async {
        let servers = ModelConfig.loadMCPServers().filter(\.enabled)
        for server in servers {
            if case .connected = state(for: server.id) { continue }
            if case .connecting = state(for: server.id) { continue }
            await connect(server: server)
        }
    }

    func reconnect(server: MCPServerEntry) async {
        await disconnect(serverID: server.id)
        if server.enabled {
            await connect(server: server)
        }
    }

    func connect(server: MCPServerEntry) async {
        await disconnect(serverID: server.id)
        guard server.enabled else {
            serverStates[server.id] = .disconnected
            return
        }

        serverStates[server.id] = .connecting
        let client = Client(name: "Bloom", version: "1.0.0")

        do {
            let transport: any Transport
            var spawnedProcess: Process?
            var stdinPipe: Pipe?
            var stdoutPipe: Pipe?
            var stderrPipe: Pipe?

            switch server.transport {
            case .stdio:
                let tokens = Self.tokenizeCommand(server.command)
                guard !tokens.isEmpty else {
                    serverStates[server.id] = .failed("Empty command")
                    return
                }
                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                stdinPipe = inPipe
                stdoutPipe = outPipe
                stderrPipe = errPipe

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = tokens
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                var env = ProcessInfo.processInfo.environment
                env["PATH"] = Self.enrichedPATH(existing: env["PATH"])
                for (k, v) in server.env {
                    env[k] = v
                }
                proc.environment = env

                // Drain stderr asynchronously so child buffers never stall and never mix into stdout.
                let serverLabel = server.name
                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if !data.isEmpty, let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
                        print("[MCP stderr:\(serverLabel)] \(line.prefix(300))")
                    }
                }

                try proc.run()
                spawnedProcess = proc

                let fdIn = FileDescriptor(rawValue: outPipe.fileHandleForReading.fileDescriptor)
                let fdOut = FileDescriptor(rawValue: inPipe.fileHandleForWriting.fileDescriptor)
                transport = StdioTransport(input: fdIn, output: fdOut)

            case .http:
                let trimmed = server.command.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = URL(string: trimmed),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else {
                    serverStates[server.id] = .failed("Invalid HTTP URL")
                    return
                }
                transport = HTTPClientTransport(endpoint: url)
            }

            _ = try await client.connect(transport: transport)

            // Discover all tools (paginated via cursor).
            var discovered: [Tool] = []
            var cursor: String? = nil
            repeat {
                let page = try await client.listTools(cursor: cursor)
                discovered.append(contentsOf: page.tools)
                cursor = page.nextCursor
            } while cursor != nil

            let serverSlug = Self.sanitizeSlug(server.name)
            var registered: [MCPRegisteredTool] = []
            for tool in discovered {
                let toolSlug = Self.sanitizeSlug(tool.name)
                let baseName = String("mcp__\(serverSlug)__\(toolSlug)".prefix(64))
                var uniqueName = baseName
                var suffix = 2
                while toolRegistry[uniqueName] != nil || registered.contains(where: { $0.namespacedName == uniqueName }) {
                    let sfx = "_\(suffix)"
                    uniqueName = String(baseName.prefix(64 - sfx.count)) + sfx
                    suffix += 1
                }

                let schemaDict = Self.jsonDict(from: tool.inputSchema)
                let info = MCPRegisteredTool(
                    namespacedName: uniqueName,
                    serverID: server.id,
                    serverName: server.name,
                    originalName: tool.name,
                    description: tool.description ?? "MCP tool",
                    inputSchema: schemaDict,
                    readOnlyHint: tool.annotations.readOnlyHint,
                    destructiveHint: tool.annotations.destructiveHint
                )
                registered.append(info)
            }

            let active = ActiveConnection(
                entry: server,
                client: client,
                transport: transport,
                process: spawnedProcess,
                stdinPipe: stdinPipe,
                stdoutPipe: stdoutPipe,
                stderrPipe: stderrPipe,
                tools: registered
            )
            connections[server.id] = active
            rebuildRegistry()
            serverStates[server.id] = .connected(toolCount: registered.count)
            print("[MCP] Connected '\(server.name)' (\(registered.count) tools)")
        } catch {
            serverStates[server.id] = .failed(error.localizedDescription)
            print("[MCP ERROR] Failed connecting '\(server.name)': \(error.localizedDescription)")
        }
    }

    func disconnect(serverID: UUID) async {
        guard let conn = connections.removeValue(forKey: serverID) else {
            serverStates[serverID] = .disconnected
            return
        }
        conn.stderrPipe?.fileHandleForReading.readabilityHandler = nil
        await conn.client.disconnect()
        if let proc = conn.process, proc.isRunning {
            proc.terminate()
        }
        rebuildRegistry()
        serverStates[serverID] = .disconnected
        print("[MCP] Disconnected '\(conn.entry.name)'")
    }

    func disconnectAll() {
        let active = Array(connections.values)
        connections.removeAll()
        toolRegistry.removeAll()
        totalToolCount = 0
        for conn in active {
            conn.stderrPipe?.fileHandleForReading.readabilityHandler = nil
            if let proc = conn.process, proc.isRunning {
                proc.terminate()
            }
            serverStates[conn.entry.id] = .disconnected
            Task {
                await conn.client.disconnect()
            }
        }
    }

    func callNamespacedTool(_ namespacedName: String, args: [String: Any]) async -> (text: String, isError: Bool) {
        guard let info = toolRegistry[namespacedName],
              let conn = connections[info.serverID] else {
            return ("ERROR: MCP tool '\(namespacedName)' is not connected", true)
        }

        let mcpArgs = Self.toMCPValueDict(args)
        let client = conn.client
        let origName = info.originalName

        do {
            let result = try await withThrowingTaskGroup(of: (content: [Tool.Content], isError: Bool?).self) { group in
                group.addTask {
                    try await client.callTool(name: origName, arguments: mcpArgs)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(Self.perCallTimeoutSeconds))
                    throw NSError(domain: "BloomMCP", code: -1001, userInfo: [
                        NSLocalizedDescriptionKey: "MCP call timed out after \(Int(Self.perCallTimeoutSeconds))s"
                    ])
                }
                guard let first = try await group.next() else {
                    throw NSError(domain: "BloomMCP", code: -1, userInfo: [NSLocalizedDescriptionKey: "No MCP response"])
                }
                group.cancelAll()
                return first
            }

            var chunks: [String] = []
            for item in result.content {
                switch item {
                case .text(let text, _, _):
                    chunks.append(text)
                case .image(_, let mimeType, _, _):
                    chunks.append("[image:\(mimeType)]")
                case .resource(let res, _, _):
                    if let txt = res.text {
                        chunks.append(txt)
                    } else {
                        chunks.append("[resource:\(res.uri)]")
                    }
                case .audio(_, let mimeType, _, _):
                    chunks.append("[audio:\(mimeType)]")
                case .resourceLink(let uri, _, _, _, _, _):
                    chunks.append("[resource_link:\(uri)]")
                @unknown default:
                    chunks.append("[content]")
                }
            }

            var joined = chunks.joined(separator: "\n")
            if joined.count > Self.maxOutputChars {
                joined = String(joined.prefix(Self.maxOutputChars)) + "\n[truncated]"
            }
            return (joined, result.isError == true)
        } catch {
            return ("ERROR: \(error.localizedDescription)", true)
        }
    }

    private func rebuildRegistry() {
        var map: [String: MCPRegisteredTool] = [:]
        for conn in connections.values {
            for tool in conn.tools {
                map[tool.namespacedName] = tool
            }
        }
        toolRegistry = map
        totalToolCount = map.count
    }

    // MARK: - Helpers

    private static func sanitizeSlug(_ raw: String) -> String {
        let lower = raw.lowercased()
        let chars = lower.map { ch -> Character in
            ch.isLetter || ch.isNumber ? ch : "_"
        }
        let collapsed = String(chars)
            .replacingOccurrences(of: #"_+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return collapsed.isEmpty ? "tool" : collapsed
    }

    private static func tokenizeCommand(_ command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character? = nil
        var escaped = false

        for ch in command {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && quote != "'" {
                escaped = true
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        // Expand leading ~/ in arguments so e.g. ~/Desktop resolves cleanly for stdio servers.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return tokens.map { tok in
            tok.hasPrefix("~/") ? (home + tok.dropFirst()) : tok
        }
    }

    private static func enrichedPATH(existing: String?) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var parts = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.bun/bin",
            "\(home)/.cargo/bin",
            "/usr/bin",
            "/bin"
        ]
        // Include latest nvm node bin if present.
        let nvmDir = URL(fileURLWithPath: "\(home)/.nvm/versions/node")
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmDir.path),
           let latest = versions.sorted().last {
            parts.insert("\(nvmDir.path)/\(latest)/bin", at: 0)
        }
        if let existing, !existing.isEmpty {
            parts.append(existing)
        }
        return parts.joined(separator: ":")
    }

    private static func jsonDict(from value: Value) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(value),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["type": "object", "properties": [String: Any]()]
        }
        return obj
    }

    private static func toMCPValueDict(_ dict: [String: Any]) -> [String: Value] {
        var out: [String: Value] = [:]
        for (k, v) in dict {
            out[k] = toMCPValue(v)
        }
        return out
    }

    private static func toMCPValue(_ any: Any) -> Value {
        switch any {
        case let s as String: return .string(s)
        case let b as Bool: return .bool(b)
        case let i as Int: return .int(i)
        case let d as Double: return .double(d)
        case let num as NSNumber:
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            return num.doubleValue.rounded() == num.doubleValue ? .int(num.intValue) : .double(num.doubleValue)
        case let arr as [Any]:
            return .array(arr.map { toMCPValue($0) })
        case let dict as [String: Any]:
            return .object(toMCPValueDict(dict))
        default:
            return .null
        }
    }
}

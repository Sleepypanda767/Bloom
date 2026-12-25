import Foundation

/// 6-clock per-step telemetry record written to ~/.bloom_telemetry.jsonl (zero secrets/text payloads).
struct StepTelemetry: Codable, Sendable {
    let timestamp: String
    let step: Int
    let brain: String        // "local" | "gemini" | "fast"
    let model: String
    let mode: String         // "Drive" | "Dry Run" | "Guide" | "Background"
    let tool: String
    let captureMs: Int
    let transportMs: Int
    let thinkMs: Int
    let deliverMs: Int
    let reactMs: Int
    let verifyMs: Int
    let screenChanged: Bool
    let axChanged: Bool
    let loopBlocked: Bool
    let totalMs: Int
}

enum TelemetryLogger {
    private static let fileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".bloom_telemetry.jsonl")
    private static let maxFileSizeBytes: UInt64 = 5 * 1024 * 1024
    private static let writeQueue = DispatchQueue(label: "com.bloom.telemetry", qos: .utility)

    private static let isoFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    static func record(
        step: Int,
        brain: String,
        model: String,
        mode: ExecutionMode,
        tool: String,
        captureMs: Int,
        transportMs: Int,
        thinkMs: Int,
        deliverMs: Int,
        reactMs: Int,
        verifyMs: Int,
        screenChanged: Bool,
        axChanged: Bool,
        loopBlocked: Bool
    ) {
        let safeTool = sanitizeIdentifier(tool)
        let safeModel = sanitizeIdentifier(model)
        let totalMs = captureMs + transportMs + thinkMs + deliverMs + reactMs + verifyMs
        let changed = screenChanged || axChanged

        let entry = StepTelemetry(
            timestamp: isoFormatter.string(from: Date()),
            step: step,
            brain: brain,
            model: safeModel,
            mode: mode.displayName,
            tool: safeTool,
            captureMs: max(0, captureMs),
            transportMs: max(0, transportMs),
            thinkMs: max(0, thinkMs),
            deliverMs: max(0, deliverMs),
            reactMs: max(0, reactMs),
            verifyMs: max(0, verifyMs),
            screenChanged: screenChanged,
            axChanged: axChanged,
            loopBlocked: loopBlocked,
            totalMs: max(0, totalMs)
        )

        print("[Telemetry] step=\(step) brain=\(brain) tool=\(safeTool) capture=\(entry.captureMs)ms think=\(entry.thinkMs)ms deliver=\(entry.deliverMs)ms react=\(entry.reactMs)ms verify=\(entry.verifyMs)ms changed=\(changed)\(loopBlocked ? " loopBlocked=true" : "") total=\(entry.totalMs)ms")

        writeQueue.async {
            appendJSONL(entry)
        }
    }

    /// Strips anything outside simple identifier/model characters so no user text or secrets can ever leak into telemetry.
    private static func sanitizeIdentifier(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-./:,+ "))
        let filtered = value.unicodeScalars.filter { allowed.contains($0) }
        return String(String.UnicodeScalarView(filtered)).prefix(64).description
    }

    private static func appendJSONL(_ entry: StepTelemetry) {
        let encoder = JSONEncoder()
        guard let jsonData = try? encoder.encode(entry),
              var line = String(data: jsonData, encoding: .utf8) else {
            return
        }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }

        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path),
           let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? UInt64,
           size > maxFileSizeBytes {
            try? Data().write(to: fileURL, options: .atomic)
        }

        if !fm.fileExists(atPath: fileURL.path) {
            try? lineData.write(to: fileURL, options: .atomic)
            return
        }

        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: lineData)
            } catch {
                // Ignore transient telemetry write errors.
            }
        }
    }
}

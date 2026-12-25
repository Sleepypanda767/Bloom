import Foundation
import Observation

enum LocalModelChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case qwen8B = "Qwen/Qwen3-VL-8B-Instruct-GGUF"
    case qwen4B = "Qwen/Qwen3-VL-4B-Instruct-GGUF"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .qwen8B: return "Qwen3-VL-8B"
        case .qwen4B: return "Qwen3-VL-4B"
        }
    }

    var sizeLabel: String {
        switch self {
        case .qwen8B: return "~5.7 GB · Q4"
        case .qwen4B: return "~3.0 GB · Q4"
        }
    }

    var requiredDiskGB: Double {
        switch self {
        case .qwen8B: return 7.5
        case .qwen4B: return 4.5
        }
    }

    var localFolder: URL {
        let slug = rawValue.replacingOccurrences(of: "/", with: "__")
        return BloomPaths.modelsDirectory.appendingPathComponent(slug, isDirectory: true)
    }

    static var recommended: LocalModelChoice {
        let sixteenGB: UInt64 = 16 * 1024 * 1024 * 1024
        return ProcessInfo.processInfo.physicalMemory >= sixteenGB ? .qwen8B : .qwen4B
    }
}

enum ModelDownloadStatus: Equatable {
    case idle
    case resolving
    case downloading(progress: Double, downloaded: Int64, total: Int64, speedMBps: Double)
    case paused(progress: Double, downloaded: Int64, total: Int64)
    case ready(sizeBytes: Int64)
    case failed(String)
}

/// Dedicated background URLSessionDownloadDelegate — completely off @MainActor.
private final class ModelDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var lastReportTime: CFAbsoluteTime = 0
    private var completion: ((Result<URL, Error>) -> Void)?
    private var progressHandler: ((Int64, Int64) -> Void)?

    func configure(
        progress: @escaping (Int64, Int64) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        lock.lock()
        self.lastReportTime = 0
        self.progressHandler = progress
        self.completion = completion
        lock.unlock()
    }

    func finishWithResult(_ result: Result<URL, Error>) {
        lock.lock()
        let cb = completion
        completion = nil
        progressHandler = nil
        lock.unlock()
        cb?(result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard now - lastReportTime >= 0.15, let handler = progressHandler else {
            lock.unlock()
            return
        }
        lastReportTime = now
        lock.unlock()
        handler(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let tempCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent("bloom_dl_\(UUID().uuidString).tmp")
        do {
            try? FileManager.default.removeItem(at: tempCopy)
            try FileManager.default.moveItem(at: location, to: tempCopy)
            finishWithResult(.success(tempCopy))
        } catch {
            finishWithResult(.failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            finishWithResult(.failure(error))
        }
    }
}

/// Manages off-MainActor Hugging Face downloads (weights + mmproj vision projector) into
/// ~/Library/Application Support/Bloom/Models/ and manages an optional local llama-server runtime.
@MainActor
@Observable
final class LocalModelManager {
    static let shared = LocalModelManager()

    var statuses: [LocalModelChoice: ModelDownloadStatus] = [:]
    var detectedRuntimeURL: String? = nil
    var detectedRuntimeName: String? = nil
    var detectedModels: [String] = []
    var discoveredLocalGGUFs: [URL] = []
    var runtimeNote: String? = nil

    var physicalRAMGB: Int {
        Int(round(Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)))
    }

    private struct HFEntry: Decodable {
        let type: String
        let path: String
        let size: Int64?
    }

    private var downloadTasks: [LocalModelChoice: Task<Void, Never>] = [:]
    private var activeURLTasks: [LocalModelChoice: URLSessionDownloadTask] = [:]
    private var resumeDataByChoice: [LocalModelChoice: Data] = [:]
    private var resumeFileIndexByChoice: [LocalModelChoice: Int] = [:]
    private var pausedChoices: Set<LocalModelChoice> = []
    private var managedServerProcess: Process?

    private init() {
        refreshStatuses()
        Task {
            await detectLocalRuntime()
            scanExistingLocalGGUFs()
        }
    }

    func status(for choice: LocalModelChoice) -> ModelDownloadStatus {
        statuses[choice] ?? .idle
    }

    func refreshStatuses() {
        for choice in LocalModelChoice.allCases {
            if case .downloading = statuses[choice] { continue }
            if case .paused = statuses[choice] { continue }
            let marker = choice.localFolder.appendingPathComponent(".complete")
            if FileManager.default.fileExists(atPath: marker.path) {
                statuses[choice] = .ready(sizeBytes: Self.folderSize(choice.localFolder))
            } else {
                statuses[choice] = .idle
            }
        }
    }

    func detectLocalRuntime() async {
        let configuredBase = ModelConfig.shared.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedConfigured = configuredBase.hasSuffix("/") ? String(configuredBase.dropLast()) : configuredBase
        let defaults: [(String, String)] = [
            ("http://127.0.0.1:1234/v1", "LM Studio"),
            ("http://127.0.0.1:11434/v1", "Ollama"),
            ("http://127.0.0.1:8080/v1", "llama-server"),
            ("http://127.0.0.1:18080/v1", "llama-server (managed)")
        ]
        // Always probe the user's configured ModelConfig.shared.baseURL first.
        let configuredLabel = defaults.first(where: { $0.0 == normalizedConfigured })?.1 ?? "Custom Local"
        var candidates: [(String, String)] = [(normalizedConfigured, configuredLabel)]
        for entry in defaults where entry.0 != normalizedConfigured {
            candidates.append(entry)
        }
        for (base, name) in candidates {
            guard let url = URL(string: "\(base)/models") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 1.2
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                detectedRuntimeURL = base
                detectedRuntimeName = name
                runtimeNote = nil
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let items = json["data"] as? [[String: Any]] {
                    let ids = items.compactMap { $0["id"] as? String }
                    detectedModels = ModelConfig.filterChatModelIDs(from: ids)
                } else {
                    detectedModels = []
                }
                return
            }
        }
        detectedRuntimeURL = nil
        detectedRuntimeName = nil
        detectedModels = []
        if LocalModelChoice.allCases.contains(where: { if case .ready = status(for: $0) { return true }; return false }) {
            runtimeNote = "Weights ready · install llama.cpp or open LM Studio to serve"
        }
    }

    private nonisolated static func enumerateGGUFs() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = [
            home.appendingPathComponent(".lmstudio/models", isDirectory: true),
            home.appendingPathComponent(".cache/lm-studio/models", isDirectory: true),
            BloomPaths.modelsDirectory
        ]
        var found: [URL] = []
        let fm = FileManager.default
        for root in roots {
            guard fm.fileExists(atPath: root.path),
                  let en = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for case let url as URL in en {
                let lower = url.lastPathComponent.lowercased()
                if url.pathExtension.lowercased() == "gguf" && !lower.contains("mmproj") {
                    found.append(url)
                }
            }
        }
        return Array(Set(found)).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func scanExistingLocalGGUFs() {
        Task.detached(priority: .utility) {
            let unique = Self.enumerateGGUFs()
            await MainActor.run {
                self.discoveredLocalGGUFs = unique
            }
        }
    }

    func applyLocalServer(baseURL: String, model: String?) {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        let chosenModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        ModelConfig.update {
            $0.baseURL = normalized.isEmpty ? ModelConfig.defaultBaseURL : normalized
            $0.model = (chosenModel?.isEmpty == false) ? chosenModel : nil
        }
        Task { await detectLocalRuntime() }
    }

    func selectCustomGGUF(url: URL) {
        let folder = url.deletingLastPathComponent()
        let siblings = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let mmproj = siblings.first {
            $0.pathExtension.lowercased() == "gguf" && $0.lastPathComponent.lowercased().contains("mmproj")
        }
        ModelConfig.update {
            $0.localModelFilePath = url.path
            $0.localMMProjPath = mmproj?.path
        }
        runtimeNote = "Selected \(url.lastPathComponent)"
        Task { await ensureLocalServerIfNeeded() }
    }

    static func fileSizeBytes(at url: URL) -> Int64 {
        fileSize(url)
    }

    func startDownload(_ choice: LocalModelChoice) {
        if let existing = downloadTasks[choice] {
            existing.cancel()
            downloadTasks[choice] = nil
        }

        // Real free disk-space pre-check before starting download.
        let requiredBytes = Int64(choice.requiredDiskGB * 1_073_741_824.0)
        let available = Self.availableDiskBytes(at: BloomPaths.modelsDirectory)
        if available > 0 && available < requiredBytes {
            statuses[choice] = .failed("Need \(String(format: "%.1f", choice.requiredDiskGB)) GB free disk space")
            return
        }

        pausedChoices.remove(choice)
        statuses[choice] = .resolving
        downloadTasks[choice] = Task { [weak self] in
            await self?.runDownload(choice)
        }
    }

    func pauseDownload(_ choice: LocalModelChoice) {
        pausedChoices.insert(choice)
        guard let urlTask = activeURLTasks[choice] else {
            downloadTasks[choice]?.cancel()
            downloadTasks[choice] = nil
            return
        }
        urlTask.cancel { [weak self] data in
            Task { @MainActor in
                guard let self else { return }
                if let data {
                    self.resumeDataByChoice[choice] = data
                }
                self.activeURLTasks[choice] = nil
                self.downloadTasks[choice]?.cancel()
                self.downloadTasks[choice] = nil
                if case .downloading(let p, let d, let t, _) = self.statuses[choice] {
                    self.statuses[choice] = .paused(progress: p, downloaded: d, total: t)
                }
            }
        }
    }

    func cancelDownload(_ choice: LocalModelChoice) {
        pausedChoices.remove(choice)
        activeURLTasks[choice]?.cancel()
        activeURLTasks[choice] = nil
        downloadTasks[choice]?.cancel()
        downloadTasks[choice] = nil
        resumeDataByChoice.removeValue(forKey: choice)
        resumeFileIndexByChoice.removeValue(forKey: choice)
        try? FileManager.default.removeItem(at: choice.localFolder)
        statuses[choice] = .idle
    }

    func deleteModel(_ choice: LocalModelChoice) {
        cancelDownload(choice)
        try? FileManager.default.removeItem(at: choice.localFolder)
        statuses[choice] = .idle
    }

    // MARK: - Managed Local llama-server Runtime

    func ensureLocalServerIfNeeded() async {
        await detectLocalRuntime()
        if detectedRuntimeURL != nil { return }

        let fm = FileManager.default
        let mainGGUF: URL
        let mmprojGGUF: URL?
        if let savedPath = ModelConfig.shared.localModelFilePath, fm.fileExists(atPath: savedPath) {
            mainGGUF = URL(fileURLWithPath: savedPath)
            if let savedMM = ModelConfig.shared.localMMProjPath, fm.fileExists(atPath: savedMM) {
                mmprojGGUF = URL(fileURLWithPath: savedMM)
            } else {
                let siblings = (try? fm.contentsOfDirectory(at: mainGGUF.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
                mmprojGGUF = siblings.first { $0.pathExtension.lowercased() == "gguf" && $0.lastPathComponent.lowercased().contains("mmproj") }
            }
        } else {
            guard let readyChoice = LocalModelChoice.allCases.first(where: {
                if case .ready = status(for: $0) { return true }
                return false
            }) else {
                return
            }
            let files = (try? fm.contentsOfDirectory(at: readyChoice.localFolder, includingPropertiesForKeys: nil)) ?? []
            guard let foundMain = files.first(where: { $0.pathExtension.lowercased() == "gguf" && !$0.lastPathComponent.lowercased().contains("mmproj") }) else {
                runtimeNote = "Weights ready · install llama.cpp or open LM Studio to serve"
                return
            }
            mainGGUF = foundMain
            mmprojGGUF = files.first { $0.pathExtension.lowercased() == "gguf" && $0.lastPathComponent.lowercased().contains("mmproj") }
        }

        let binaryCandidates: [String] = [
            Bundle.main.resourceURL?.appendingPathComponent("llama-server").path,
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server"
        ].compactMap { $0 }

        guard let serverBin = binaryCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            runtimeNote = "Weights ready · install llama.cpp or open LM Studio to serve"
            return
        }

        var args = ["--model", mainGGUF.path, "--host", "127.0.0.1", "--port", "18080"]
        if let mmprojGGUF {
            args += ["--mmproj", mmprojGGUF.path]
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            managedServerProcess = proc
            detectedRuntimeURL = "http://127.0.0.1:18080/v1"
            detectedRuntimeName = "llama-server (managed)"
            runtimeNote = nil
            ModelConfig.update { $0.baseURL = "http://127.0.0.1:18080/v1" }
        } catch {
            runtimeNote = "Failed to start llama-server: \(error.localizedDescription)"
        }
    }

    func stopManagedServer() {
        if let proc = managedServerProcess, proc.isRunning {
            proc.terminate()
        }
        managedServerProcess = nil
    }

    // MARK: - Download Pipeline (Main GGUF + Vision Projector mmproj)

    private func runDownload(_ choice: LocalModelChoice) async {
        let fm = FileManager.default
        let dest = choice.localFolder
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)

        guard let treeURL = URL(string: "https://huggingface.co/api/models/\(choice.rawValue)/tree/main") else {
            statuses[choice] = .failed("Invalid repository URL")
            return
        }

        do {
            var listReq = URLRequest(url: treeURL)
            listReq.timeoutInterval = 20
            let (data, resp) = try await URLSession.shared.data(for: listReq)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                statuses[choice] = .failed("Manifest unavailable")
                return
            }

            let entries = try JSONDecoder().decode([HFEntry].self, from: data)
            let ggufs = entries.filter { $0.type == "file" && $0.path.lowercased().hasSuffix(".gguf") }
            let jsons = entries.filter { $0.type == "file" && $0.path.lowercased().hasSuffix(".json") }

            let mainCandidates = ggufs.filter { !$0.path.lowercased().contains("mmproj") }
            let chosenMain = mainCandidates.first { $0.path.lowercased().contains("q4_k_m") }
                ?? mainCandidates.first

            let mmprojCandidates = ggufs.filter { $0.path.lowercased().contains("mmproj") }
            let chosenMMProj = mmprojCandidates.first { $0.path.lowercased().contains("f16") }
                ?? mmprojCandidates.first { $0.path.lowercased().contains("q8_0") }
                ?? mmprojCandidates.first

            var chosenFiles: [HFEntry] = []
            if let chosenMain { chosenFiles.append(chosenMain) }
            if let chosenMMProj { chosenFiles.append(chosenMMProj) }
            chosenFiles.append(contentsOf: jsons)

            guard chosenMain != nil else {
                statuses[choice] = .failed("No quantized GGUF weights found")
                return
            }

            let totalBytes = max(1, chosenFiles.reduce(Int64(0)) { $0 + ($1.size ?? 0) })
            var completedBytes: Int64 = 0
            let started = CFAbsoluteTimeGetCurrent()

            for (idx, file) in chosenFiles.enumerated() {
                if Task.isCancelled { return }
                let target = dest.appendingPathComponent(file.path)
                try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

                if let exp = file.size,
                   let attrs = try? fm.attributesOfItem(atPath: target.path),
                   let sz = attrs[.size] as? Int64, sz == exp {
                    completedBytes += sz
                    continue
                }

                let encPath = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
                guard let url = URL(string: "https://huggingface.co/\(choice.rawValue)/resolve/main/\(encPath)") else {
                    continue
                }

                let resumeData = (resumeFileIndexByChoice[choice] == idx) ? resumeDataByChoice[choice] : nil
                resumeFileIndexByChoice[choice] = idx
                resumeDataByChoice.removeValue(forKey: choice)

                let tempFile = try await downloadSingleFile(
                    choice: choice,
                    url: url,
                    resumeData: resumeData,
                    completedBefore: completedBytes,
                    totalAllFiles: totalBytes,
                    startedAt: started
                )
                try? fm.removeItem(at: target)
                try fm.moveItem(at: tempFile, to: target)
                completedBytes += (file.size ?? Self.fileSize(target))
            }

            resumeFileIndexByChoice.removeValue(forKey: choice)
            resumeDataByChoice.removeValue(forKey: choice)
            activeURLTasks.removeValue(forKey: choice)
            try "ok\n".write(to: dest.appendingPathComponent(".complete"), atomically: true, encoding: .utf8)
            statuses[choice] = .ready(sizeBytes: Self.folderSize(dest))
            await detectLocalRuntime()
        } catch {
            if pausedChoices.contains(choice) || Task.isCancelled { return }
            statuses[choice] = .failed(error.localizedDescription)
        }
    }

    private func downloadSingleFile(
        choice: LocalModelChoice,
        url: URL,
        resumeData: Data?,
        completedBefore: Int64,
        totalAllFiles: Int64,
        startedAt: CFAbsoluteTime
    ) async throws -> URL {
        let delegate = ModelDownloadDelegate()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 21600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        return try await withCheckedThrowingContinuation { continuation in
            delegate.configure(
                progress: { [weak self] written, _ in
                    let overallDone = completedBefore + written
                    let elapsed = max(0.1, CFAbsoluteTimeGetCurrent() - startedAt)
                    let speedMB = (Double(overallDone) / elapsed) / (1024.0 * 1024.0)
                    let frac = min(1.0, Double(overallDone) / Double(totalAllFiles))
                    Task { @MainActor in
                        guard let self, !self.pausedChoices.contains(choice) else { return }
                        self.statuses[choice] = .downloading(
                            progress: frac,
                            downloaded: overallDone,
                            total: totalAllFiles,
                            speedMBps: speedMB
                        )
                    }
                },
                completion: { result in
                    session.finishTasksAndInvalidate()
                    continuation.resume(with: result)
                }
            )

            let task: URLSessionDownloadTask
            if let resumeData {
                task = session.downloadTask(withResumeData: resumeData)
            } else {
                task = session.downloadTask(with: url)
            }
            self.activeURLTasks[choice] = task
            task.resume()
        }
    }

    private static func availableDiskBytes(at url: URL) -> Int64 {
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = vals.volumeAvailableCapacityForImportantUsage {
            return bytes
        }
        return 0
    }

    private static func fileSize(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    private static func folderSize(_ url: URL) -> Int64 {
        guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in en {
            if let s = try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize { total += Int64(s) }
        }
        return total
    }

    static func formatGB(_ bytes: Int64) -> String {
        String(format: "%.2f GB", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
    }
}

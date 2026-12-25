import AppKit
import Foundation
import PDFKit

/// Safe, offline-ready native macOS file operations tool (`file_ops`).
/// Always expands `~` and restricts deletion strictly to `FileManager.default.trashItem` (never `rm -rf`).
@MainActor
final class FileOpsTool {
    static let shared = FileOpsTool()

    var onBanner: ((String, TimeInterval) -> Void)?

    private init() {}

    func execute(args: [String: Any]) async -> String {
        let rawAction = (args["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let action = rawAction.lowercased()

        switch action {
        case "list_dir", "list", "ls":
            let path = (args["path"] as? String) ?? "~/Downloads"
            let sort = args["sort"] as? String
            let limit = Self.intValue(args["limit"])
            return listDir(path: path, sort: sort, limit: limit)

        case "find_files", "find", "search":
            return findFiles(
                path: args["path"] as? String,
                query: args["query"] as? String,
                ext: args["extension"] as? String,
                mode: args["mode"] as? String
            )

        case "open_file", "open":
            guard let rawPath = args["path"] as? String, !rawPath.isEmpty else {
                return "ERROR: Missing 'path' for open_file."
            }
            return openFile(rawPath)

        case "create_folder", "mkdir":
            guard let rawPath = args["path"] as? String, !rawPath.isEmpty else {
                return "ERROR: Missing 'path' for create_folder."
            }
            return createFolder(rawPath)

        case "move_files", "move":
            let sources = Self.stringArray(args["sources"]) ?? (args["path"] as? String).map { [$0] } ?? []
            guard let dest = args["destination"] as? String, !dest.isEmpty, !sources.isEmpty else {
                return "ERROR: move_files requires 'sources' (array) and 'destination'."
            }
            return moveFiles(sources: sources, destination: dest)

        case "write_text_file", "write_file", "save_file":
            guard let rawPath = args["path"] as? String, !rawPath.isEmpty else {
                return "ERROR: Missing 'path' for write_text_file."
            }
            let content = (args["content"] as? String) ?? ""
            return writeTextFile(path: rawPath, content: content)

        case "organize_folder", "organize":
            let path = (args["path"] as? String) ?? "~/Downloads"
            return organizeFolder(path: path)

        case "batch_rename_date", "rename_date":
            let path = (args["path"] as? String) ?? "~/Downloads"
            return batchRenameDate(path: path, ext: args["extension"] as? String)

        case "zip", "compress":
            guard let rawPath = args["path"] as? String, !rawPath.isEmpty else {
                return "ERROR: Missing 'path' for zip."
            }
            return await zipPath(rawPath)

        case "unzip", "extract":
            guard let rawPath = args["path"] as? String, !rawPath.isEmpty else {
                return "ERROR: Missing 'path' for unzip."
            }
            return await unzipPath(rawPath)

        case "convert_images", "convert_image":
            guard let rawPath = args["path"] as? String, !rawPath.isEmpty,
                  let targetFormat = args["target_format"] as? String, !targetFormat.isEmpty else {
                return "ERROR: convert_images requires 'path' and 'target_format'."
            }
            return await convertImages(path: rawPath, targetFormat: targetFormat)

        case "resize_image", "resize":
            guard let rawPath = args["path"] as? String, !rawPath.isEmpty,
                  let w = Self.intValue(args["width"]),
                  let h = Self.intValue(args["height"]), w > 0, h > 0 else {
                return "ERROR: resize_image requires 'path', 'width', and 'height'."
            }
            return await resizeImage(path: rawPath, width: w, height: h)

        case "merge_pdfs":
            let paths = Self.stringArray(args["paths"]) ?? []
            guard !paths.isEmpty, let outPath = args["output_path"] as? String, !outPath.isEmpty else {
                return "ERROR: merge_pdfs requires 'paths' (array) and 'output_path'."
            }
            return mergePDFs(paths: paths, outputPath: outPath)

        case "compress_pdf":
            guard let rawPath = args["path"] as? String, !rawPath.isEmpty else {
                return "ERROR: Missing 'path' for compress_pdf."
            }
            return compressPDF(path: rawPath, outputPath: args["output_path"] as? String)

        case "download_file", "download":
            guard let urlStr = args["url"] as? String, !urlStr.isEmpty else {
                return "ERROR: Missing 'url' for download_file."
            }
            return await downloadFile(urlString: urlStr, destinationDir: args["destination_dir"] as? String)

        case "delete_files", "trash_files":
            let paths = Self.stringArray(args["paths"]) ?? (args["path"] as? String).map { [$0] } ?? []
            guard !paths.isEmpty else {
                return "ERROR: delete_files requires 'paths' (array)."
            }
            return trashFiles(paths: paths)

        case "delete_matching", "trash_matching":
            let path = (args["path"] as? String) ?? "~/Downloads"
            let ext = (args["extension"] as? String) ?? ""
            guard !ext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "ERROR: delete_matching requires 'extension'."
            }
            return trashMatching(path: path, ext: ext)

        default:
            return "ERROR: Unknown file_ops action '\(rawAction)'."
        }
    }

    // MARK: - Directory & Search

    private func listDir(path rawPath: String, sort: String? = nil, limit: Int? = nil) -> String {
        let dirURL = resolveURL(rawPath)
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return "ERROR: Cannot list directory '\(dirURL.path)'."
        }
        if urls.isEmpty { return "Directory '\(dirURL.lastPathComponent)' is empty." }

        let lowerSort = (sort ?? "").lowercased()
        let sorted = urls.sorted { a, b in
            if lowerSort == "size_desc" || lowerSort == "largest" || lowerSort == "size" {
                let sa = (try? a.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let sb = (try? b.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return sa > sb
            }
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }

        let maxItems = max(1, min(limit ?? 25, 100))
        let lines = sorted.prefix(maxItems).map { url -> String in
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if vals?.isDirectory == true {
                return "📁 \(url.lastPathComponent)/"
            }
            let size = ByteCountFormatter.string(fromByteCount: Int64(vals?.fileSize ?? 0), countStyle: .file)
            return "• \(url.lastPathComponent) (\(size))"
        }
        return "\(dirURL.path) (\(sorted.count) items):\n" + lines.joined(separator: "\n")
    }

    private func findFiles(path rawPath: String?, query: String?, ext: String?, mode: String?) -> String {
        let lowerMode = (mode ?? "").lowercased()
        if lowerMode == "latest_screenshot" {
            guard let url = latestScreenshot() else { return "No screenshots found on Desktop." }
            return "Latest screenshot: \(url.path)"
        }
        if lowerMode == "latest_download" {
            guard let url = latestDownload() else { return "No downloads found in ~/Downloads." }
            return "Latest download: \(url.path)"
        }

        let roots: [URL]
        if let rawPath, !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            roots = [resolveURL(rawPath)]
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            roots = ["Desktop", "Downloads", "Documents"].map { home.appendingPathComponent($0) }
        }

        let fm = FileManager.default
        let rawQuery = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawExt = (ext ?? "").trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        // Ignore bogus extension wildcards like "all" or "*".
        let cleanExt = (rawExt == "all" || rawExt == "*" || rawExt == "any") ? "" : rawExt

        // Support comma-separated glob patterns in query (e.g. "*.png,*.jpg,*.jpeg").
        var queryExts: Set<String> = []
        var substringQuery = ""
        if !rawQuery.isEmpty {
            if rawQuery.contains(",") || rawQuery.hasPrefix("*.") {
                let parts = rawQuery.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                for part in parts {
                    if part.hasPrefix("*.") {
                        queryExts.insert(String(part.dropFirst(2)))
                    } else if part.hasPrefix(".") && part.count > 1 && !part.contains(" ") {
                        queryExts.insert(String(part.dropFirst(1)))
                    } else if !part.isEmpty {
                        substringQuery = part
                    }
                }
            } else {
                substringQuery = rawQuery
            }
        }
        let startOfToday = Calendar.current.startOfDay(for: Date())

        var candidates: [(url: URL, date: Date, size: Int64)] = []
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items {
                let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
                if vals?.isDirectory == true { continue }
                let modDate = vals?.contentModificationDate ?? .distantPast
                let size = Int64(vals?.fileSize ?? 0)
                let fileExt = url.pathExtension.lowercased()

                if lowerMode == "today" && modDate < startOfToday { continue }
                if !cleanExt.isEmpty && fileExt != cleanExt { continue }
                if !queryExts.isEmpty && !queryExts.contains(fileExt) { continue }
                if !substringQuery.isEmpty && !url.lastPathComponent.lowercased().contains(substringQuery) { continue }
                candidates.append((url, modDate, size))
            }
        }

        if lowerMode == "largest" {
            candidates.sort { $0.size > $1.size }
        } else {
            // Includes mode == "newest" and default newest-first sorting.
            candidates.sort { $0.date > $1.date }
        }

        let top = candidates.prefix(lowerMode == "largest" ? 10 : 15)
        if top.isEmpty { return "No matching files found." }
        let lines = top.map { item in
            let size = ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)
            return "• \(item.url.path) (\(size))"
        }
        return "Found \(candidates.count) file(s):\n" + lines.joined(separator: "\n")
    }

    private func openFile(_ rawPath: String) -> String {
        let url = resolveSpecialAlias(rawPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return "ERROR: File not found: '\(url.path)'."
        }
        NSWorkspace.shared.open(url)
        onBanner?("Opened \(url.lastPathComponent)", 2.0)
        return "Opened \(url.path)."
    }

    private func createFolder(_ rawPath: String) -> String {
        let url = resolveURL(rawPath)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return "Created folder: \(url.path)"
        } catch {
            return "ERROR: Failed to create folder: \(error.localizedDescription)"
        }
    }

    private func moveFiles(sources: [String], destination rawDest: String) -> String {
        let fm = FileManager.default
        let destDir = resolveURL(rawDest)
        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        } catch {
            return "ERROR: Cannot create destination folder: \(error.localizedDescription)"
        }
        var moved = 0
        var errors: [String] = []
        for rawSrc in sources {
            let src = resolveSpecialAlias(rawSrc)
            let dest = uniqueDestination(dir: destDir, filename: src.lastPathComponent)
            do {
                try fm.moveItem(at: src, to: dest)
                moved += 1
            } catch {
                errors.append("\(src.lastPathComponent): \(error.localizedDescription)")
            }
        }
        let summary = "Moved \(moved) file(s) to \(destDir.path)."
        return errors.isEmpty ? summary : summary + " Errors: " + errors.joined(separator: "; ")
    }

    private func writeTextFile(path rawPath: String, content: String) -> String {
        let url = resolveURL(rawPath)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            onBanner?("Saved \(url.lastPathComponent)", 2.0)
            return "Wrote \(content.utf8.count) bytes to \(url.path)."
        } catch {
            return "ERROR: Failed to write file: \(error.localizedDescription)"
        }
    }

    // MARK: - Organize & Batch Rename

    private func organizeFolder(path rawPath: String) -> String {
        let fm = FileManager.default
        let dirURL = resolveURL(rawPath)
        guard let urls = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return "ERROR: Cannot read folder '\(dirURL.path)'."
        }

        let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "webp", "gif", "tiff", "bmp", "svg"]
        let docExts: Set<String> = ["doc", "docx", "txt", "md", "rtf", "pages", "csv", "xls", "xlsx", "ppt", "pptx", "key", "numbers"]
        let archiveExts: Set<String> = ["zip", "tar", "gz", "7z", "rar", "dmg", "pkg"]

        var counts: [String: Int] = [:]
        for url in urls {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { continue }

            let nameLower = url.lastPathComponent.lowercased()
            let ext = url.pathExtension.lowercased()
            let bucket: String?

            if nameLower.hasPrefix("screenshot") || nameLower.hasPrefix("bloom-screenshot") {
                bucket = "Screenshots"
            } else if ext == "pdf" {
                bucket = "PDFs"
            } else if imageExts.contains(ext) {
                bucket = "Images"
            } else if docExts.contains(ext) {
                bucket = "Documents"
            } else if archiveExts.contains(ext) {
                bucket = "Archives"
            } else {
                bucket = nil
            }

            guard let folderName = bucket else { continue }
            let targetDir = dirURL.appendingPathComponent(folderName)
            try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let dest = uniqueDestination(dir: targetDir, filename: url.lastPathComponent)
            if (try? fm.moveItem(at: url, to: dest)) != nil {
                counts[folderName, default: 0] += 1
            }
        }

        if counts.isEmpty { return "No loose files needed organizing in \(dirURL.path)." }
        let summary = counts.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
        onBanner?("Organized \(dirURL.lastPathComponent)", 2.5)
        return "Organized \(dirURL.path) — \(summary)."
    }

    private func batchRenameDate(path rawPath: String, ext: String?) -> String {
        let fm = FileManager.default
        let dirURL = resolveURL(rawPath)
        guard let urls = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return "ERROR: Cannot read folder '\(dirURL.path)'."
        }
        let cleanExt = (ext ?? "").trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let prefixRegex = try? NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}_"#)

        var renamed = 0
        for url in urls {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            if vals?.isDirectory == true { continue }
            if !cleanExt.isEmpty && url.pathExtension.lowercased() != cleanExt { continue }
            let name = url.lastPathComponent
            if let rx = prefixRegex, rx.firstMatch(in: name, range: NSRange(name.startIndex..<name.endIndex, in: name)) != nil {
                continue
            }
            let dateStr = df.string(from: vals?.contentModificationDate ?? Date())
            let newURL = uniqueDestination(dir: dirURL, filename: "\(dateStr)_\(name)")
            if (try? fm.moveItem(at: url, to: newURL)) != nil {
                renamed += 1
            }
        }
        return "Renamed \(renamed) file(s) with YYYY-MM-DD_ prefix in \(dirURL.path)."
    }

    // MARK: - Archives (ditto)

    private func zipPath(_ rawPath: String) async -> String {
        let src = resolveSpecialAlias(rawPath)
        guard FileManager.default.fileExists(atPath: src.path) else {
            return "ERROR: Path not found: '\(src.path)'."
        }
        let dest = src.deletingLastPathComponent().appendingPathComponent(src.lastPathComponent + ".zip")
        let out = await runProcess("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", src.path, dest.path])
        if out.hasPrefix("ERROR") { return out }
        return "Zipped to \(dest.path)."
    }

    private func unzipPath(_ rawPath: String) async -> String {
        let src = resolveSpecialAlias(rawPath)
        guard FileManager.default.fileExists(atPath: src.path) else {
            return "ERROR: Archive not found: '\(src.path)'."
        }
        let baseName = src.deletingPathExtension().lastPathComponent
        let destDir = src.deletingLastPathComponent().appendingPathComponent(baseName)
        let out = await runProcess("/usr/bin/ditto", ["-x", "-k", src.path, destDir.path])
        if out.hasPrefix("ERROR") { return out }
        return "Extracted to \(destDir.path)."
    }

    // MARK: - Images (sips)

    private func convertImages(path rawPath: String, targetFormat rawFormat: String) async -> String {
        let fm = FileManager.default
        let src = resolveSpecialAlias(rawPath)
        let fmt = rawFormat.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let sipsFmt = (fmt == "jpg") ? "jpeg" : fmt
        let validExts: Set<String> = ["heic", "heif", "png", "jpg", "jpeg", "webp", "tiff", "bmp", "gif"]

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: src.path, isDirectory: &isDir) else {
            return "ERROR: Path not found: '\(src.path)'."
        }

        let files: [URL]
        if isDir.boolValue {
            files = (try? fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?
                .filter { validExts.contains($0.pathExtension.lowercased()) && $0.pathExtension.lowercased() != fmt } ?? []
        } else {
            files = [src]
        }
        guard !files.isEmpty else { return "No convertible images found at '\(src.path)'." }

        var converted = 0
        for file in files {
            let outURL = file.deletingPathExtension().appendingPathExtension(fmt)
            let res = await runProcess("/usr/bin/sips", ["-s", "format", sipsFmt, file.path, "--out", outURL.path])
            if !res.hasPrefix("ERROR") { converted += 1 }
        }
        return "Converted \(converted)/\(files.count) image(s) to .\(fmt)."
    }

    private func resizeImage(path rawPath: String, width: Int, height: Int) async -> String {
        let src = resolveSpecialAlias(rawPath)
        guard FileManager.default.fileExists(atPath: src.path) else {
            return "ERROR: Image not found: '\(src.path)'."
        }
        let stem = src.deletingPathExtension().lastPathComponent
        let outURL = src.deletingLastPathComponent().appendingPathComponent("\(stem)-\(width)x\(height).\(src.pathExtension)")
        let res = await runProcess("/usr/bin/sips", ["-z", "\(height)", "\(width)", src.path, "--out", outURL.path])
        if res.hasPrefix("ERROR") { return res }
        return "Resized image saved to \(outURL.path) (\(width)x\(height))."
    }

    // MARK: - PDFs (PDFKit)

    private func mergePDFs(paths: [String], outputPath rawOut: String) -> String {
        let merged = PDFDocument()
        var pageIndex = 0
        var sourceCount = 0
        for rawPath in paths {
            let url = resolveSpecialAlias(rawPath)
            guard let doc = PDFDocument(url: url) else {
                return "ERROR: Could not open PDF '\(url.path)'."
            }
            for i in 0..<doc.pageCount {
                if let page = doc.page(at: i) {
                    merged.insert(page, at: pageIndex)
                    pageIndex += 1
                }
            }
            sourceCount += 1
        }
        let outURL = resolveURL(rawOut)
        try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard merged.write(to: outURL) else {
            return "ERROR: Failed to write merged PDF to '\(outURL.path)'."
        }
        return "Merged \(sourceCount) PDF(s) (\(pageIndex) pages) -> \(outURL.path)."
    }

    private func compressPDF(path rawPath: String, outputPath rawOut: String?) -> String {
        let src = resolveSpecialAlias(rawPath)
        guard let doc = PDFDocument(url: src) else {
            return "ERROR: Could not open PDF '\(src.path)'."
        }
        let outURL: URL
        if let rawOut, !rawOut.isEmpty {
            outURL = resolveURL(rawOut)
        } else {
            let stem = src.deletingPathExtension().lastPathComponent
            outURL = src.deletingLastPathComponent().appendingPathComponent("\(stem)-compressed.pdf")
        }
        let options: [PDFDocumentWriteOption: Any] = [
            .saveImagesAsJPEGOption: true,
            .optimizeImagesForScreenOption: true
        ]
        guard doc.write(to: outURL, withOptions: options) else {
            return "ERROR: Failed to compress PDF to '\(outURL.path)'."
        }
        let before = (try? FileManager.default.attributesOfItem(atPath: src.path)[.size] as? Int64) ?? 0
        let after = (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int64) ?? 0
        let beforeStr = ByteCountFormatter.string(fromByteCount: before, countStyle: .file)
        let afterStr = ByteCountFormatter.string(fromByteCount: after, countStyle: .file)
        return "Compressed PDF: \(outURL.path) (\(beforeStr) → \(afterStr))."
    }

    // MARK: - Download (HTTPS only)

    private func downloadFile(urlString: String, destinationDir rawDest: String?) async -> String {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https" else {
            return "ERROR: download_file only allows HTTPS URLs."
        }
        let destDir = rawDest.map { resolveURL($0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        do {
            let (tempURL, response) = try await URLSession.shared.download(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                return "ERROR: Download failed (HTTP \(status))."
            }
            let rawName = response.suggestedFilename ?? url.lastPathComponent
            let safeName = rawName.isEmpty ? "download-\(Int(Date().timeIntervalSince1970))" : rawName
            let destURL = uniqueDestination(dir: destDir, filename: safeName)
            try FileManager.default.moveItem(at: tempURL, to: destURL)
            onBanner?("Downloaded \(destURL.lastPathComponent)", 2.0)
            return "Downloaded to \(destURL.path)."
        } catch {
            return "ERROR: Download failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Trash (NEVER rm -rf)

    private func trashFiles(paths: [String]) -> String {
        let fm = FileManager.default
        var trashed = 0
        var errors: [String] = []
        for rawPath in paths {
            let url = resolveSpecialAlias(rawPath)
            guard fm.fileExists(atPath: url.path) else {
                errors.append("\(url.lastPathComponent) not found")
                continue
            }
            do {
                try fm.trashItem(at: url, resultingItemURL: nil)
                trashed += 1
            } catch {
                errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        let msg = "Moved \(trashed) item(s) to Trash."
        return errors.isEmpty ? msg : msg + " Errors: " + errors.joined(separator: "; ")
    }

    private func trashMatching(path rawPath: String, ext rawExt: String) -> String {
        let fm = FileManager.default
        let dirURL = resolveURL(rawPath)
        let cleanExt = rawExt.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        guard let urls = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return "ERROR: Cannot read directory '\(dirURL.path)'."
        }
        let matches = urls.filter { url in
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return !isDir && url.pathExtension.lowercased() == cleanExt
        }
        if matches.isEmpty { return "No .\(cleanExt) files found in \(dirURL.path)." }
        return trashFiles(paths: matches.map(\.path))
    }

    // MARK: - Helpers

    private func resolveSpecialAlias(_ rawPath: String) -> URL {
        let lower = rawPath.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "latest_screenshot", let url = latestScreenshot() { return url }
        if lower == "latest_download", let url = latestDownload() { return url }
        return resolveURL(rawPath)
    }

    private func resolveURL(_ rawPath: String) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var normalized = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)

        // Replace literal model placeholders with actual home directory.
        let placeholders = [
            "/Users/<username>", "/Users/<user>", "/Users/username",
            "/Users/user", "/Users/your_username", "$HOME"
        ]
        for p in placeholders {
            if normalized.lowercased().hasPrefix(p.lowercased()) {
                let suffix = normalized.dropFirst(p.count)
                normalized = home + suffix
                break
            }
        }

        // Resolve bare folder aliases relative to home directory.
        let lowerNorm = normalized.lowercased()
        let bareAliases: [String: String] = [
            "desktop": "Desktop",
            "downloads": "Downloads",
            "documents": "Documents",
            "pictures": "Pictures",
            "music": "Music",
            "movies": "Movies"
        ]
        if let mapped = bareAliases[lowerNorm] {
            return URL(fileURLWithPath: home).appendingPathComponent(mapped)
        }
        for (alias, proper) in bareAliases where lowerNorm.hasPrefix(alias + "/") {
            let suffix = normalized.dropFirst(alias.count)
            return URL(fileURLWithPath: home + "/" + proper + suffix)
        }

        let expanded = (normalized as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded)
    }

    func latestScreenshot() -> URL? {
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        return latestFile(in: desktop, exts: ["png", "jpg", "jpeg", "heic"], prefix: "screenshot")
            ?? latestFile(in: desktop, exts: ["png", "jpg", "jpeg", "heic"], prefix: "bloom-screenshot")
    }

    func latestDownload() -> URL? {
        let downloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        return latestFile(in: downloads, exts: nil, prefix: nil)
    }

    private func latestFile(in dir: URL, exts: Set<String>?, prefix: String?) -> URL? {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        return urls
            .filter { url in
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir { return false }
                if let exts, !exts.contains(url.pathExtension.lowercased()) { return false }
                if let prefix, !url.lastPathComponent.lowercased().contains(prefix.lowercased()) { return false }
                return true
            }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
            .first
    }

    private func uniqueDestination(dir: URL, filename: String) -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent(filename)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        let base = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        var idx = 1
        while fm.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(base)-\(idx)" : "\(base)-\(idx).\(ext)"
            candidate = dir.appendingPathComponent(nextName)
            idx += 1
        }
        return candidate
    }

    private func runProcess(_ executable: String, _ args: [String]) async -> String {
        await Task.detached(priority: .userInitiated) {
            let proc = Process()
            let pipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = args
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                proc.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return proc.terminationStatus == 0 ? out : "ERROR (\(proc.terminationStatus)): \(out)"
            } catch {
                return "ERROR: \(error.localizedDescription)"
            }
        }.value
    }

    private static func stringArray(_ raw: Any?) -> [String]? {
        if let arr = raw as? [String] { return arr }
        if let anyArr = raw as? [Any] { return anyArr.compactMap { $0 as? String } }
        return nil
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }
}

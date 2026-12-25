import Foundation
import Security

/// Owner-only (0600) local credential store for self-signed BloomDev builds,
/// preventing recurring macOS login Keychain password prompts across rebuilds.
/// Public UI API exposes only save/delete/hasKey — never raw or masked key text.
enum KeychainStore {
    private static let legacyService = "com.bloom.desktop.apikeys"
    private static let lock = NSLock()
    private static var cache: [String: String]? = nil

    private static var appSupportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("Bloom", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    private static var storeURL: URL {
        appSupportDir.appendingPathComponent(".apikeys.json")
    }

    private static func loadLocked() -> [String: String] {
        if let existing = cache { return existing }
        let url = storeURL
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            cache = [:]
            return [:]
        }
        cache = decoded
        return decoded
    }

    @discardableResult
    private static func persistLocked(_ dict: [String: String]) -> Bool {
        let url = storeURL
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(dict) else { return false }
        let fm = FileManager.default
        let tmpURL = url.deletingLastPathComponent().appendingPathComponent(".apikeys.\(UUID().uuidString).tmp")
        do {
            let created = fm.createFile(
                atPath: tmpURL.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            )
            guard created else { return false }
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: url)
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            cache = dict
            return true
        } catch {
            try? fm.removeItem(at: tmpURL)
            return false
        }
    }

    private static func deleteLegacyKeychainItem(for providerID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: providerID
        ]
        SecItemDelete(query as CFDictionary)
    }

    @discardableResult
    static func saveKey(_ key: String, for providerID: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        lock.lock()
        var dict = loadLocked()
        dict[providerID] = trimmed
        let ok = persistLocked(dict)
        lock.unlock()
        deleteLegacyKeychainItem(for: providerID)
        return ok
    }

    @discardableResult
    static func deleteKey(for providerID: String) -> Bool {
        lock.lock()
        var dict = loadLocked()
        dict.removeValue(forKey: providerID)
        let ok = persistLocked(dict)
        lock.unlock()
        deleteLegacyKeychainItem(for: providerID)
        return ok
    }

    static func hasKey(for providerID: String) -> Bool {
        lock.lock()
        let dict = loadLocked()
        lock.unlock()
        guard let val = dict[providerID] else { return false }
        return !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Internal runtime-only accessor called inside CloudClient right before an HTTP request.
    static func readKeyInternal(for providerID: String) -> String? {
        lock.lock()
        let dict = loadLocked()
        lock.unlock()
        guard let val = dict[providerID]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else {
            return nil
        }
        return val
    }
}

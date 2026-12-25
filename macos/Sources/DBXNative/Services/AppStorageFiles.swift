import Foundation

/// File-backed JSON persistence under `~/Library/Application Support/DBX-Native/`,
/// with one-time automatic migration from legacy `UserDefaults` keys.
enum AppStorageFiles {
    private static let ioQueue = DispatchQueue(label: "com.dbx.native.storage.files", qos: .utility)

    private static var storageDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("DBX-Native", isDirectory: true)
    }

    private static func fileURL(for filename: String) -> URL {
        storageDirectoryURL.appendingPathComponent(filename, isDirectory: false)
    }

    private static func writeDataSync(_ data: Data, filename: String) -> Bool {
        let dir = storageDirectoryURL
        let url = fileURL(for: filename)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Loads JSON from disk, migrating once from `legacyUserDefaultsKey` if the file does not exist yet.
    static func loadJSON<T: Decodable>(
        _ type: T.Type,
        filename: String,
        legacyUserDefaultsKey: String? = nil
    ) -> T? {
        let url = fileURL(for: filename)
        let existingData: Data? = ioQueue.sync {
            try? Data(contentsOf: url)
        }
        if let data = existingData,
           let decoded = try? JSONDecoder().decode(type, from: data)
        {
            return decoded
        }

        if let legacyKey = legacyUserDefaultsKey,
           let legacyData = UserDefaults.standard.data(forKey: legacyKey),
           let decoded = try? JSONDecoder().decode(type, from: legacyData)
        {
            let migrated = ioQueue.sync {
                writeDataSync(legacyData, filename: filename)
            }
            if migrated {
                UserDefaults.standard.removeObject(forKey: legacyKey)
            }
            return decoded
        }

        return nil
    }

    /// Encodes `value` and writes atomically on a serial background queue.
    static func saveJSONAsync<T: Encodable>(_ value: T, filename: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        ioQueue.async {
            _ = writeDataSync(data, filename: filename)
        }
    }

    /// Encodes `value` and writes atomically synchronously on the serial I/O queue (used on app termination).
    static func saveJSON<T: Encodable>(_ value: T, filename: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        ioQueue.sync {
            _ = writeDataSync(data, filename: filename)
        }
    }

    /// Removes the stored JSON file (and optional legacy UserDefaults key).
    static func removeFile(filename: String, legacyUserDefaultsKey: String? = nil) {
        if let legacyKey = legacyUserDefaultsKey {
            UserDefaults.standard.removeObject(forKey: legacyKey)
        }
        ioQueue.async {
            try? FileManager.default.removeItem(at: fileURL(for: filename))
        }
    }

    /// Drains all queued asynchronous file writes before app exit.
    static func flush() {
        ioQueue.sync {}
    }
}

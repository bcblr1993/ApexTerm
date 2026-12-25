import Foundation

/// Outcome of loading a persisted JSON file with automatic quarantine of corrupted non-empty payloads.
enum JSONFileLoadResult<T> {
    case loaded(T)
    case missingOrEmpty
    case quarantined(URL)
}

/// Safely loads JSON files and quarantines undecodable non-empty files as `<name>.corrupted.<timestamp>`
/// so subsequent unrelated saves can never silently overwrite user data with `[]`.
enum CorruptFileQuarantine {
    private static let formatterLock = NSLock()
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter
    }()

    static func loadJSON<T: Decodable>(
        _ type: T.Type,
        from url: URL,
        decoder: JSONDecoder = JSONDecoder()
    ) -> JSONFileLoadResult<T> {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return .missingOrEmpty
        }
        guard let data = try? Data(contentsOf: url) else {
            ApexLog.sync.error("Failed to read store file \(url.lastPathComponent, privacy: .public)")
            return .missingOrEmpty
        }
        let isWhitespaceOnly = data.allSatisfy { byte in
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }
        if data.isEmpty || isWhitespaceOnly {
            return .missingOrEmpty
        }
        do {
            let decoded = try decoder.decode(T.self, from: data)
            return .loaded(decoded)
        } catch {
            let backupURL = quarantineFile(at: url)
            ApexLog.sync.error(
                "Quarantined undecodable store file \(url.lastPathComponent, privacy: .public) -> \(backupURL.lastPathComponent, privacy: .public): \(ApexLog.sanitize(error.localizedDescription), privacy: .public)"
            )
            return .quarantined(backupURL)
        }
    }

    @discardableResult
    static func quarantineFile(at url: URL) -> URL {
        let fm = FileManager.default
        formatterLock.lock()
        let stamp = timestampFormatter.string(from: Date())
        formatterLock.unlock()

        let baseName = url.lastPathComponent
        let dir = url.deletingLastPathComponent()
        var candidate = dir.appendingPathComponent("\(baseName).corrupted.\(stamp)")
        if fm.fileExists(atPath: candidate.path) {
            let shortId = String(UUID().uuidString.prefix(8))
            candidate = dir.appendingPathComponent("\(baseName).corrupted.\(stamp).\(shortId)")
        }
        do {
            try fm.moveItem(at: url, to: candidate)
        } catch {
            // Best-effort copy fallback if move fails
            try? fm.copyItem(at: url, to: candidate)
        }
        return candidate
    }
}

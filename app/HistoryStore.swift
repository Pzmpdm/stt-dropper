import Foundation

enum HistoryStoreError: LocalizedError {
    case invalidTaskID
    case taskActive
    case resultMissing
    case io(String)

    var errorDescription: String? {
        switch self {
        case .invalidTaskID: return "历史记录的任务 ID 无效"
        case .taskActive: return "任务正在队列中，不能删除"
        case .resultMissing: return "转写结果文件缺失"
        case .io(let message): return message
        }
    }
}

/// One manifest + one result file per task. There is intentionally no monolithic
/// index: a corrupt record can be quarantined without losing every other record.
final class HistoryStore: @unchecked Sendable {
    let root: URL
    let recordsURL: URL
    let resultsURL: URL
    private let quarantineURL: URL

    private static let fractionalISO: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let plainISO: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(fractionalISO.string(from: date))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = fractionalISO.date(from: text) ?? plainISO.date(from: text) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container,
                                                   debugDescription: "invalid date")
        }
        return decoder
    }()

    static func encodeRecords(_ records: [HistoryRecord]) throws -> Data {
        try encoder.encode(records)
    }

    static func defaultRoot() -> URL {
        // Use a dedicated absolute path when running isolated app fixtures.
        // Production launches continue to use Application Support by default.
        if let path = ProcessInfo.processInfo.environment["STT_HISTORY_ROOT"],
           path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("stt-dropper/history", isDirectory: true)
    }

    init(root: URL? = nil) throws {
        self.root = root ?? Self.defaultRoot()
        self.recordsURL = self.root.appendingPathComponent("records", isDirectory: true)
        self.resultsURL = self.root.appendingPathComponent("results", isDirectory: true)
        self.quarantineURL = self.recordsURL.appendingPathComponent("quarantine", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: recordsURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: resultsURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: quarantineURL, withIntermediateDirectories: true)
        } catch {
            throw HistoryStoreError.io("无法创建历史目录：\(error.localizedDescription)")
        }
    }

    func load() throws -> [HistoryRecord] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: recordsURL, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        } catch {
            throw HistoryStoreError.io("无法读取历史目录：\(error.localizedDescription)")
        }

        var byID: [String: HistoryRecord] = [:]
        for file in files {
            do {
                let data = try Data(contentsOf: file)
                let record = try Self.decoder.decode(HistoryRecord.self, from: data)
                guard record.schemaVersion == "1.0",
                      UUID(uuidString: record.taskID) != nil else {
                    quarantine(file)
                    continue
                }
                if let existing = byID[record.taskID] {
                    if record.completedAt > existing.completedAt {
                        byID[record.taskID] = record
                    }
                } else {
                    byID[record.taskID] = record
                }
            } catch {
                quarantine(file)
            }
        }
        return byID.values.sorted { $0.completedAt > $1.completedAt }
    }

    func save(record: HistoryRecord, result: TranscriptionResult?) throws {
        let taskID = try normalizedID(record.taskID)
        let recordURL = self.recordURL(taskID)
        if let existing = try? loadRecord(at: recordURL), existing.status == "completed" {
            // A completed result is never overwritten by a retry or duplicate callback.
            return
        }

        var record = record
        record = HistoryRecord(
            schemaVersion: "1.0", taskID: taskID, filename: record.filename,
            filePath: record.filePath, engine: record.engine, status: record.status,
            createdAt: record.createdAt, completedAt: record.completedAt,
            audioSeconds: record.audioSeconds, inferSeconds: record.inferSeconds,
            language: record.language,
            resultPath: result == nil ? nil : "results/\(taskID).json",
            error: record.error, fileSize: record.fileSize, excerpt: record.excerpt)

        let resultURL = self.resultURL(taskID)
        var wroteResult = false
        if let result {
            do {
                let data = try JSONCoding.encoder.encode(result)
                try data.write(to: resultURL, options: .atomic)
                wroteResult = true
            } catch {
                throw HistoryStoreError.io("无法保存转写结果：\(error.localizedDescription)")
            }
        } else {
            try? removeIfExists(resultURL)
        }

        do {
            let data = try Self.encoder.encode(record)
            try data.write(to: recordURL, options: .atomic)
        } catch {
            if wroteResult {
                try? removeIfExists(resultURL)
            }
            throw HistoryStoreError.io("无法保存历史记录：\(error.localizedDescription)")
        }
    }

    func result(for record: HistoryRecord) throws -> TranscriptionResult {
        let url = resultURL(try normalizedID(record.taskID))
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw HistoryStoreError.resultMissing
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONCoding.decoder.decode(TranscriptionResult.self, from: data)
        } catch {
            throw HistoryStoreError.io("无法读取转写结果：\(error.localizedDescription)")
        }
    }

    func resultExists(_ record: HistoryRecord) -> Bool {
        guard let taskID = try? normalizedID(record.taskID) else { return false }
        return FileManager.default.fileExists(atPath: resultURL(taskID).path)
    }

    func delete(_ taskID: String, protectedIDs: Set<String>) throws {
        let taskID = try normalizedID(taskID)
        guard !protectedIDs.contains(taskID) else { throw HistoryStoreError.taskActive }
        try removeIfExists(recordURL(taskID))
        try removeIfExists(resultURL(taskID))
    }

    func clear(protectedIDs: Set<String>) throws {
        let records = (try? load()) ?? []
        for record in records {
            let taskID = (try? normalizedID(record.taskID)) ?? record.taskID
            guard !protectedIDs.contains(taskID) else { continue }
            try removeIfExists(recordURL(taskID))
            try removeIfExists(resultURL(taskID))
        }
        // Remove orphan result files except those belonging to protected tasks.
        let files = (try? FileManager.default.contentsOfDirectory(
            at: resultsURL, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            let taskID = file.deletingPathExtension().lastPathComponent
            guard !protectedIDs.contains(taskID) else { continue }
            try removeIfExists(file)
        }
    }

    func search(_ query: String, in records: [HistoryRecord]) -> [HistoryRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return records }
        return records.filter { record in
            if record.filename.localizedCaseInsensitiveContains(needle) {
                return true
            }
            guard let result = try? result(for: record) else { return false }
            return result.text.localizedCaseInsensitiveContains(needle)
        }
    }

    private func normalizedID(_ raw: String) throws -> String {
        guard let uuid = UUID(uuidString: raw) else { throw HistoryStoreError.invalidTaskID }
        return uuid.uuidString
    }

    private func recordURL(_ taskID: String) -> URL {
        recordsURL.appendingPathComponent("\(taskID).json")
    }

    private func resultURL(_ taskID: String) -> URL {
        resultsURL.appendingPathComponent("\(taskID).json")
    }

    private func loadRecord(at url: URL) throws -> HistoryRecord {
        let data = try Data(contentsOf: url)
        return try Self.decoder.decode(HistoryRecord.self, from: data)
    }

    private func removeIfExists(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw HistoryStoreError.io("无法删除历史文件：\(error.localizedDescription)")
        }
    }

    private func quarantine(_ file: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        let target = quarantineURL.appendingPathComponent(
            "\(file.lastPathComponent).corrupt-\(stamp)")
        try? FileManager.default.moveItem(at: file, to: target)
    }
}

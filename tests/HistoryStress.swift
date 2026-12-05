import Darwin
import Foundation

@main
struct HistoryStress {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stt-history-stress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let queueStart = Date()
        var items: [TranscriptionItem] = []
        for index in 0..<100 {
            items.append(TranscriptionItem(
                url: URL(fileURLWithPath: "/tmp/stt-stress/audio-\(index).wav"),
                engine: index % 3 == 0 ? "whisper" : (index % 3 == 1 ? "qwen" : "sensevoice")))
        }
        let duplicate = QueueLogic.isDuplicate(items[0].url, in: items)
        let moved = QueueLogic.movingWaiting(items[10].id, offset: -1, in: items)
        let removed = QueueLogic.removingWaiting(items[20].id, from: items)
        let cleared = QueueLogic.clearingWaiting(items)
        let retryable = QueueLogic.retrying(items[0].id, in: items)
        let queueMs = Date().timeIntervalSince(queueStart) * 1000
        precondition(duplicate && moved.count == 100 && removed.count == 99
                     && cleared.isEmpty && retryable.count == 100)

        let store = try HistoryStore(root: root)
        let ids = (0..<1000).map { _ in UUID() }
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let smallResult = TranscriptionResult(
            schemaVersion: "1.0", text: "stress history sample text",
            segments: [TranscriptionSegment(start: 0, end: 1, text: "sample")],
            engine: "whisper", language: "en", model: "stress",
            audioSeconds: 1, inferSeconds: 0.1, rtf: 0.1)

        let writeStart = Date()
        for (index, id) in ids.enumerated() {
            let text = index == 777 ? "needle-unique-in-history" : "stress history sample text"
            let result = index == 777
                ? TranscriptionResult(schemaVersion: "1.0", text: text,
                                      segments: smallResult.segments, engine: "whisper",
                                      language: "en", model: "stress",
                                      audioSeconds: 1, inferSeconds: 0.1, rtf: 0.1)
                : smallResult
            let record = HistoryRecord(
                taskID: id.uuidString, filename: String(format: "lecture-%04d.wav", index),
                filePath: "/tmp/stt-stress/lecture-\(index).wav", engine: "whisper",
                status: "completed", createdAt: baseDate,
                completedAt: baseDate.addingTimeInterval(Double(index)),
                audioSeconds: 1, inferSeconds: 0.1, language: "en",
                resultPath: nil, error: nil, fileSize: 1000, excerpt: text)
            try store.save(record: record, result: result)
        }
        let writeMs = Date().timeIntervalSince(writeStart) * 1000

        let loadStart = Date()
        let records = try store.load()
        let loadMs = Date().timeIntervalSince(loadStart) * 1000
        precondition(records.count == 1000)

        let nameStart = Date()
        let nameMatches = store.search("lecture-0500", in: records)
        let nameMs = Date().timeIntervalSince(nameStart) * 1000
        precondition(nameMatches.count == 1)

        let textStart = Date()
        let textMatches = store.search("needle-unique-in-history", in: records)
        let textMs = Date().timeIntervalSince(textStart) * 1000
        precondition(textMatches.count == 1)

        let largeText = String(repeating: "这是一段很长的本地转写文本，用于压力测试。", count: 120_000)
        let largeResult = TranscriptionResult(
            schemaVersion: "1.0", text: largeText, segments: nil, engine: "sensevoice",
            language: "zh", model: "stress", audioSeconds: 7200,
            inferSeconds: 10, rtf: 0.001)
        let largeID = UUID()
        let largeRecord = HistoryRecord(
            taskID: largeID.uuidString, filename: "large-result.wav",
            filePath: "/tmp/stt-stress/large-result.wav", engine: "sensevoice",
            status: "completed", createdAt: baseDate,
            completedAt: baseDate.addingTimeInterval(2000), audioSeconds: 7200,
            inferSeconds: 10, language: "zh", resultPath: nil, error: nil,
            fileSize: 5000, excerpt: "large")
        try store.save(record: largeRecord, result: largeResult)
        let largeStart = Date()
        let loadedLarge = try store.result(for: largeRecord)
        let largeMs = Date().timeIntervalSince(largeStart) * 1000
        precondition(loadedLarge.text.count == largeText.count)

        let deleteStart = Date()
        for id in ids.prefix(100) {
            try store.delete(id.uuidString, protectedIDs: [])
        }
        let deleteMs = Date().timeIntervalSince(deleteStart) * 1000
        let deleteCount = try store.load().count
        precondition(deleteCount == 901)

        let clearStart = Date()
        try store.clear(protectedIDs: [largeID.uuidString])
        let clearMs = Date().timeIntervalSince(clearStart) * 1000
        let remaining = try store.load()
        precondition(remaining.count == 1 && remaining[0].taskID == largeID.uuidString)
        precondition(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("results/\(largeID.uuidString).json").path))

        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let diskKB = directorySize(root) / 1024

        print(String(format: "queue100_ms=%.1f", queueMs))
        print(String(format: "history1000_write_ms=%.1f", writeMs))
        print(String(format: "history1000_load_ms=%.1f", loadMs))
        print(String(format: "search1000_name_ms=%.1f", nameMs))
        print(String(format: "search1000_text_ms=%.1f", textMs))
        print(String(format: "large_result_text_chars=%d read_ms=%.1f", largeText.count, largeMs))
        print(String(format: "delete100_ms=%.1f clear_ms=%.1f", deleteMs, clearMs))
        print("records_after_delete=\(deleteCount) records_after_clear=\(remaining.count)")
        print("max_rss_kb=\(usage.ru_maxrss) disk_kb=\(diskKB)")
        print("HistoryStress: all checks passed")
    }

    static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }
}

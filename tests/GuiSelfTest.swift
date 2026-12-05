import Foundation

@main
struct GuiSelfTest {
    static func main() {
        var failures = 0
        failures += testFragmentedJSONL()
        failures += testLiveJSONL()
        failures += testMalformedLine()
        failures += testNonZeroExit()
        failures += testForceKill()
        failures += testQueueLogic()
        failures += testHistoryStore()
        failures += testHistoryDeletionSafety()
        if failures == 0 {
            print("GuiSelfTest: all checks passed")
            exit(0)
        } else {
            print("GuiSelfTest: \(failures) failure(s)")
            exit(1)
        }
    }

    static func testFragmentedJSONL() -> Int {
        let script = """
        #!/bin/sh
        printf '{"schema_version":"1.0","task_id":"t1","type":"state","state":"prepro'
        sleep 0.2
        printf 'cessing"}\\n'
        printf '{"schema_version":"1.0","task_id":"t1","type":"result","result":{"schema_version":"1.0","text":"hi","segments":[],"engine":"fake","language":null,"model":"m","audio_seconds":1.0,"infer_seconds":0.1,"rtf":0.1}}\\n'
        """
        let result = run(script: script)
        let states = result.events.compactMap { $0.type == "state" ? $0.state : nil }
        let results = result.events.filter { $0.type == "result" }
        let ok = result.status == 0 && states.contains("preprocessing") && results.count == 1
        return report("fragmented JSONL", ok, result)
    }

    static func testLiveJSONL() -> Int {
        let code = """
        import json, time
        print(json.dumps({"schema_version":"1.0","task_id":"live","type":"state","state":"preprocessing"}), flush=True)
        time.sleep(1.5)
        print(json.dumps({"schema_version":"1.0","task_id":"live","type":"state","state":"transcribing"}), flush=True)
        """
        let result = execute(executable: "/usr/bin/python3",
                             arguments: ["-u", "-c", code], cleanup: nil, killAfter: nil)
        let ok = result.status == 0 && result.events.count == 2
            && (result.firstEventAt ?? 99) < 1.0
        return report("live JSONL", ok, result)
    }

    static func testMalformedLine() -> Int {
        let script = """
        #!/bin/sh
        printf 'this is not json\\n'
        printf '{"schema_version":"1.0","task_id":"t2","type":"state","state":"transcribing"}\\n'
        """
        let result = run(script: script)
        let ok = result.status == 0 && result.protocolErrors > 0
            && result.events.contains { $0.state == "transcribing" }
        return report("malformed line", ok, result)
    }

    static func testNonZeroExit() -> Int {
        let script = "#!/bin/sh\nexit 3\n"
        let result = run(script: script)
        let ok = result.status == 3 && result.events.isEmpty
        return report("non-zero exit", ok, result)
    }

    static func testForceKill() -> Int {
        let script = "#!/bin/sh\ntrap '' INT TERM\nsleep 30 &\nwait\n"
        let result = run(script: script, killAfter: 0.5)
        let ok = result.status != 0 && result.elapsed < 5.0
        return report("force kill", ok, result)
    }

    static func testQueueLogic() -> Int {
        var failures = 0
        func check(_ name: String, _ condition: Bool) {
            if condition { print("  ok   queue: \(name)") } else {
                print("  FAIL queue: \(name)"); failures += 1
            }
        }
        let base = URL(fileURLWithPath: "/tmp/stt-queue-test")
        let a = TranscriptionItem(url: base.appendingPathComponent("a.wav"))
        let b = TranscriptionItem(url: base.appendingPathComponent("b.wav"))
        let c = TranscriptionItem(url: base.appendingPathComponent("c.wav"))
        var running = TranscriptionItem(url: base.appendingPathComponent("run.wav"))
        running.state = .transcribing
        var failed = TranscriptionItem(url: base.appendingPathComponent("bad.wav"), engine: "whisper")
        failed.state = .failed
        failed.errorMessage = "boom"
        failed.result = TranscriptionResult(
            schemaVersion: "1.0", text: "partial", segments: nil, engine: "whisper",
            language: nil, model: "m", audioSeconds: 1, inferSeconds: 1, rtf: nil)
        let completed = TranscriptionItem(url: base.appendingPathComponent("done.wav"),
                                          state: .completed)
        let items = [a, b, c, running, failed, completed]

        check("duplicate waiting", QueueLogic.isDuplicate(a.url, in: items))
        check("terminal not duplicate", !QueueLogic.isDuplicate(completed.url, in: items))
        let removed = QueueLogic.removingWaiting(b.id, from: items)
        check("remove waiting only", removed.count == items.count - 1
              && !removed.contains(where: { $0.id == b.id }))
        check("remove running is no-op",
              QueueLogic.removingWaiting(running.id, from: items).count == items.count)
        let cleared = QueueLogic.clearingWaiting(items)
        check("clear waiting", cleared.count == 3
              && !cleared.contains(where: { $0.state == .waiting }))
        let moved = QueueLogic.movingWaiting(a.id, offset: 1, in: items)
        let waiting = moved.filter { $0.state == .waiting }
        check("move waiting", waiting.map(\.id) == [b.id, a.id, c.id])
        let retried = QueueLogic.retrying(failed.id, in: items)
        let retry = retried.first { $0.id == failed.id }
        check("retry resets failed", retry?.state == .waiting && retry?.result == nil
              && retry?.errorMessage == nil && retry?.engine == "whisper")
        check("retry completed no-op",
              QueueLogic.retrying(completed.id, in: items).first { $0.id == completed.id }?.state == .completed)
        check("next waiting", QueueLogic.nextWaiting(items)?.id == a.id)
        return failures
    }

    static func testHistoryStore() -> Int {
        var failures = 0
        func check(_ name: String, _ condition: Bool) {
            if condition { print("  ok   history: \(name)") } else {
                print("  FAIL history: \(name)"); failures += 1
            }
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stt-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let store = try HistoryStore(root: root)
            let id = UUID()
            let audio = root.appendingPathComponent("source.wav")
            try Data("audio".utf8).write(to: audio)
            let result = TranscriptionResult(
                schemaVersion: "1.0", text: "hello history searchable text",
                segments: [TranscriptionSegment(start: 0, end: 1, text: "hello")],
                engine: "whisper", language: "en", model: "m",
                audioSeconds: 1.5, inferSeconds: 0.4, rtf: 0.2)
            let record = makeRecord(id: id, audio: audio, filename: "lecture one.wav",
                                    status: "completed", result: result)
            try store.save(record: record, result: result)
            check("save one", try store.load().count == 1)
            let restarted = try HistoryStore(root: root)
            let loaded = try restarted.load()
            check("restart load", loaded.count == 1 && loaded[0].taskID == id.uuidString)
            check("result load", try restarted.result(for: loaded[0]).text == result.text)
            check("search filename", restarted.search("lecture", in: loaded).count == 1)
            check("search text", restarted.search("searchable", in: loaded).count == 1)
            check("search miss", restarted.search("nothing", in: loaded).isEmpty)

            // A completed result must never be overwritten by a duplicate save.
            let replacement = TranscriptionResult(
                schemaVersion: "1.0", text: "replacement", segments: nil, engine: "whisper",
                language: nil, model: "m", audioSeconds: 1, inferSeconds: 1, rtf: nil)
            try restarted.save(record: record, result: replacement)
            check("completed protected",
                  try restarted.result(for: loaded[0]).text == result.text)
            check("no duplicate", try restarted.load().count == 1)

            // Failed then retried successfully: same task id, no duplicate record.
            let failedID = UUID()
            let failed = makeRecord(id: failedID, audio: audio, filename: "bad.wav",
                                    status: "failed", result: nil)
            try restarted.save(record: failed, result: nil)
            let completed = makeRecord(id: failedID, audio: audio, filename: "bad.wav",
                                       status: "completed", result: result)
            try restarted.save(record: completed, result: result)
            let afterRetry = try restarted.load()
            check("retry updates same id", afterRetry.count == 2
                  && afterRetry.first(where: { $0.taskID == failedID.uuidString })?.status == "completed")

            // Original audio can be deleted; the result remains readable.
            try FileManager.default.removeItem(at: audio)
            check("audio deleted", try restarted.result(for: loaded[0]).text == result.text)

            // Missing result file is detectable but does not hide the record.
            let missingID = UUID()
            let missing = makeRecord(id: missingID, audio: audio, filename: "missing.wav",
                                     status: "completed", result: result)
            try restarted.save(record: missing, result: result)
            let missingResult = root.appendingPathComponent("results/\(missingID.uuidString).json")
            try FileManager.default.removeItem(at: missingResult)
            let missingRecord = try restarted.load().first { $0.taskID == missingID.uuidString }
            check("missing record remains", missingRecord != nil)
            var missingThrew = false
            if let missingRecord {
                do { _ = try restarted.result(for: missingRecord) } catch { missingThrew = true }
            }
            check("missing result throws", missingThrew)

            // Corrupt record is quarantined; other records stay usable.
            let corruptID = UUID()
            let corruptDir = root.appendingPathComponent("records")
            try Data("not json".utf8).write(to: corruptDir.appendingPathComponent("\(corruptID.uuidString).json"))
            _ = try restarted.load()
            let quarantine = corruptDir.appendingPathComponent("quarantine")
            let quarantined = (try? FileManager.default.contentsOfDirectory(atPath: quarantine.path)) ?? []
            check("corrupt quarantined", !quarantined.isEmpty)

            // Delete removes both manifest and result.
            try restarted.delete(missingID.uuidString, protectedIDs: [])
            check("delete record", try restarted.load().first { $0.taskID == missingID.uuidString } == nil)
            check("delete result", !FileManager.default.fileExists(atPath: missingResult.path))

            // Clear keeps protected IDs and removes their result files.
            let keepID = UUID()
            let keep = makeRecord(id: keepID, audio: audio, filename: "keep.wav",
                                  status: "completed", result: result)
            try restarted.save(record: keep, result: result)
            try restarted.clear(protectedIDs: [keepID.uuidString])
            let remaining = try restarted.load()
            check("clear protected", remaining.count == 1 && remaining[0].taskID == keepID.uuidString)
            check("clear result", try restarted.result(for: remaining[0]).text == result.text)
            var protectedThrew = false
            do {
                try restarted.delete(keepID.uuidString, protectedIDs: [keepID.uuidString])
            } catch { protectedThrew = true }
            check("protected delete refused", protectedThrew)

            // Atomic writes should leave no temporary siblings behind.
            let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: corruptDir.path)) ?? []
            check("no temp files", !leftovers.contains(where: { $0.contains("tmp") }))
        } catch {
            print("  FAIL history: unexpected error \(error)")
            failures += 1
        }
        return failures
    }

    static func testHistoryDeletionSafety() -> Int {
        var failures = 0
        func check(_ name: String, _ condition: Bool) {
            if condition { print("  ok   history: \(name)") } else {
                print("  FAIL history: \(name)"); failures += 1
            }
        }
        let appRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("stt-app-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: appRoot) }
        do {
            try FileManager.default.createDirectory(at: appRoot, withIntermediateDirectories: true)
            let config = appRoot.appendingPathComponent("config.json")
            let model = appRoot.appendingPathComponent("models/model.bin")
            try FileManager.default.createDirectory(
                at: model.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{\"sttRoot\":\"/tmp\"}".utf8).write(to: config)
            try Data("model".utf8).write(to: model)

            let store = try HistoryStore(root: appRoot.appendingPathComponent("history"))
            let id = UUID()
            let result = TranscriptionResult(
                schemaVersion: "1.0", text: "safe delete", segments: nil, engine: "whisper",
                language: nil, model: "m", audioSeconds: 1, inferSeconds: 1, rtf: nil)
            let record = makeRecord(id: id, audio: appRoot.appendingPathComponent("audio.wav"),
                                    filename: "audio.wav", status: "completed", result: result)
            try store.save(record: record, result: result)
            try store.delete(id.uuidString, protectedIDs: [])
            check("config survives delete", FileManager.default.fileExists(atPath: config.path))
            check("model survives delete", FileManager.default.fileExists(atPath: model.path))

            try store.save(record: record, result: result)
            try store.clear(protectedIDs: [])
            check("config survives clear", FileManager.default.fileExists(atPath: config.path))
            check("model survives clear", FileManager.default.fileExists(atPath: model.path))
        } catch {
            print("  FAIL history deletion safety: \(error)")
            failures += 1
        }
        return failures
    }

    static func makeRecord(id: UUID, audio: URL, filename: String, status: String,
                           result: TranscriptionResult?) -> HistoryRecord {
        HistoryRecord(
            taskID: id.uuidString, filename: filename, filePath: audio.path,
            engine: "whisper", status: status,
            createdAt: Date(timeIntervalSince1970: 1000),
            completedAt: Date(timeIntervalSince1970: 1001),
            audioSeconds: result?.audioSeconds, inferSeconds: result?.inferSeconds,
            language: result?.language, resultPath: nil,
            error: status == "failed" ? "boom" : nil, fileSize: 5,
            excerpt: result?.text)
    }

    struct RunResult {
        var events: [EventEnvelope] = []
        var status: Int32 = -1
        var tail = ""
        var protocolErrors = 0
        var elapsed: TimeInterval = 0
        var firstEventAt: TimeInterval?
    }

    static func run(script: String, killAfter: TimeInterval? = nil) -> RunResult {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gui-selftest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scriptURL = directory.appendingPathComponent("fake-backend.sh")
        try? script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                               ofItemAtPath: scriptURL.path)
        return execute(executable: "/bin/sh", arguments: [scriptURL.path],
                       cleanup: directory, killAfter: killAfter)
    }

    static func execute(executable: String, arguments: [String],
                        cleanup: URL?, killAfter: TimeInterval?) -> RunResult {
        let run = TranscriptionRun(executable: executable, arguments: arguments)
        let semaphore = DispatchSemaphore(value: 0)
        var result = RunResult()
        let start = Date()

        run.onEvent = { (event: EventEnvelope) in
            if result.firstEventAt == nil {
                result.firstEventAt = Date().timeIntervalSince(start)
            }
            result.events.append(event)
        }
        run.onProtocolError = { (_: String) in result.protocolErrors += 1 }
        run.onExit = { (status: Int32, tail: String) in
            result.status = status
            result.tail = tail
            result.elapsed = Date().timeIntervalSince(start)
            semaphore.signal()
        }
        do {
            try run.start()
        } catch {
            print("GuiSelfTest: could not start fake backend: \(error)")
            result.status = -1
            return result
        }
        if let killAfter {
            DispatchQueue.global().asyncAfter(deadline: .now() + killAfter) {
                run.forceKill()
            }
        }
        _ = semaphore.wait(timeout: .now() + 10)
        if let cleanup {
            try? FileManager.default.removeItem(at: cleanup)
        }
        return result
    }

    static func report(_ name: String, _ ok: Bool, _ result: RunResult) -> Int {
        if ok {
            print("  ok   \(name)")
            return 0
        }
        print("  FAIL \(name): status=\(result.status) events=\(result.events.count) "
              + "protocolErrors=\(result.protocolErrors) elapsed=\(result.elapsed) "
              + "tail=\(result.tail.prefix(120))")
        return 1
    }
}

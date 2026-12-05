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

        run.onEvent = { event in
            if result.firstEventAt == nil {
                result.firstEventAt = Date().timeIntervalSince(start)
            }
            result.events.append(event)
        }
        run.onProtocolError = { _ in result.protocolErrors += 1 }
        run.onExit = { status, tail in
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

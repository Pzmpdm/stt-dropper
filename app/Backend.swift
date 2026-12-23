import Foundation
import Darwin

enum BackendRoot {
    static func resolve() -> String {
        if let env = ProcessInfo.processInfo.environment["STT_ROOT"], !env.isEmpty {
            return env
        }
        let config = NSHomeDirectory() + "/Library/Application Support/stt-dropper/config.json"
        if let data = FileManager.default.contents(atPath: config),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let root = object["sttRoot"] as? String, !root.isEmpty {
            return root
        }
        return NSHomeDirectory() + "/.local/share/stt"
    }

    static func python(_ root: String) -> String { root + "/.venv/bin/python" }
    static func script(_ root: String) -> String { root + "/server.py" }
}

enum EngineCatalogLoader {
    static func load(root: String) throws -> EngineCatalog {
        let result = try ProcessRunner.capture(
            executable: BackendRoot.python(root),
            arguments: [BackendRoot.script(root), "--engines"])
        guard result.status == 0 else {
            throw BackendFailure(message: result.stderr.isEmpty
                                 ? "engine query failed with status \(result.status)"
                                 : result.stderr)
        }
        let payload: EngineCatalogPayload
        do {
            payload = try JSONCoding.decoder.decode(EngineCatalogPayload.self, from: result.stdout)
        } catch {
            throw BackendFailure(message: "cannot read engine catalog: \(error.localizedDescription)")
        }
        guard payload.schemaVersion == "1.0" else {
            throw BackendFailure(message: "unsupported engine catalog schema \(payload.schemaVersion)")
        }
        let order = ["whisper": 0, "qwen": 1, "sensevoice": 2]
        let engines = payload.engines.map { key, value in
            EngineInfo(id: key, status: value.status, available: value.available,
                       model: value.model, capabilities: value.capabilities)
        }.sorted { lhs, rhs in
            let left = order[lhs.id] ?? 99
            let right = order[rhs.id] ?? 99
            return left == right ? lhs.id < rhs.id : left < right
        }
        return EngineCatalog(queueWorker: payload.queueWorker == true, modelsDir: payload.modelsDir, engines: engines)
    }
}

enum ProcessRunner {
    struct Captured {
        let status: Int32
        let stdout: Data
        let stderr: String
    }

    static func capture(executable: String, arguments: [String]) throws -> Captured {
        let process = Process()
        let out = Pipe()
        let err = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            throw BackendFailure(message: "cannot start \(executable): \(error.localizedDescription)")
        }
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderrData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: stderrData, encoding: .utf8) ?? ""
        return Captured(status: process.terminationStatus, stdout: stdout,
                        stderr: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

final class TranscriptionRun {
    let executable: String
    let arguments: [String]

    private let process = Process()
    private let inputPipe: Pipe?
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let callbackQueue = DispatchQueue(label: "stt.run.callbacks")
    private let stderrLock = NSLock()
    private var stderrLines: [String] = []
    private let errorLock = NSLock()
    private var protocolErrors: [String] = []

    var onEvent: ((EventEnvelope) -> Void)?
    var onExit: ((Int32, String) -> Void)?
    var onProtocolError: ((String) -> Void)?

    init(executable: String, arguments: [String], interactive: Bool = false) {
        inputPipe = interactive ? Pipe() : nil
        self.executable = executable
        self.arguments = arguments
    }

    var isRunning: Bool { process.isRunning }

    var protocolErrorCount: Int {
        errorLock.lock()
        defer { errorLock.unlock() }
        return protocolErrors.count
    }

    func start() throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let inputPipe {
            let fd = inputPipe.fileHandleForWriting.fileDescriptor
            // A worker may exit just before the next request. Report EPIPE rather
            // than terminating the entire GUI with SIGPIPE.
            guard fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else {
                throw BackendFailure(message: "cannot configure worker input")
            }
            process.standardInput = inputPipe
        }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            throw BackendFailure(message: "cannot start backend: \(error.localizedDescription)")
        }

        let group = DispatchGroup()
        readStream(stdoutPipe.fileHandleForReading, isStdout: true, group: group)
        readStream(stderrPipe.fileHandleForReading, isStdout: false, group: group)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.process.waitUntilExit()
            group.wait()
            let status = self.process.terminationStatus
            let tail = self.stderrTail()
            self.callbackQueue.async {
                self.onExit?(status, tail)
            }
        }
    }

    var isWorker: Bool { inputPipe != nil }

    func send(task: UUID, url: URL, engine: String) throws {
        guard let inputPipe, process.isRunning else {
            throw BackendFailure(message: "transcription worker exited")
        }
        var line = try JSONSerialization.data(withJSONObject: [
            "task_id": task.uuidString, "audio_path": url.path, "engine": engine
        ])
        line.append(0x0A)
        try inputPipe.fileHandleForWriting.write(contentsOf: line)
    }

    func finishInput() {
        try? inputPipe?.fileHandleForWriting.close()
    }

    /// SIGINT: let the Python runner cancel and clean up.
    func cancel() {
        guard process.isRunning else { return }
        process.interrupt()
    }

    /// Last resort: kill this task's process tree only (never killall).
    func forceKill() {
        guard process.isRunning else { return }
        let rootPID = process.processIdentifier
        guard rootPID > 0 else { return }
        let children = Self.descendantPIDs(of: rootPID)
        for pid in children.reversed() {
            kill(pid, SIGKILL)
        }
        kill(rootPID, SIGKILL)
    }

    private func readStream(_ handle: FileHandle, isStdout: Bool, group: DispatchGroup) {
        group.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { group.leave() }
            guard let self else { return }
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                guard !chunk.isEmpty else { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    if let line = String(data: lineData, encoding: .utf8) {
                        self.handle(line: line, isStdout: isStdout)
                    }
                }
            }
            if !buffer.isEmpty, let line = String(data: buffer, encoding: .utf8),
               !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.handle(line: line, isStdout: isStdout)
            }
        }
    }

    private func handle(line: String, isStdout: Bool) {
        if isStdout {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            do {
                let event = try JSONCoding.decoder.decode(EventEnvelope.self, from: Data(line.utf8))
                callbackQueue.async { self.onEvent?(event) }
            } catch {
                errorLock.lock()
                protocolErrors.append(line)
                errorLock.unlock()
                let lineCopy = line
                callbackQueue.async { self.onProtocolError?(lineCopy) }
            }
            return
        }
        stderrLock.lock()
        stderrLines.append(line)
        if stderrLines.count > 40 {
            stderrLines.removeFirst(stderrLines.count - 40)
        }
        stderrLock.unlock()
    }

    func stderrTail(maxLines: Int = 6) -> String {
        stderrLock.lock()
        defer { stderrLock.unlock() }
        return stderrLines.suffix(maxLines).joined(separator: "\n")
    }

    private static func descendantPIDs(of root: Int32) -> [Int32] {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid="]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        var parents: [Int32: [Int32]] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else {
                continue
            }
            parents[ppid, default: []].append(pid)
        }
        var result: [Int32] = []
        var queue = parents[root] ?? []
        while let pid = queue.popLast() {
            result.append(pid)
            queue.append(contentsOf: parents[pid] ?? [])
        }
        return result
    }
}

enum BackendExport {
    static func export(resultData: Data, format: ExportFormat, to destination: URL, root: String) throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stt-export-\(UUID().uuidString).json")
        try resultData.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }

        let result = try ProcessRunner.capture(
            executable: BackendRoot.python(root),
            arguments: [BackendRoot.script(root), "--export-result", temp.path,
                        "--format", format.rawValue, "--output", destination.path])
        guard result.status == 0 else {
            throw BackendFailure(message: result.stderr.isEmpty
                                 ? "export failed with status \(result.status)"
                                 : result.stderr)
        }
    }
}

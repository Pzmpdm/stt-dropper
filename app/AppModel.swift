import AppKit
import AVFoundation
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    @Published var items: [TranscriptionItem] = []
    @Published var engine: String
    @Published var engines: [EngineInfo] = []
    @Published var modelsDir: String = ""
    @Published var engineError: String?
    @Published var showSettings = false
    @Published var showSegments: Bool
    @Published var exportError: String?
    @Published var exportMessage: String?
    @Published var isRunning = false
    @Published var expandedItems: Set<UUID> = []
    @Published var notice: String?
    @Published var history: [HistoryRecord] = []
    @Published var filteredHistory: [HistoryRecord] = []
    @Published var historyQuery = ""
    @Published var historyError: String?
    @Published var showHistory = false
    @Published var selectedHistoryID: String?
    @Published var historyResult: TranscriptionResult?
    @Published var historyDetailError: String?
    @Published var clearHistoryConfirm = false

    let root: String
    private var run: TranscriptionRun?
    private var idleWorker: TranscriptionRun?
    private var workerSupported = false
    private var catalogPending = false
    private var rejectedWorkerItem = false
    private var activeItemID: UUID?
    private var token: UUID?
    private var backendTaskID: String?
    private var cancelRequested = false
    private var exportInFlight = false
    private var forceTimer: DispatchWorkItem?
    private var launchHandled = false
    private var terminationObserver: NSObjectProtocol?
    private var activityToken: NSObjectProtocol?
    private var historyStore: HistoryStore?
    private var pendingHistoryWrites = 0
    private var historySearchToken = UUID()
    private var historyDetailToken = UUID()
    private var historySearchWorkItem: DispatchWorkItem?

    // Internal automation hooks (used by the GUI smoke test, not shown in the UI).
    var autoQuit = false
    var outPath: String?
    var outDir: String?
    var saveResultPath: String?
    var exportAfter: String?
    var exportTo: String?
    var cancelAfter: Double?
    var retryFailedOnce = false

    init(root: String = BackendRoot.resolve(), refresh: Bool = true) {
        self.root = root
        self.engine = UserDefaults.standard.string(forKey: "engine") ?? "auto"
        self.showSegments = (UserDefaults.standard.object(forKey: "showSegments") as? Bool) ?? true
        if refresh {
            do {
                let store = try HistoryStore()
                historyStore = store
                history = try store.load()
                filteredHistory = history
            } catch {
                historyError = error.localizedDescription
            }
            refreshEngines()
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.forceShutdown()
            }
        }
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
    }

    var selectedEngineInfo: EngineInfo? {
        engine == "auto" ? nil : engineInfo(engine)
    }

    func engineReady(for name: String) -> Bool {
        if name == "auto" {
            return engines.isEmpty || engines.contains(where: { $0.available })
        }
        guard let info = engineInfo(name) else { return engines.isEmpty }
        return info.available
    }

    var engineReady: Bool {
        engineReady(for: engine)
    }

    var canStart: Bool {
        guard !catalogPending, !isRunning, let next = QueueLogic.nextWaiting(items) else { return false }
        return engineReady(for: next.engine)
    }

    var waitingCount: Int {
        QueueLogic.waitingCount(items)
    }

    var historySelectedRecord: HistoryRecord? {
        guard let id = selectedHistoryID else { return nil }
        return history.first { $0.taskID == id }
    }

    var completedCount: Int {
        items.filter { $0.result != nil }.count
    }

    func engineInfo(_ id: String) -> EngineInfo? {
        engines.first { $0.id == id }
    }

    func refreshEngines() {
        let root = self.root
        engineError = nil
        catalogPending = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let catalog = try EngineCatalogLoader.load(root: root)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.catalogPending = false
                    self.workerSupported = catalog.queueWorker
                    self.engines = catalog.engines
                    self.modelsDir = catalog.modelsDir
                    self.engineError = nil
                    if self.engine != "auto" && !catalog.engines.contains(where: { $0.id == self.engine }) {
                        self.engine = "auto"
                    }
                    self.pump()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.catalogPending = false
                    self.workerSupported = false
                    self.engineError = error.localizedDescription
                    self.pump()
                }
            }
        }
    }

    func add(urls: [URL], engine override: String? = nil) {
        guard !urls.isEmpty else { return }
        notice = nil
        var duplicates = 0
        let selected = override ?? engine
        for url in urls where !append(url: url, engine: selected) {
            duplicates += 1
        }
        if duplicates > 0 {
            notice = "已跳过 \(duplicates) 个重复文件"
        }
        pump()
    }

    @discardableResult
    private func append(url: URL, engine name: String) -> Bool {
        guard !QueueLogic.isDuplicate(url, in: items) else { return false }
        let item = TranscriptionItem(
            url: url, engine: name,
            fileSize: Self.fileSize(url),
            audioSeconds: nil)
        items.append(item)
        probeDuration(itemID: item.id, url: url)
        return true
    }

    func updateWaitingEngine() {
        for index in items.indices where items[index].state == .waiting {
            items[index].engine = engine
        }
        pump()
    }

    func removeWaiting(_ id: UUID) {
        let before = items.count
        items = QueueLogic.removingWaiting(id, from: items)
        if items.count != before {
            notice = "已删除等待任务"
        }
    }

    func clearWaiting() {
        let removed = QueueLogic.waitingCount(items)
        items = QueueLogic.clearingWaiting(items)
        if removed > 0 {
            notice = "已清空 \(removed) 个等待任务"
        }
    }

    func moveWaiting(_ id: UUID, offset: Int) {
        items = QueueLogic.movingWaiting(id, offset: offset, in: items)
    }

    func retry(_ id: UUID) {
        items = QueueLogic.retrying(id, in: items)
        pump()
    }

    func fileSizeText(_ item: TranscriptionItem) -> String? {
        guard let size = item.fileSize else { return nil }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    func startQueued() {
        pump()
    }

    func pump() {
        guard run == nil, !catalogPending else { return }
        guard let next = QueueLogic.nextWaiting(items) else {
            releaseIdleWorker()
            quitIfDone()
            return
        }
        guard engineReady(for: next.engine) else {
            releaseIdleWorker()
            return
        }
        start(itemID: next.id)
    }

    private func start(itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let url = items[index].url
        let engineName = items[index].engine
        items[index].state = .waiting
        items[index].phase = "等待"
        items[index].progress = nil
        items[index].determinate = false
        items[index].startedAt = Date()
        items[index].result = nil
        items[index].errorMessage = nil
        items[index].isCancelling = false

        let warm = workerSupported && (engineName == "qwen" || engineName == "auto")
        let reuse = warm && idleWorker?.isRunning == true
        let run: TranscriptionRun
        if reuse, let idleWorker {
            run = idleWorker
            self.idleWorker = nil
        } else {
            releaseIdleWorker()
            let script = BackendRoot.script(root)
            run = TranscriptionRun(
                executable: BackendRoot.python(root),
                arguments: warm ? [script, "--queue-worker"]
                                : [script, "--cli", url.path, "--engine", engineName, "--jsonl"],
                interactive: warm)
        }
        let currentToken = UUID()
        self.token = currentToken
        self.activeItemID = itemID
        self.backendTaskID = warm ? currentToken.uuidString : nil
        self.rejectedWorkerItem = false
        self.cancelRequested = false
        self.run = run
        self.isRunning = true

        if !reuse {
            // Install once per process; consult the active item only on the main
            // queue. Reassigning callbacks between files races the pipe reader.
            run.onEvent = { [weak self, weak run] event in
                DispatchQueue.main.async {
                    guard let self, let run, self.run === run,
                          let token = self.token, let item = self.activeItemID else { return }
                    if run.isWorker {
                        guard !self.rejectedWorkerItem, event.taskId == token.uuidString else { return }
                    }
                    self.handle(event, token: token, itemID: item)
                    if run.isWorker && event.type == "result" && !self.cancelRequested
                        && !self.rejectedWorkerItem {
                        guard self.items.first(where: { $0.id == item })?.result != nil else {
                            self.failIncompatible(itemID: item, message: "后端返回了无效的转写结果")
                            return
                        }
                        // A worker result is the last message for this request,
                        // emitted after the runner has finished cleanup.
                        self.idleWorker = run
                        self.processExited(0, "", token: token, itemID: item)
                    }
                }
            }
            run.onExit = { [weak self, weak run] status, tail in
                DispatchQueue.main.async {
                    guard let self, let run, self.run === run,
                          let token = self.token, let item = self.activeItemID else { return }
                    self.processExited(status, tail, token: token, itemID: item)
                }
            }
            run.onProtocolError = { [weak self, weak run] _ in
                DispatchQueue.main.async {
                    guard let self, let run, run.isWorker, self.run === run,
                          let item = self.activeItemID else { return }
                    self.failIncompatible(itemID: item, message: "无法解析后端工作进程的消息")
                }
            }
        }

        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Local transcription is running")

        do {
            if !reuse { try run.start() }
            if warm { try run.send(task: currentToken, url: url, engine: engineName) }
        } catch {
            run.finishInput()
            if run.isRunning {
                failIncompatible(itemID: itemID, message: error.localizedDescription)
                return // finalize only after this process actually exits
            }
            items[index].state = .failed
            items[index].phase = "失败"
            items[index].errorMessage = error.localizedDescription
            self.run = nil
            self.token = nil
            self.activeItemID = nil
            self.isRunning = false
            endActivity()
            persistHistory(items[index], result: nil)
            pump()
            return
        }

        if let delay = cancelAfter {
            cancelAfter = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.cancelCurrent()
            }
        }
    }

    private func handle(_ event: EventEnvelope, token: UUID, itemID: UUID) {
        guard token == self.token, activeItemID == itemID,
              let index = items.firstIndex(where: { $0.id == itemID }) else { return }

        if let schema = event.schemaVersion, schema != "1.0" {
            failIncompatible(itemID: itemID, message: "不兼容的协议版本 \(schema)")
            return
        }
        if let backendID = event.taskId {
            if backendTaskID == nil {
                backendTaskID = backendID
            } else if backendTaskID != backendID {
                return  // stale event from another task
            }
        }

        var item = items[index]
        switch event.type {
        case "state":
            guard let state = TaskState.fromBackend(event.state) else { return }
            if state == .completed {
                if cancelRequested {
                    item.state = .cancelled
                    item.phase = "已取消"
                    item.result = nil
                } else if run?.isWorker == true {
                    // Worker cleanup and the final result are still pending.
                    item.state = .transcribing
                    item.phase = "收尾中"
                } else {
                    item.state = .completed
                    item.phase = "完成"
                }
            } else if state == .cancelled {
                item.state = .cancelled
                item.phase = "已取消"
                item.result = nil
                item.isCancelling = false
            } else if state == .failed {
                item.state = .failed
                item.phase = "失败"
                if let message = event.message, !message.isEmpty {
                    item.errorMessage = message
                }
            } else {
                item.state = state
                item.phase = event.message ?? state.label
                if let workdir = event.workdir {
                    item.workdir = workdir
                }
            }
            items[index] = item

        case "progress":
            guard !cancelRequested else { return }
            if event.determinate == true, let progress = event.progress {
                item.determinate = true
                item.progress = progress
            } else {
                item.determinate = false
            }
            if let label = event.label {
                item.phase = label
            }
            items[index] = item

        case "result":
            if cancelRequested {
                item.state = .cancelled
                item.phase = "已取消"
                item.result = nil
                items[index] = item
                return
            }
            guard item.state != .cancelled, item.state != .failed else { return }
            guard let result = event.result else { return }
            guard result.schemaVersion == "1.0" else {
                failIncompatible(itemID: itemID, message: "不兼容的结果版本 \(result.schemaVersion)")
                return
            }
            guard item.result == nil else { return }
            item.result = result
            item.state = .completed
            item.phase = "完成"
            item.audioSeconds = result.audioSeconds
            items[index] = item
            didReceiveResult(itemID: itemID, result: result)

        case "error":
            if cancelRequested {
                item.state = .cancelled
                item.phase = "已取消"
            } else {
                item.state = .failed
                item.phase = "失败"
                item.errorMessage = event.message ?? "转写失败"
            }
            items[index] = item

        default:
            return  // unknown event types are ignored
        }
    }

    private func failIncompatible(itemID: UUID, message: String) {
        if run?.isWorker == true { rejectedWorkerItem = true }
        if let index = items.firstIndex(where: { $0.id == itemID }) {
            items[index].state = .failed
            items[index].phase = "失败"
            items[index].errorMessage = message
        }
        run?.forceKill()
    }

    private func didReceiveResult(itemID: UUID, result: TranscriptionResult) {
        if let outPath {
            try? (result.text + "\n").write(toFile: outPath, atomically: true, encoding: .utf8)
        }
        if let outDir {
            let directory = URL(fileURLWithPath: outDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let item = items.first(where: { $0.id == itemID }) {
                let target = directory.appendingPathComponent(
                    item.url.deletingPathExtension().lastPathComponent + ".txt")
                try? (result.text + "\n").write(to: target, atomically: true, encoding: .utf8)
            }
        }
        if let saveResultPath, let data = try? JSONCoding.encoder.encode(result) {
            try? data.write(to: URL(fileURLWithPath: saveResultPath))
        }
        if let formatName = exportAfter, let destination = exportTo,
           let format = ExportFormat(rawValue: formatName) {
            exportAfter = nil
            exportTo = nil
            performExport(result, format: format, to: URL(fileURLWithPath: destination))
        }
    }

    private func processExited(_ status: Int32, _ tail: String, token: UUID, itemID: UUID) {
        guard token == self.token, activeItemID == itemID else { return }
        let protocolErrors = run?.protocolErrorCount ?? 0
        forceTimer?.cancel()
        forceTimer = nil

        var retryAfterExit = false
        if let index = items.firstIndex(where: { $0.id == itemID }) {
            var item = items[index]
            if cancelRequested || item.state == .cancelled {
                item.state = .cancelled
                item.phase = "已取消"
                item.result = nil
                item.errorMessage = nil
                item.isCancelling = false
            } else if item.state == .completed && item.result != nil {
                // keep the completed result
            } else if item.state == .failed {
                if (item.errorMessage ?? "").isEmpty {
                    item.errorMessage = tail.isEmpty ? "后端退出码 \(status)" : tail
                }
                if retryFailedOnce {
                    retryFailedOnce = false
                    retryAfterExit = true
                }
            } else {
                item.state = .failed
                item.phase = "失败"
                if protocolErrors > 0 {
                    item.errorMessage = "协议解析失败 \(protocolErrors) 行；后端退出码 \(status)"
                } else {
                    item.errorMessage = tail.isEmpty ? "后端退出码 \(status)" : tail
                }
            }
            if cancelRequested || rejectedWorkerItem || item.state == .cancelled {
                if let workdir = item.workdir {
                    Self.removeWorkdir(workdir)
                }
                item.workdir = nil
            }
            items[index] = item
            if item.state == .completed, let result = item.result {
                persistHistory(item, result: result)
            } else if item.state == .failed {
                persistHistory(item, result: nil)
            }
            if retryAfterExit {
                items = QueueLogic.retrying(itemID, in: items)
            }
        }

        self.run = nil
        self.activeItemID = nil
        self.token = nil
        self.backendTaskID = nil
        self.cancelRequested = false
        self.isRunning = false
        endActivity()
        pump()
        quitIfDone()
    }

    func cancelCurrent() {
        guard !cancelRequested else { return }
        guard let run, let itemID = activeItemID,
              let index = items.firstIndex(where: { $0.id == itemID }),
              !items[index].state.isTerminal else { return }
        cancelRequested = true
        items[index].isCancelling = true
        items[index].phase = "取消中"
        run.finishInput() // EOF also retires a worker between requests.
        run.cancel()

        let currentToken = token
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.token == currentToken, let run = self.run, run.isRunning else {
                return
            }
            run.forceKill()
            if let index = self.items.firstIndex(where: { $0.id == itemID }) {
                self.items[index].phase = "强制结束"
            }
            self.cleanupWorkdir(itemID: itemID)
        }
        forceTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func endActivity() {
        if let activityToken {
            ProcessInfo.processInfo.endActivity(activityToken)
            self.activityToken = nil
        }
    }

    private func releaseIdleWorker() {
        idleWorker?.finishInput()
        idleWorker = nil
    }

    private func forceShutdown() {
        releaseIdleWorker()
        run?.finishInput()
        run?.forceKill()
        for item in items {
            if let workdir = item.workdir {
                Self.removeWorkdir(workdir)
            }
        }
        endActivity()
    }

    func clear() {
        guard !isRunning else { return }
        items.removeAll()
    }

    func copyAll() {
        let text = items.compactMap { item -> String? in
            guard let result = item.result else { return nil }
            return "## \(item.url.lastPathComponent)\n\(result.text)"
        }.joined(separator: "\n\n")
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        exportMessage = "已复制全文"
    }

    func copy(_ item: TranscriptionItem) {
        guard let text = item.result?.text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        exportMessage = "已复制"
    }

    func isExpanded(_ id: UUID) -> Bool {
        expandedItems.contains(id)
    }

    func toggleExpanded(_ id: UUID) {
        if expandedItems.contains(id) {
            expandedItems.remove(id)
        } else {
            expandedItems.insert(id)
        }
    }

    func canExport(_ item: TranscriptionItem, _ format: ExportFormat) -> Bool {
        guard let result = item.result else { return false }
        return !format.requiresSegments || result.hasSegments
    }

    // MARK: - History

    private static func showLog(_ message: String) {
        let path = "/tmp/stt-show.log"
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile(); handle.write(Data((message + "\n").utf8)); try? handle.close()
        }
    }

    func presentHistory() {
        Self.showLog("presentHistory history=\(history.count)")
        showHistory = true
        if selectedHistoryID == nil, let first = filteredHistory.first {
            selectHistory(first.taskID)
        }
    }

    func loadHistory() {
        guard let store = historyStore else { return }
        do {
            history = try store.load()
            historyError = nil
            if historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                filteredHistory = history
            } else {
                setHistoryQuery(historyQuery)
            }
        } catch {
            historyError = error.localizedDescription
        }
    }

    func setHistoryQuery(_ query: String) {
        historyQuery = query
        historySearchWorkItem?.cancel()
        let token = UUID()
        historySearchToken = token
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let store = historyStore else {
            filteredHistory = history
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.historySearchToken == token else { return }
            let records = self.history
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let matches = store.search(trimmed, in: records)
                DispatchQueue.main.async {
                    guard let self, self.historySearchToken == token else { return }
                    self.filteredHistory = matches
                }
            }
        }
        historySearchWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    func selectHistory(_ id: String?) {
        selectedHistoryID = id
        historyResult = nil
        historyDetailError = nil
        let token = UUID()
        historyDetailToken = token

        guard let id, let record = history.first(where: { $0.taskID == id }) else { return }
        guard record.isCompleted else {
            historyDetailError = record.error ?? "任务失败"
            return
        }
        guard let store = historyStore else {
            historyDetailError = "历史存储不可用"
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: Result<TranscriptionResult, Error>
            do {
                outcome = .success(try store.result(for: record))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self, self.historyDetailToken == token,
                      self.selectedHistoryID == id else { return }
                switch outcome {
                case .success(let result):
                    self.historyResult = result
                case .failure(let error):
                    self.historyDetailError = error.localizedDescription
                }
            }
        }
    }

    func isHistoryProtected(_ record: HistoryRecord) -> Bool {
        guard let uuid = UUID(uuidString: record.taskID) else { return false }
        return QueueLogic.nonTerminalIDs(items).contains(uuid)
    }

    func deleteHistory(_ record: HistoryRecord) {
        guard let store = historyStore else { return }
        guard !isHistoryProtected(record) else {
            historyError = "任务正在队列中，不能删除历史"
            return
        }
        do {
            try store.delete(record.taskID, protectedIDs: [])
            if selectedHistoryID == record.taskID {
                selectedHistoryID = nil
                historyResult = nil
            }
            loadHistory()
        } catch {
            historyError = error.localizedDescription
        }
    }

    func clearHistory() {
        guard let store = historyStore else { return }
        let protected = Set(QueueLogic.nonTerminalIDs(items).map { $0.uuidString })
        do {
            try store.clear(protectedIDs: protected)
            selectedHistoryID = nil
            historyResult = nil
            loadHistory()
        } catch {
            historyError = error.localizedDescription
        }
    }

    func exportHistory(_ record: HistoryRecord, format: ExportFormat) {
        guard let store = historyStore else { return }
        do {
            let result = try store.result(for: record)
            exportResult(result, format: format, suggestedName: record.filename)
        } catch {
            historyError = error.localizedDescription
        }
    }

    func copyHistory(_ record: HistoryRecord) {
        guard let store = historyStore, let result = try? store.result(for: record) else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.text, forType: .string)
        exportMessage = "已复制历史文本"
    }

    func historyRecord(for id: String?) -> HistoryRecord? {
        guard let id else { return nil }
        return history.first { $0.taskID == id }
    }

    private func persistHistory(_ item: TranscriptionItem, result: TranscriptionResult?) {
        guard let store = historyStore else { return }
        let excerpt: String? = result.map { transcription in
            let collapsed = transcription.text
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            return String(collapsed.prefix(180))
        }
        let record = HistoryRecord(
            taskID: item.id.uuidString,
            filename: item.url.lastPathComponent,
            filePath: item.url.path,
            engine: result?.engine ?? item.engine,
            status: result == nil ? "failed" : "completed",
            createdAt: item.createdAt,
            completedAt: Date(),
            audioSeconds: result?.audioSeconds ?? item.audioSeconds,
            inferSeconds: result?.inferSeconds,
            language: result?.language,
            resultPath: nil,
            error: result == nil ? item.errorMessage : nil,
            fileSize: item.fileSize,
            excerpt: excerpt)
        pendingHistoryWrites += 1
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var writeError: String?
            do {
                try store.save(record: record, result: result)
            } catch {
                writeError = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingHistoryWrites = max(0, self.pendingHistoryWrites - 1)
                if let writeError {
                    self.historyError = writeError
                } else {
                    self.loadHistory()
                }
                self.quitIfDone()
            }
        }
    }

    private func probeDuration(itemID: UUID, url: URL) {
        Task { [weak self] in
            let asset = AVURLAsset(url: url)
            guard let duration = try? await asset.load(.duration) else { return }
            let seconds = CMTimeGetSeconds(duration)
            guard seconds.isFinite, seconds > 0 else { return }
            guard let self, let index = self.items.firstIndex(where: { $0.id == itemID }) else {
                return
            }
            self.items[index].audioSeconds = seconds
        }
    }

    private static func fileSize(_ url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return values?.fileSize.map(Int64.init)
    }

    func export(_ itemID: UUID, format: ExportFormat) {
        guard let item = items.first(where: { $0.id == itemID }),
              let result = item.result,
              !format.requiresSegments || result.hasSegments else { return }
        exportResult(result, format: format, suggestedName: item.url.lastPathComponent)
    }

    func exportResult(_ result: TranscriptionResult, format: ExportFormat,
                      suggestedName: String) {
        guard !format.requiresSegments || result.hasSegments else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = defaultName(for: suggestedName, format: format)
        panel.allowedContentTypes = contentTypes(for: format)
        if panel.runModal() == .OK, let url = panel.url {
            performExport(result, format: format, to: url)
        }
    }

    private func performExport(_ result: TranscriptionResult, format: ExportFormat, to url: URL) {
        guard !format.requiresSegments || result.hasSegments else {
            exportError = "该结果没有时间戳，无法导出 \(format.rawValue.uppercased())"
            return
        }
        guard let data = try? JSONCoding.encoder.encode(result) else {
            exportError = "无法序列化转写结果"
            return
        }
        let root = self.root
        exportInFlight = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try BackendExport.export(resultData: data, format: format, to: url, root: root)
                DispatchQueue.main.async {
                    self?.exportMessage = "已导出 \(url.lastPathComponent)"
                    self?.exportInFlight = false
                    self?.quitIfDone()
                }
            } catch {
                DispatchQueue.main.async {
                    self?.exportError = error.localizedDescription
                    self?.exportInFlight = false
                    self?.quitIfDone()
                }
            }
        }
    }

    private func defaultName(for filename: String, format: ExportFormat) -> String {
        let base = (filename as NSString).deletingPathExtension
        return "\(base.isEmpty ? "transcript" : base).\(format.fileExtension)"
    }

    private func contentTypes(for format: ExportFormat) -> [UTType] {
        switch format {
        case .txt: return [.plainText]
        case .json: return [.json]
        case .srt, .vtt:
            return [UTType(filenameExtension: format.fileExtension) ?? .plainText]
        }
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .audio]
        if panel.runModal() == .OK {
            add(urls: panel.urls)
        }
    }

    func handleLaunchArgs() {
        guard !launchHandled else { return }
        launchHandled = true
        let args = CommandLine.arguments
        if let value = argumentValue("--engine", in: args) {
            engine = value
        }
        autoQuit = args.contains("--auto-quit")
        if let value = argumentValue("--cancel-after", in: args), let seconds = Double(value) {
            cancelAfter = seconds
        }
        retryFailedOnce = args.contains("--retry-failed")
        outPath = argumentValue("--out", in: args)
        outDir = argumentValue("--out-dir", in: args)
        saveResultPath = argumentValue("--save-result", in: args)
        exportAfter = argumentValue("--export-after", in: args)
        exportTo = argumentValue("--export-to", in: args)
        if args.contains("--show-history") {
            Self.showLog("launch show-history scheduled")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.presentHistory()
            }
        }
        if let dumpPath = argumentValue("--dump-history", in: args) {
            if let data = try? HistoryStore.encodeRecords(history) {
                try? data.write(to: URL(fileURLWithPath: dumpPath), options: .atomic)
            }
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return
        }

        let specs = argumentValues("--file-engine", in: args)
        if !specs.isEmpty {
            notice = nil
            var duplicates = 0
            for spec in specs {
                guard let separator = spec.firstIndex(of: ":") else { continue }
                let name = String(spec[spec.startIndex..<separator])
                let path = String(spec[spec.index(after: separator)...])
                if !append(url: URL(fileURLWithPath: path), engine: name) {
                    duplicates += 1
                }
            }
            if duplicates > 0 {
                notice = "已跳过 \(duplicates) 个重复文件"
            }
            pump()
        }

        let files = argumentValues("--file", in: args)
        if !files.isEmpty {
            add(urls: files.map { URL(fileURLWithPath: $0) })
        } else if autoQuit && specs.isEmpty {
            quitIfDone()
        }
    }

    private func argumentValue(_ name: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    private func argumentValues(_ name: String, in args: [String]) -> [String] {
        var values: [String] = []
        var index = 0
        while index < args.count - 1 {
            if args[index] == name {
                values.append(args[index + 1])
                index += 2
            } else {
                index += 1
            }
        }
        return values
    }

    private func cleanupWorkdir(itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        guard let workdir = items[index].workdir else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            Self.removeWorkdir(workdir)
        }
        items[index].workdir = nil
    }

    private static func removeWorkdir(_ path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
    }

    private func quitIfDone() {
        guard autoQuit, run == nil, !exportInFlight, pendingHistoryWrites == 0 else { return }
        guard !items.contains(where: { $0.state == .waiting }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NSApp.terminate(nil)
        }
    }

    static func demo() -> AppModel {
        let model = AppModel(refresh: false)
        model.engine = "whisper"
        model.engines = [
            EngineInfo(id: "whisper", status: "available", available: true,
                       model: "whisper.cpp large-v3-turbo q5_0 (Metal)",
                       capabilities: EngineCapabilities(timestamps: true, progress: true,
                                                        languageDetection: true, streaming: false)),
            EngineInfo(id: "qwen", status: "available", available: true,
                       model: "Qwen3-ASR 0.6B 8bit (mlx-audio, M1 GPU)",
                       capabilities: EngineCapabilities(timestamps: true, progress: false,
                                                        languageDetection: true, streaming: false)),
            EngineInfo(id: "sensevoice", status: "not_installed", available: false,
                       model: "SenseVoice Small int8 (sherpa-onnx CPU)",
                       capabilities: EngineCapabilities(timestamps: false, progress: false,
                                                        languageDetection: true, streaming: false)),
        ]
        model.modelsDir = BackendRoot.resolve()

        let whisper = TranscriptionResult(
            schemaVersion: "1.0",
            text: "来录一下期中考核的这个视频。\n首先这是你们的遥控器。\n这个拨杆调到最上面，是所有电机输出电流是零。",
            segments: [
                TranscriptionSegment(start: 0.0, end: 3.6, text: "来录一下期中考核的这个视频。"),
                TranscriptionSegment(start: 3.6, end: 9.0, text: "首先这是你们的遥控器。"),
                TranscriptionSegment(start: 9.0, end: 16.4, text: "这个拨杆调到最上面，是所有电机输出电流是零。"),
            ],
            engine: "whisper", language: "zh",
            model: "whisper.cpp large-v3-turbo q5_0 (Metal)",
            audioSeconds: 82.9, inferSeconds: 7.4, rtf: 0.089)
        let sense = TranscriptionResult(
            schemaVersion: "1.0",
            text: "来录一下期中考核的这个视频。首先这是你们的遥控器。",
            segments: nil, engine: "sensevoice", language: "zh",
            model: "SenseVoice Small int8 (sherpa-onnx CPU)",
            audioSeconds: 5.0, inferSeconds: 0.1, rtf: 0.02)

        model.items = [
            TranscriptionItem(url: URL(fileURLWithPath: "/Users/you/Desktop/期中考核.mp4"),
                              state: .completed, phase: "完成",
                              startedAt: Date().addingTimeInterval(-8),
                              result: whisper),
            TranscriptionItem(url: URL(fileURLWithPath: "/Users/you/Desktop/短句.wav"),
                              state: .completed, phase: "完成",
                              startedAt: Date().addingTimeInterval(-2),
                              result: sense),
        ]
        return model
    }
}

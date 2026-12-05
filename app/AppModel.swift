import AppKit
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

    let root: String
    private var run: TranscriptionRun?
    private var activeItemID: UUID?
    private var token: UUID?
    private var backendTaskID: String?
    private var cancelRequested = false
    private var exportInFlight = false
    private var forceTimer: DispatchWorkItem?
    private var launchHandled = false
    private var terminationObserver: NSObjectProtocol?
    private var activityToken: NSObjectProtocol?

    // Internal automation hooks (used by the GUI smoke test, not shown in the UI).
    var autoQuit = false
    var outPath: String?
    var outDir: String?
    var saveResultPath: String?
    var exportAfter: String?
    var exportTo: String?
    var cancelAfter: Double?

    init(root: String = BackendRoot.resolve(), refresh: Bool = true) {
        self.root = root
        self.engine = UserDefaults.standard.string(forKey: "engine") ?? "auto"
        self.showSegments = (UserDefaults.standard.object(forKey: "showSegments") as? Bool) ?? true
        if refresh {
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

    var engineReady: Bool {
        if engine == "auto" {
            return engines.isEmpty || engines.contains(where: { $0.available })
        }
        guard let info = engineInfo(engine) else { return engines.isEmpty }
        return info.available
    }

    var canStart: Bool {
        !isRunning && engineReady && items.contains(where: { $0.state == .waiting })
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
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let catalog = try EngineCatalogLoader.load(root: root)
                DispatchQueue.main.async {
                    guard let self else { return }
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
                    self.engineError = error.localizedDescription
                }
            }
        }
    }

    func add(urls: [URL]) {
        guard !urls.isEmpty else { return }
        for url in urls {
            items.append(TranscriptionItem(url: url))
        }
        pump()
    }

    func startQueued() {
        pump()
    }

    func pump() {
        guard run == nil, engineReady else { return }
        guard let index = items.firstIndex(where: { $0.state == .waiting }) else {
            quitIfDone()
            return
        }
        start(itemID: items[index].id)
    }

    private func start(itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let url = items[index].url
        let engineName = engine
        items[index].state = .waiting
        items[index].phase = "等待"
        items[index].progress = nil
        items[index].determinate = false
        items[index].startedAt = Date()
        items[index].result = nil
        items[index].errorMessage = nil
        items[index].isCancelling = false

        let run = TranscriptionRun(
            executable: BackendRoot.python(root),
            arguments: [BackendRoot.script(root), "--cli", url.path,
                        "--engine", engineName, "--jsonl"])
        let currentToken = UUID()
        self.token = currentToken
        self.activeItemID = itemID
        self.backendTaskID = nil
        self.cancelRequested = false
        self.run = run
        self.isRunning = true

        run.onEvent = { [weak self] event in
            DispatchQueue.main.async {
                self?.handle(event, token: currentToken, itemID: itemID)
            }
        }
        run.onExit = { [weak self] status, tail in
            DispatchQueue.main.async {
                self?.processExited(status, tail, token: currentToken, itemID: itemID)
            }
        }
        run.onProtocolError = { _ in }

        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Local transcription is running")

        do {
            try run.start()
        } catch {
            items[index].state = .failed
            items[index].phase = "失败"
            items[index].errorMessage = error.localizedDescription
            self.run = nil
            self.token = nil
            self.activeItemID = nil
            self.isRunning = false
            endActivity()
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
            } else {
                item.state = .failed
                item.phase = "失败"
                if protocolErrors > 0 {
                    item.errorMessage = "协议解析失败 \(protocolErrors) 行；后端退出码 \(status)"
                } else {
                    item.errorMessage = tail.isEmpty ? "后端退出码 \(status)" : tail
                }
            }
            if cancelRequested || item.state == .cancelled {
                if let workdir = item.workdir {
                    Self.removeWorkdir(workdir)
                }
                item.workdir = nil
            }
            items[index] = item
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

    private func forceShutdown() {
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

    func export(_ itemID: UUID, format: ExportFormat) {
        guard let item = items.first(where: { $0.id == itemID }),
              let result = item.result,
              !format.requiresSegments || result.hasSegments else { return }

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = defaultName(for: item.url, format: format)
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

    private func defaultName(for url: URL, format: ExportFormat) -> String {
        let base = url.deletingPathExtension().lastPathComponent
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
        outPath = argumentValue("--out", in: args)
        outDir = argumentValue("--out-dir", in: args)
        saveResultPath = argumentValue("--save-result", in: args)
        exportAfter = argumentValue("--export-after", in: args)
        exportTo = argumentValue("--export-to", in: args)

        let files = argumentValues("--file", in: args)
        if !files.isEmpty {
            add(urls: files.map { URL(fileURLWithPath: $0) })
        } else if autoQuit {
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
        guard autoQuit, run == nil, !exportInFlight else { return }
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

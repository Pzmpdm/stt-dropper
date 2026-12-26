import SwiftUI
import UniformTypeIdentifiers
import AppKit

struct Segment: Decodable {
    let start: Double
    let end: Double
    let text: String
}

struct Transcription: Decodable {
    let text: String?
    let segments: [Segment]?
    let engine: String?
    let model: String?
    let audio_seconds: Double?
    let infer_seconds: Double?
    let rtf: Double?
    let error: String?
}

enum ItemState { case queued, running, done, failed }

struct Item: Identifiable {
    let id = UUID()
    let url: URL
    var state: ItemState = .queued
    var result: Transcription?
    var error: String?
    var progress: Double = 0
    var phase: String = ""
    var determinate = false
    var startedAt: Date?
}

final class TailStore {
    private var lines: [String] = []
    private let lock = NSLock()

    func add(_ line: String) {
        lock.lock()
        lines.append(line)
        if lines.count > 20 { lines.removeFirst() }
        lock.unlock()
    }

    func tail(_ n: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        return lines.suffix(n).joined(separator: " ")
    }
}

final class LineBuffer {
    private var data = Data()
    private let lock = NSLock()

    func append(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        var lines: [String] = []
        while let nl = data.firstIndex(of: 10) {
            let lineData = data.subdata(in: 0..<nl)
            data.removeSubrange(0...nl)
            if let s = String(data: lineData, encoding: .utf8) { lines.append(s) }
        }
        return lines
    }
}

/// Holds the spawned process from the moment it starts, readable from
/// any thread. The main-actor onStart hop can lag behind a Quit.
final class ProcessBox {
    private var process: Process?
    private let lock = NSLock()
    func set(_ p: Process) { lock.lock(); process = p; lock.unlock() }
    var current: Process? { lock.lock(); defer { lock.unlock() }; return process }
}

@MainActor
final class Model: ObservableObject {
    @Published var items: [Item] = []
    @Published var isTargeted = false
    @Published var engine: String = UserDefaults.standard.string(forKey: "engine") ?? "auto"
    @Published var isRunning = false
    @Published var expanded: Set<UUID> = []
    var outPath: String?
    var includeTimestamps = true
    private var currentProcess: Process?
    private var currentID: UUID?
    /// Bumped on Clear/Cancel so a process that spawns after the cancel
    /// (onStart still queued on the main actor) gets killed on arrival.
    private var jobGeneration = 0
    private var currentBox: ProcessBox?

    init() {
        // Quit must not orphan the Python transcription process.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.jobGeneration += 1
                self?.terminateCurrentProcess()
            }
        }
    }

    /// SIGTERM a transcription process tree (children first).
    nonisolated static func terminateTree(_ proc: Process) {
        guard proc.isRunning else { return }
        let killer = Process()
        killer.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        killer.arguments = ["-TERM", "-P", "\(proc.processIdentifier)"]
        try? killer.run()
        killer.waitUntilExit()
        proc.terminate()
    }

    private func terminateCurrentProcess() {
        // currentBox covers the spawn window before onStart reaches main.
        if let proc = currentProcess ?? currentBox?.current {
            Self.terminateTree(proc)
        }
    }

    var runningName: String? { items.first(where: { $0.state == .running })?.url.lastPathComponent }

    func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        for u in urls { items.append(Item(url: u)) }
        pump()
    }

    func clear() {
        // Cancel the in-flight job explicitly; just dropping the items
        // would leave the process running and silently discard its result.
        jobGeneration += 1
        terminateCurrentProcess()
        currentProcess = nil
        currentID = nil
        items.removeAll()
        isRunning = false
    }

    func copyAll() {
        let text = completedText(includeTimestamps: includeTimestamps)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func completedText(includeTimestamps: Bool) -> String {
        items.compactMap { item -> String? in
            guard let t = item.result, let body = ItemCard.formatted(t, timestamps: includeTimestamps), !body.isEmpty else { return nil }
            return "## \(item.url.lastPathComponent)\n\(body)"
        }.joined(separator: "\n\n")
    }

    private func pump() {
        guard !isRunning else { return }
        guard let idx = items.firstIndex(where: { $0.state == .queued }) else { return }
        isRunning = true
        let id = items[idx].id
        let url = items[idx].url
        let engine = engine
        items[idx].state = .running
        items[idx].startedAt = Date()
        currentID = id
        let generation = jobGeneration
        let box = ProcessBox()
        currentBox = box
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Self.transcribe(url: url, engine: engine, onStart: { proc in
                box.set(proc)
                DispatchQueue.main.async {
                    if self.jobGeneration == generation, self.currentID == id {
                        self.currentProcess = proc
                    } else {
                        // Cancelled while spawning: kill it before it orphans.
                        Self.terminateTree(proc)
                    }
                }
            }) { f, label, picked in
                if ProcessInfo.processInfo.environment["STT_DEBUG"] != nil {
                    FileHandle.standardError.write("progress \(f) \(label) \(picked ?? "-")\n".data(using: .utf8)!)
                }
                DispatchQueue.main.async { self.setProgress(id: id, fraction: f, label: label, engine: picked) }
            }
            DispatchQueue.main.async {
                guard let i = self.items.firstIndex(where: { $0.id == id }) else { return }
                if self.currentID == id { self.currentProcess = nil; self.currentID = nil }
                if self.items[i].error == "已取消" {
                    self.isRunning = false
                    self.pump()
                    self.dumpIfFinished()
                    return
                }
                switch outcome {
                case .success(let t):
                    self.items[i].result = t
                    if let err = t.error, !err.isEmpty {
                        self.items[i].state = .failed
                        self.items[i].error = err
                    } else {
                        self.items[i].state = .done
                    }
                case .failure(let e):
                    self.items[i].state = .failed
                    self.items[i].error = e.localizedDescription
                }
                self.isRunning = false
                self.pump()
                self.dumpIfFinished()
            }
        }
    }

    func cancel() {
        jobGeneration += 1
        guard currentProcess != nil else { return }
        if let id = currentID, let i = items.firstIndex(where: { $0.id == id }) {
            items[i].state = .failed
            items[i].error = "已取消"
            items[i].phase = "已取消"
        }
        terminateCurrentProcess()
        currentProcess = nil
        currentID = nil
        isRunning = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.pump() }
    }

    private func setProgress(id: UUID, fraction: Double, label: String, engine: String?) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if let picked = engine {
            items[i].determinate = (picked == "whisper")
        }
        items[i].phase = label
        if items[i].determinate {
            items[i].progress = max(items[i].progress, min(1, fraction))
        }
    }

    private func dumpIfFinished() {
        guard let path = outPath else { return }
        guard !items.contains(where: { $0.state == .queued || $0.state == .running }) else { return }
        try? completedText(includeTimestamps: includeTimestamps)
            .write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
    }

    nonisolated static func sttRoot() -> String {
        if let env = ProcessInfo.processInfo.environment["STT_ROOT"], !env.isEmpty {
            return env
        }
        let cfg = NSHomeDirectory() + "/Library/Application Support/stt-dropper/config.json"
        if let data = FileManager.default.contents(atPath: cfg),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let root = obj["sttRoot"] as? String, !root.isEmpty {
            return root
        }
        return NSHomeDirectory() + "/.local/share/stt"
    }

    nonisolated static func transcribe(url: URL, engine: String,
                                       onStart: @escaping (Process) -> Void,
                                       onProgress: @escaping (Double, String, String?) -> Void) -> Result<Transcription, Error> {
        let root = Self.sttRoot()
        let py = root + "/.venv/bin/python"
        let script = root + "/server.py"
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stt-\(UUID().uuidString).json")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: tmp) else {
            return .failure(NSError(domain: "stt", code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "无法创建临时文件"]))
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: py)
        p.arguments = [script, "--cli", url.path, "--engine", engine, "--progress"]
        p.standardOutput = fh
        let errPipe = Pipe()
        p.standardError = errPipe
        let buffer = LineBuffer()
        let stderrTail = TailStore()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            for line in buffer.append(chunk) {
                if !line.hasPrefix("@@PROGRESS ") {
                    stderrTail.add(line)
                    continue
                }
                let payload = String(line.dropFirst("@@PROGRESS ".count))
                guard let d = payload.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
                let fraction = (obj["fraction"] as? NSNumber)?.doubleValue ?? 0
                let label = (obj["label"] as? String) ?? ""
                let picked = obj["engine"] as? String
                onProgress(fraction, label, picked)
            }
        }
        do {
            try p.run()
        } catch {
            fh.closeFile()
            return .failure(error)
        }
        onStart(p)
        p.waitUntilExit()
        errPipe.fileHandleForReading.readabilityHandler = nil
        fh.closeFile()
        let data = (try? Data(contentsOf: tmp)) ?? Data()
        try? FileManager.default.removeItem(at: tmp)
        let tail = stderrTail.tail(3)
        if data.isEmpty {
            let how = p.terminationReason == .uncaughtSignal
                ? "被信号 \(p.terminationStatus) 终止（可能是内存不足或被强制退出）"
                : "退出码 \(p.terminationStatus)"
            return .failure(NSError(domain: "stt", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "转写进程\(how)" + (tail.isEmpty ? "" : "：\(tail)")
            ]))
        }
        guard let t = try? JSONDecoder().decode(Transcription.self, from: data) else {
            let raw = String(data: data, encoding: .utf8) ?? ""
            return .failure(NSError(domain: "stt", code: 2, userInfo: [
                NSLocalizedDescriptionKey: (raw.isEmpty ? "转写失败：没有输出" : raw) + (tail.isEmpty ? "" : "\n\(tail)")
            ]))
        }
        return .success(t)
    }
}

struct ContentView: View {
    @StateObject private var model = Model()
    @AppStorage("engine") private var engine = "auto"
    @AppStorage("showTimestamps") private var showTimestamps = true

    var body: some View {
        VStack(spacing: 14) {
            header
            dropZone
            results
            footer
        }
        .padding(20)
        .frame(minWidth: 800, minHeight: 640)
        .onAppear {
            model.engine = engine
            model.includeTimestamps = showTimestamps
            handleLaunchArgs()
        }
        .onChange(of: engine) { _, newValue in model.engine = newValue }
        .onChange(of: showTimestamps) { _, newValue in model.includeTimestamps = newValue }
    }

    private var header: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 3) {
                Text("视频转文字").font(.system(size: 26, weight: .semibold))
                Text("拖入视频或音频，本机离线转写，不上传")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: $engine) {
                Text("自动").tag("auto")
                Text("极速").tag("sensevoice")
                Text("术语").tag("qwen")
                Text("长文件").tag("whisper")
            }
            .pickerStyle(.segmented)
            .frame(width: 340)
            .labelsHidden()
        }
    }

    private var dropZone: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.accentColor.opacity(model.isTargeted ? 0.12 : 0.05))
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7]))
                .foregroundStyle(model.isTargeted ? Color.accentColor : Color.secondary.opacity(0.45))
            VStack(spacing: 9) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 32, weight: .regular))
                    .foregroundStyle(model.isTargeted ? Color.accentColor : Color.secondary)
                Text(model.isTargeted ? "松手开始转写" : "把视频拖到这里")
                    .font(.headline)
                Text("或点击选择文件 · mp4 / mov / m4a / mp3 / wav / flac")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(height: 140)
        .contentShape(Rectangle())
        .onTapGesture { openPanel() }
        .onDrop(of: [.fileURL], isTargeted: $model.isTargeted) { providers in
            handleDrop(providers)
        }
    }

    private var results: some View {
        Group {
            if model.items.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "waveform").font(.system(size: 30)).foregroundStyle(.tertiary)
                    Text("还没有文件").foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(model.items) { item in
                            ItemCard(item: item,
                                     showTimestamps: showTimestamps,
                                     expanded: model.expanded.contains(item.id),
                                     onExpand: { model.expanded.insert(item.id) })
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button { model.copyAll() } label: { Label("复制全部", systemImage: "doc.on.doc") }
                .disabled(model.items.allSatisfy { $0.result?.text == nil })
            Button { saveAll() } label: { Label("保存 .txt", systemImage: "square.and.arrow.down") }
                .disabled(model.items.allSatisfy { $0.result?.text == nil })
            Toggle(isOn: $showTimestamps) {
                Label("时间戳", systemImage: "clock")
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            if model.isRunning {
                Button("取消") { model.cancel() }
            }
            Spacer()
            Button("清空") { model.clear() }
                .disabled(model.items.isEmpty)
        }
    }

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .audio]
        if panel.runModal() == .OK { model.add(panel.urls) }
    }

    private func saveAll() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "转写.txt"
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            try? model.completedText(includeTimestamps: showTimestamps)
                .write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                    var url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let u = item as? URL {
                        url = u
                    }
                    if let u = url {
                        DispatchQueue.main.async { model.add([u]) }
                    }
                }
            }
        }
        return accepted
    }

    private func handleLaunchArgs() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--engine"), i + 1 < args.count {
            engine = args[i + 1]
            model.engine = args[i + 1]
        }
        if let i = args.firstIndex(of: "--out"), i + 1 < args.count {
            model.outPath = args[i + 1]
        }
        if let i = args.firstIndex(of: "--file"), i + 1 < args.count {
            model.add([URL(fileURLWithPath: args[i + 1])])
        }
    }
}

struct ItemCard: View {
    let item: Item
    let showTimestamps: Bool
    let expanded: Bool
    let onExpand: () -> Void

    static func timecode(_ t: Double) -> String {
        let total = max(0, t)
        let h = Int(total) / 3600
        let m = (Int(total) % 3600) / 60
        let s = Int(total) % 60
        let tenth = Int((total - floor(total)) * 10)
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d.%d", m, s, tenth)
    }

    static func formatted(_ t: Transcription, timestamps: Bool) -> String? {
        if timestamps, let segs = t.segments, !segs.isEmpty {
            return segs.map { "\(timecode($0.start))  \($0.text)" }.joined(separator: "\n")
        }
        guard let text = t.text, !text.isEmpty else { return nil }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: iconName).foregroundStyle(.secondary)
                Text(item.url.lastPathComponent)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                statusView
            }
            if item.state == .running { progressView }
            contentView
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.12)))
    }

    private var runningText: String {
        let secs = item.startedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        let time = String(format: "%d:%02d", secs / 60, secs % 60)
        if item.determinate {
            return "\(item.phase) \(Int(item.progress * 100))% · \(time)"
        }
        return "\(item.phase) · \(time)"
    }

    private var iconName: String {
        if item.state == .failed { return "exclamationmark.triangle" }
        return "film"
    }

    @ViewBuilder private var statusView: some View {
        switch item.state {
        case .queued: Text("排队中").font(.caption).foregroundStyle(.secondary)
        case .running:
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(runningText)
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .done:
            if let t = item.result {
                Text("\(t.engine ?? "") · " + String(format: "%.1f s 音频", t.audio_seconds ?? 0)
                     + " · " + String(format: "%.1f s", t.infer_seconds ?? 0))
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .failed: Text("失败").font(.caption).foregroundStyle(.red)
        }
    }

    @ViewBuilder private var progressView: some View {
        if item.determinate {
            ProgressView(value: item.progress)
                .progressViewStyle(.linear)
                .tint(.accentColor)
        } else {
            ProgressView()
                .progressViewStyle(.linear)
        }
    }

    @ViewBuilder private var contentView: some View {
        if let t = item.result {
            if let segs = t.segments, !segs.isEmpty, showTimestamps {
                let visible = expanded ? segs : Array(segs.prefix(300))
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(visible.enumerated()), id: \.offset) { _, seg in
                        HStack(alignment: .top, spacing: 9) {
                            Text(Self.timecode(seg.start))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 66, alignment: .leading)
                                .padding(.top, 1)
                            Text(seg.text)
                                .textSelection(.enabled)
                                .font(.system(size: 13))
                                .lineSpacing(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if segs.count > visible.count {
                        Button("展开剩余 \(segs.count - visible.count) 行（共 \(segs.count) 行）") {
                            onExpand()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    copyRow(Self.formatted(t, timestamps: true) ?? "")
                }
            } else if let text = t.text, !text.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(text)
                        .textSelection(.enabled)
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    copyRow(Self.formatted(t, timestamps: false) ?? "")
                }
            } else if let err = item.error {
                Text(err).font(.system(size: 12)).foregroundStyle(.red).textSelection(.enabled)
            } else {
                Text("等待中…").font(.caption).foregroundStyle(.secondary)
            }
        } else if let err = item.error {
            Text(err).font(.system(size: 12)).foregroundStyle(.red).textSelection(.enabled)
        } else {
            Text("等待中…").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func copyRow(_ text: String) -> some View {
        HStack {
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } label: { Label("复制", systemImage: "doc.on.doc") }
                .buttonStyle(.borderless)
                .font(.caption)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct STTApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup("视频转文字") {
            ContentView()
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

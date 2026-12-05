import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class UIState: ObservableObject {
    @Published var isTargeted = false
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @StateObject private var uiState = UIState()

    var body: some View {
        VStack(spacing: 14) {
            header
            statusLine
            dropZone
            results
            footer
        }
        .padding(18)
        .frame(minWidth: 900, minHeight: 680)
        .onAppear { model.handleLaunchArgs() }
        .onChange(of: model.engine) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: "engine")
            model.startQueued()
        }
        .onChange(of: model.showSegments) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: "showSegments")
        }
        .sheet(isPresented: $model.showSettings) {
            SettingsView(model: model)
        }
        .alert("导出失败", isPresented: Binding(
            get: { model.exportError != nil },
            set: { if !$0 { model.exportError = nil } }
        )) {
            Button("好") { model.exportError = nil }
        } message: {
            Text(model.exportError ?? "")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("视频转文字").font(.system(size: 26, weight: .semibold))
                Text("拖入视频或音频，本机离线转写，不上传")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("引擎", selection: $model.engine) {
                Text("自动").tag("auto")
                ForEach(model.engines) { info in
                    Text(info.displayName).tag(info.id)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 330)
            .disabled(model.isRunning)
            Button {
                model.showSettings = true
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("引擎与设置")
        }
    }

    @ViewBuilder private var statusLine: some View {
        HStack(spacing: 8) {
            if let error = model.engineError {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("引擎查询失败：\(error)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Button("重试") { model.refreshEngines() }
                    .buttonStyle(.link).font(.caption)
            } else if let info = model.selectedEngineInfo {
                Circle().fill(statusColor(info.status)).frame(width: 7, height: 7)
                Text("\(info.displayName)：\(info.statusLabel)")
                    .font(.caption).foregroundStyle(.secondary)
                if info.status != "available" {
                    Text(info.status == "not_installed"
                         ? "模型未安装，运行 ./install.sh 后重试"
                         : "依赖不可用，检查 Python 环境")
                        .font(.caption).foregroundStyle(.orange)
                }
                if !info.capabilities.timestamps {
                    Text("该引擎不提供片段级时间戳").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Circle().fill(statusColor("available")).frame(width: 7, height: 7)
                Text("自动：根据音频时长选择引擎").font(.caption).foregroundStyle(.secondary)
            }
            if let message = model.exportMessage {
                Spacer()
                Text(message).font(.caption).foregroundStyle(.secondary)
            } else {
                Spacer()
            }
        }
        .frame(height: 16)
    }

    private var dropZone: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.accentColor.opacity(uiState.isTargeted ? 0.12 : 0.05))
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7]))
                .foregroundStyle(uiState.isTargeted ? Color.accentColor : Color.secondary.opacity(0.45))
            VStack(spacing: 8) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 30))
                    .foregroundStyle(uiState.isTargeted ? Color.accentColor : Color.secondary)
                Text(uiState.isTargeted ? "松手开始转写" : "把视频拖到这里")
                    .font(.headline)
                Button("选择文件…") { model.openPanel() }
                    .buttonStyle(.link)
                    .keyboardShortcut("o", modifiers: .command)
                Text("mp4 / mov / m4a / mp3 / wav / flac")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(height: 132)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], isTargeted: $uiState.isTargeted) { providers in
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
                            ItemCard(model: model, item: item)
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
            Button {
                model.openPanel()
            } label: {
                Label("打开", systemImage: "folder")
            }
            .keyboardShortcut("o", modifiers: .command)

            Button {
                model.startQueued()
            } label: {
                Label("开始", systemImage: "play.fill")
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!model.canStart)

            Button {
                model.cancelCurrent()
            } label: {
                Label("取消", systemImage: "stop.fill")
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!model.isRunning)

            Toggle("分段显示", isOn: $model.showSegments)
                .toggleStyle(.switch)
                .controlSize(.small)

            Spacer()

            Text("\(model.completedCount)/\(model.items.count) 完成")
                .font(.caption).foregroundStyle(.secondary)

            Button {
                model.copyAll()
            } label: {
                Label("复制全部", systemImage: "doc.on.doc")
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(model.completedCount == 0)

            Button("清空") { model.clear() }
                .disabled(model.isRunning || model.items.isEmpty)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
                continue
            }
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                var url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let value = item as? URL {
                    url = value
                }
                if let url {
                    DispatchQueue.main.async { model.add(urls: [url]) }
                }
            }
        }
        return accepted
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "available": return .green
        case "unavailable": return .red
        case "not_installed": return .orange
        default: return .gray
        }
    }
}

struct ItemCard: View {
    @ObservedObject var model: AppModel
    let item: TranscriptionItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: iconName).foregroundStyle(.secondary)
                Text(item.url.lastPathComponent)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                stateBadge
                Spacer()
                if item.result != nil {
                    Button {
                        model.copy(item)
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    exportMenu
                }
            }

            metaLine
            if item.state == .preprocessing || item.state == .loading
                || item.state == .transcribing || item.isCancelling {
                progressView
            }
            if let error = item.errorMessage, !error.isEmpty {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if item.result != nil {
                resultView
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.12)))
    }

    private var iconName: String {
        item.state == .failed ? "exclamationmark.triangle" : "film"
    }

    private var stateBadge: some View {
        Text(item.isCancelling ? "取消中" : item.state.label)
            .font(.caption2)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(stateColor.opacity(0.14))
            .foregroundStyle(stateColor)
            .clipShape(Capsule())
    }

    private var stateColor: Color {
        if item.isCancelling { return .orange }
        switch item.state {
        case .waiting: return .gray
        case .preprocessing, .loading, .transcribing: return .blue
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .orange
        }
    }

    @ViewBuilder private var metaLine: some View {
        HStack(spacing: 12) {
            if let result = item.result {
                Text(engineLabel(result.engine))
                Text(String(format: "%.1f s 音频", result.audioSeconds))
                Text(String(format: "%.1f s 转写", result.inferSeconds))
                if let language = result.language {
                    Text(language.uppercased())
                }
            } else {
                Text(engineLabel(model.engine == "auto" ? "auto" : model.engine))
                if let start = item.startedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text("已用 \(elapsedText(from: start))")
                    }
                }
            }
            Spacer()
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var progressView: some View {
        VStack(alignment: .leading, spacing: 4) {
            if item.determinate, let progress = item.progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                Text("\(item.phase) \(Int(progress * 100))%")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                Text(item.isCancelling ? "取消中，最多等待 3 秒…" : "\(item.phase)…")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var resultView: some View {
        if let result = item.result {
            VStack(alignment: .leading, spacing: 5) {
                if model.showSegments, let segments = result.segments, !segments.isEmpty {
                    let expanded = model.isExpanded(item.id)
                    let visible = expanded ? segments : Array(segments.prefix(300))
                    ForEach(Array(visible.enumerated()), id: \.offset) { _, segment in
                        HStack(alignment: .top, spacing: 9) {
                            Text(timecode(segment.start))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 66, alignment: .leading)
                            Text(segment.text)
                                .textSelection(.enabled)
                                .font(.system(size: 13))
                                .lineSpacing(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if segments.count > visible.count {
                        Button("展开剩余 \(segments.count - visible.count) 行（共 \(segments.count) 行）") {
                            model.toggleExpanded(item.id)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                } else {
                    Text(result.text)
                        .textSelection(.enabled)
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !result.hasSegments {
                    Text("该引擎不提供片段级时间戳，SRT/VTT 导出不可用。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var exportMenu: some View {
        Menu {
            ForEach(ExportFormat.allCases) { format in
                Button(format.title) {
                    model.export(item.id, format: format)
                }
                .disabled(!model.canExport(item, format))
            }
        } label: {
            Label("导出", systemImage: "square.and.arrow.down")
        }
        .menuStyle(.borderlessButton)
        .font(.caption)
        .fixedSize()
    }

    private func engineLabel(_ engine: String) -> String {
        if engine == "auto" { return "自动" }
        return model.engineInfo(engine)?.displayName ?? engine
    }

    private func elapsedText(from start: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func timecode(_ value: Double) -> String {
        let total = max(0, value)
        let hours = Int(total) / 3600
        let minutes = (Int(total) % 3600) / 60
        let seconds = Int(total) % 60
        let tenth = Int((total - floor(total)) * 10)
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d.%d", minutes, seconds, tenth)
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("引擎与设置").font(.title3.weight(.semibold))
                Spacer()
                Button("刷新") { model.refreshEngines() }
            }
            if let error = model.engineError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(model.engines) { info in
                        engineRow(info)
                    }
                }
            }
            Divider()
            Text("模型目录：\(model.modelsDir)")
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack {
                Text("STT Dropper 0.2.0 · MIT").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("关闭") { model.showSettings = false }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 620, height: 460)
    }

    private func engineRow(_ info: EngineInfo) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(color(info.status)).frame(width: 8, height: 8).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(info.displayName).font(.system(size: 13, weight: .semibold))
                    Text(info.statusLabel).font(.caption2).foregroundStyle(color(info.status))
                    if info.capabilities.timestamps {
                        Text("时间戳").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("无时间戳").font(.caption2).foregroundStyle(.orange)
                    }
                    if info.capabilities.progress {
                        Text("真实进度").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text(info.model).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
    }

    private func color(_ status: String) -> Color {
        switch status {
        case "available": return .green
        case "unavailable": return .red
        default: return .orange
        }
    }
}

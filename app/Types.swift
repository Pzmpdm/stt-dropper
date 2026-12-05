import Foundation

enum TaskState: String {
    case waiting
    case preprocessing
    case loading
    case transcribing
    case completed
    case failed
    case cancelled

    var label: String {
        switch self {
        case .waiting: return "等待"
        case .preprocessing: return "音频预处理"
        case .loading: return "加载模型"
        case .transcribing: return "正在转写"
        case .completed: return "完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }

    static func fromBackend(_ raw: String?) -> TaskState? {
        switch raw {
        case "queued": return .waiting
        case "preprocessing": return .preprocessing
        case "loading": return .loading
        case "transcribing": return .transcribing
        case "completed": return .completed
        case "failed": return .failed
        case "cancelled": return .cancelled
        default: return nil
        }
    }
}

struct EngineCapabilities: Decodable {
    let timestamps: Bool
    let progress: Bool
    let languageDetection: Bool
    let streaming: Bool
}

struct EngineInfo: Identifiable {
    let id: String
    let status: String
    let available: Bool
    let model: String
    let capabilities: EngineCapabilities

    var displayName: String {
        switch id {
        case "whisper": return "Whisper"
        case "qwen": return "Qwen3-ASR"
        case "sensevoice": return "SenseVoice"
        default: return id.capitalized
        }
    }

    var statusLabel: String {
        switch status {
        case "available": return "可用"
        case "unavailable": return "不可用"
        case "not_installed": return "未安装"
        default: return status
        }
    }
}

struct EngineInfoPayload: Decodable {
    let status: String
    let available: Bool
    let model: String
    let capabilities: EngineCapabilities
}

struct EngineCatalogPayload: Decodable {
    let schemaVersion: String
    let modelsDir: String
    let engines: [String: EngineInfoPayload]
}

struct EngineCatalog {
    let modelsDir: String
    let engines: [EngineInfo]
}

struct TranscriptionSegment: Codable {
    let start: Double
    let end: Double
    let text: String
}

struct TranscriptionResult: Codable {
    let schemaVersion: String
    let text: String
    let segments: [TranscriptionSegment]?
    let engine: String
    let language: String?
    let model: String
    let audioSeconds: Double
    let inferSeconds: Double
    let rtf: Double?

    var hasSegments: Bool {
        !(segments ?? []).isEmpty
    }
}

struct EventEnvelope: Decodable {
    let schemaVersion: String?
    let type: String
    let taskId: String?
    let state: String?
    let stage: String?
    let progress: Double?
    let determinate: Bool?
    let label: String?
    let message: String?
    let code: String?
    let workdir: String?
    let result: TranscriptionResult?
}

enum JSONCoding {
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

struct TranscriptionItem: Identifiable {
    let id: UUID
    let url: URL
    var state: TaskState
    var phase: String
    var progress: Double?
    var determinate: Bool
    var startedAt: Date?
    var result: TranscriptionResult?
    var errorMessage: String?
    var isCancelling: Bool
    var workdir: String?

    init(url: URL, state: TaskState = .waiting, phase: String = "等待",
         progress: Double? = nil, determinate: Bool = false,
         startedAt: Date? = nil, result: TranscriptionResult? = nil,
         errorMessage: String? = nil, isCancelling: Bool = false,
         workdir: String? = nil) {
        self.id = UUID()
        self.url = url
        self.state = state
        self.phase = phase
        self.progress = progress
        self.determinate = determinate
        self.startedAt = startedAt
        self.result = result
        self.errorMessage = errorMessage
        self.isCancelling = isCancelling
        self.workdir = workdir
    }
}

enum ExportFormat: String, CaseIterable, Identifiable {
    case txt
    case json
    case srt
    case vtt

    var id: String { rawValue }

    var title: String {
        switch self {
        case .txt: return "纯文本 (.txt)"
        case .json: return "结构化 JSON (.json)"
        case .srt: return "字幕 SRT (.srt)"
        case .vtt: return "字幕 VTT (.vtt)"
        }
    }

    var fileExtension: String { rawValue }

    var requiresSegments: Bool {
        self == .srt || self == .vtt
    }
}

struct BackendFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

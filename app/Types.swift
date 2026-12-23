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
    let queueWorker: Bool?
    let schemaVersion: String
    let modelsDir: String
    let engines: [String: EngineInfoPayload]
}

struct EngineCatalog {
    let queueWorker: Bool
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
    var engine: String
    let createdAt: Date
    let fileSize: Int64?
    var audioSeconds: Double?
    var state: TaskState
    var phase: String
    var progress: Double?
    var determinate: Bool
    var startedAt: Date?
    var result: TranscriptionResult?
    var errorMessage: String?
    var isCancelling: Bool
    var workdir: String?

    init(id: UUID = UUID(), url: URL, engine: String = "auto",
         createdAt: Date = Date(), fileSize: Int64? = nil,
         audioSeconds: Double? = nil, state: TaskState = .waiting,
         phase: String = "等待", progress: Double? = nil, determinate: Bool = false,
         startedAt: Date? = nil, result: TranscriptionResult? = nil,
         errorMessage: String? = nil, isCancelling: Bool = false,
         workdir: String? = nil) {
        self.id = id
        self.url = url
        self.engine = engine
        self.createdAt = createdAt
        self.fileSize = fileSize
        self.audioSeconds = audioSeconds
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

struct HistoryRecord: Codable, Identifiable {
    let schemaVersion: String
    let taskID: String
    let filename: String
    let filePath: String
    let engine: String
    let status: String
    let createdAt: Date
    let completedAt: Date
    let audioSeconds: Double?
    let inferSeconds: Double?
    let language: String?
    let resultPath: String?
    let error: String?
    let fileSize: Int64?
    let excerpt: String?

    var id: String { taskID }
    var isCompleted: Bool { status == "completed" }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case taskID = "task_id"
        case filename
        case filePath = "file_path"
        case engine
        case status
        case createdAt = "created_at"
        case completedAt = "completed_at"
        case audioSeconds = "audio_seconds"
        case inferSeconds = "infer_seconds"
        case language
        case resultPath = "result_path"
        case error
        case fileSize = "file_size"
        case excerpt
    }

    init(schemaVersion: String = "1.0", taskID: String, filename: String,
         filePath: String, engine: String, status: String,
         createdAt: Date, completedAt: Date = Date(),
         audioSeconds: Double? = nil, inferSeconds: Double? = nil,
         language: String? = nil, resultPath: String? = nil,
         error: String? = nil, fileSize: Int64? = nil, excerpt: String? = nil) {
        self.schemaVersion = schemaVersion
        self.taskID = taskID
        self.filename = filename
        self.filePath = filePath
        self.engine = engine
        self.status = status
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.audioSeconds = audioSeconds
        self.inferSeconds = inferSeconds
        self.language = language
        self.resultPath = resultPath
        self.error = error
        self.fileSize = fileSize
        self.excerpt = excerpt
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

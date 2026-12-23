import Foundation

public enum JobKind: String, Codable, Sendable {
    case copy, move
}

public enum JobPhase: String, Sendable {
    case waiting, scanning, comparing, copying, verifying, finishing, done
}

/// Что сейчас происходит с заданием. Окно читает это несколько раз в секунду.
public struct JobProgress: Sendable {
    public var phase = JobPhase.waiting
    public var filesTotal = 0
    public var filesDone = 0
    public var bytesTotal: Int64 = 0
    public var bytesDone: Int64 = 0
    public var verifyTotal: Int64 = 0
    public var verifyDone: Int64 = 0
    public var currentFile = ""
    /// Номер объекта из `sources`, над которым идёт работа.
    public var currentSource = 0
    /// Номера объектов, которые уже сверены без ошибок.
    public var verifiedSources: Set<Int> = []
    /// Номера объектов, которые уже лежали в папке назначения и совпали.
    public var sameSources: Set<Int> = []

    public init() {}

    public var filesLeft: Int { max(0, filesTotal - filesDone) }
    public var bytesLeft: Int64 { max(0, bytesTotal - bytesDone) }
}

/// Свойства файла или папки для снимка «источник и копия».
public struct ItemProperties: Codable, Sendable, Equatable {
    public var name = ""
    public var path = ""
    public var type = ""
    public var bytes: Int64 = 0
    public var files = 0
    public var folders = 0
    public var created: Date?
    public var modified: Date?
    public var volume = ""
    /// SHA-256 файла, а для папки – общий SHA-256 списка «путь и хэш каждого файла».
    public var hash: String?
    /// Сколько файлов вошло в общий хэш. У одиночного файла пусто: там хэш самого файла.
    public var combinedFiles: Int?
}

public enum JobOutcome: String, Codable, Sendable {
    /// Всё скопировано, хэши совпали.
    case verified
    /// Только в отчётах прежней версии: перемещение внутри одного диска, когда хэши ещё не считались.
    case renamed
    /// Часть файлов не скопировалась. Исходники на месте.
    case problems
    case failed
    case cancelled
}

public struct JobReport: Codable, Sendable {
    public var kind: JobKind
    public var outcome: JobOutcome
    public var source: ItemProperties
    public var copy: ItemProperties?
    public var resultPaths: [String]
    public var problems: [String]
    public var finished: Date
    public var seconds: Double
    /// Что стоит знать, хотя это не ошибка. Пусто в отчётах прежних версий.
    public var notices: [String]?
    /// Все объекты задания уже лежали на месте и совпали.
    public var isAllSame: Bool?
    /// Где оказался каждый объект из задания, по порядку. Пусто, если он не скопирован.
    public var results: [String]?
}

public struct CopyError: Error, LocalizedError {
    public let message: String
    /// Продолжать нет смысла: кончилось место, отключился диск.
    public var isFatal = false
    public init(_ message: String, isFatal: Bool = false) {
        self.message = message
        self.isFatal = isFatal
    }
    public var errorDescription: String? { message }

    static func posix(_ code: Int32, _ action: String) -> CopyError {
        switch code {
        case ENOSPC, EDQUOT: return CopyError("На диске назначения закончилось место", isFatal: true)
        case ENXIO, ENODEV, ESTALE, ENOTCONN: return CopyError("Диск отключился", isFatal: true)
        case EROFS: return CopyError("Диск защищён от записи", isFatal: true)
        case EFBIG: return CopyError("\(action): файл слишком большой для этого диска. FAT32 не хранит файлы больше 4 ГБ")
        case EACCES, EPERM: return CopyError("\(action): нет доступа")
        case EIO: return CopyError("\(action): ошибка чтения или записи на диске")
        default: return CopyError("\(action): \(String(cString: strerror(code)))")
        }
    }
}

struct Cancelled: Error {}

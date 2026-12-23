import CopyCore
import Foundation

// Отдельный процесс для проверки: тест обрывает его в случайный миг (kill -9) и смотрит, что все данные целы.
// Вызов: CopyProbe copy|move both|replace источник назначение корзина
let arguments = CommandLine.arguments
let job = CopyJob(
    kind: arguments[1] == "move" ? .move : .copy, sources: [URL(fileURLWithPath: arguments[3])],
    destination: URL(fileURLWithPath: arguments[4]))
let bin = URL(fileURLWithPath: arguments[5])
job.onConflict = { _ in ConflictAnswer(.merge(arguments[2] == "replace" ? .replaceOld : .keepBoth)) }
job.hasTrash = { _ in true }
job.trash = { try FileManager.default.moveItem(at: $0, to: bin.appendingPathComponent(UUID().uuidString)) }
let report = job.run()
exit(report.outcome == .verified ? 0 : 1)

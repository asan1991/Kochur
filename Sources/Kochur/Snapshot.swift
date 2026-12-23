import AppKit
import CopyCore
import SwiftUI

/// Одна картинка: слева свойства источника, справа свойства копии.
///
/// Картинку рисует сама программа, поэтому доступ к записи экрана не нужен, а снимок получается и тогда,
/// когда источника уже нет: при перемещении его свойства запоминаются заранее.
@MainActor
enum Snapshot {
    static func save(_ report: JobReport) {
        guard let png = Self.png(report) else { return fail("Не удалось нарисовать картинку") }
        let stamp = DateFormatter()
        stamp.locale = Format.locale
        stamp.dateFormat = "yyyy-MM-dd 'в' HH.mm.ss"
        let name = String(report.source.name.prefix(80)).replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: "/", with: "-")
        let file = "Проверка копии \(name) \(stamp.string(from: report.finished)).png"
        NSApp.activate()
        // О замене файла с тем же именем спрашивает само окно macOS.
        let panel = NSSavePanel()
        panel.title = "Скриншот"
        panel.message = "Куда сохранить скриншот?"
        panel.nameFieldStringValue = file
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        // Сначала рабочий стол, потом папка, выбранная в прошлый раз.
        let last = UserDefaults.standard.string(forKey: "snapshotFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        panel.directoryURL = last ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try png.write(to: url, options: .atomic)
            UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "snapshotFolder")
            Finder.reveal([url.path])
        } catch { fail("Не удалось сохранить скриншот: \(error.localizedDescription)") }
    }

    static func png(_ report: JobReport) -> Data? {
        let renderer = ImageRenderer(content: SnapshotView(report: report).environment(\.colorScheme, .light))
        renderer.scale = 2
        guard let image = renderer.cgImage else { return nil }
        // Чёткость как у экрана Retina, а размер при открытии обычный: на точку приходится два пикселя.
        let picture = NSBitmapImageRep(cgImage: image)
        picture.size = NSSize(width: image.width / 2, height: image.height / 2)
        return picture.representation(using: .png, properties: [:])
    }

    private static func fail(_ text: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = text
        alert.runModal()
    }
}

/// Размер текста как в системе: основной 13, мелкий 11. Картинка занимает на экране столько же, сколько обычное окно свойств.
struct SnapshotView: View {
    let report: JobReport

    private var title: String {
        if report.outcome == .renamed { return "Перемещено в пределах одного диска" }
        switch report.hashesMatch {
        case true?: return report.kind == .move ? "Перемещено, файлы до и после совпадают" : "Источник и копия совпадают"
        case false?: return report.kind == .move ? "Файлы до и после не совпадают" : "Источник и копия не совпадают"
        case nil: return report.headline
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: report.isGood ? "checkmark.circle.fill" : "xmark.circle.fill").font(.system(size: 15))
                    .foregroundStyle(report.isGood ? Self.good : Self.bad)
                Text(title).fontWeight(.bold)
                Spacer()
                Text(Self.date(report.finished)).font(.system(size: 11)).foregroundStyle(.black.opacity(0.62))
            }
            HStack(alignment: .top, spacing: 10) {
                PropertyCard(title: report.kind == .move ? "Источник до перемещения" : "Источник", item: report.source)
                if let copy = report.copy { PropertyCard(title: report.kind == .move ? "На новом месте" : "Копия", item: copy) }
            }
            HashCard(report: report)
        }
        .font(.system(size: 13))
        .foregroundStyle(.black)
        .padding(12)
        .frame(width: 612)
        .background(Color(red: 0.91, green: 0.93, blue: 0.96))
    }

    static let good = Color(red: 0.1, green: 0.5, blue: 0.27)
    static let bad = Color(red: 0.78, green: 0.12, blue: 0.12)

    static func date(_ value: Date?) -> String {
        value?.formatted(Date.FormatStyle(date: .abbreviated, time: .standard).locale(Format.locale)) ?? "–"
    }
}

/// Суммы до и после одна под другой, чтобы их было легко сравнить глазами.
private struct HashCard: View {
    let report: JobReport

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Контрольные суммы SHA-256").fontWeight(.bold)
                if let count = report.source.combinedFiles {
                    Text("Общая сумма по всем файлам (\(count))").font(.system(size: 11)).foregroundStyle(.black.opacity(0.62))
                }
                Spacer(minLength: 0)
                if let match = report.hashesMatch {
                    Label(match ? "Совпадают" : "Не совпадают", systemImage: match ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .fontWeight(.bold).fixedSize()
                        .foregroundStyle(match ? SnapshotView.good : SnapshotView.bad)
                }
            }
            if report.outcome == .verified && report.source.hash == nil {
                Text("Нет файлов для сверки").foregroundStyle(.black.opacity(0.62))
            } else {
                row("До", report.source.hash)
                row("После", report.copy?.hash)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white, in: .rect(cornerRadius: 10))
    }

    private func row(_ label: String, _ hash: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).font(.system(size: 11)).foregroundStyle(.black.opacity(0.62)).frame(width: 36, alignment: .leading)
            // 64 знака системного моноширинного шрифта 13 pt занимают около 500 pt.
            Text(hash ?? "не считалась").font(.system(size: 13, design: .monospaced)).lineLimit(1).fixedSize()
        }
    }
}

private struct PropertyCard: View {
    let title: String
    let item: ItemProperties

    private var rows: [(String, String)] {
        let exact = item.bytes.formatted(.number.locale(Format.locale))
        var rows = [
            ("Тип", item.type), ("Размер", "\(exact) байт (\(Format.bytes(item.bytes)))"),
            ("Файлов", "\(item.files)"), ("Папок", "\(item.folders)"),
        ]
        if item.created != nil { rows.append(("Создано", SnapshotView.date(item.created))) }
        if item.modified != nil { rows.append(("Изменено", SnapshotView.date(item.modified))) }
        rows += [("Диск", item.volume), ("Где", item.path)]
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: 11)).foregroundStyle(.black.opacity(0.62))
            Text(item.name).fontWeight(.bold).lineLimit(2).padding(.bottom, 5)
            ForEach(rows, id: \.0) { label, value in
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(label).font(.system(size: 11)).foregroundStyle(.black.opacity(0.62)).frame(width: 60, alignment: .leading)
                    Text(value).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 3)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.white, in: .rect(cornerRadius: 10))
    }
}

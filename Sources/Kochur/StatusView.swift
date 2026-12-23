import AppKit
import CopyCore
import SwiftUI
import UniformTypeIdentifiers

enum Format {
    static let locale = Locale(identifier: "ru_RU")
    static func bytes(_ value: Int64) -> String { value.formatted(.byteCount(style: .file).locale(locale)) }
    static func speed(_ value: Double) -> String { bytes(Int64(value)) + "/с" }
    static func time(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds < 360_000 else { return "–" }
        let total = Int(seconds.rounded(.up))
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
    static func files(_ count: Int) -> String {
        let tens = count % 100, ones = count % 10
        let word = (11...14).contains(tens) ? "файлов" : ones == 1 ? "файл" : (2...4).contains(ones) ? "файла" : "файлов"
        return "\(count) \(word)"
    }
}

enum Palette {
    static let window = Color(red: 0.094, green: 0.11, blue: 0.137)
    static let teal = Color(red: 0.353, green: 0.784, blue: 0.69)
    static let green = Color(red: 0.55, green: 0.85, blue: 0.42)
    /// График на паузе.
    static let paused = Color(red: 1, green: 0.722, blue: 0.4)
    static func tint(_ phase: JobPhase) -> Color { phase == .verifying ? green : teal }
}

/// Размеры окна при масштабе 1. Настройка «Размер окна» умножает всё, вместе со шрифтами.
enum Layout {
    static let width: CGFloat = 450
    static let height: CGFloat = 280
    static let row: CGFloat = 36
    static let maxRows = 8
    /// Верхняя часть с графиком: вместе с одной строкой очереди получается ровно `height`.
    static let top = height - row - listPadding
    static let listPadding: CGFloat = 10

    static func size(rows: Int, scale: CGFloat) -> CGSize {
        CGSize(width: width * scale, height: (top + listPadding + row * CGFloat(min(maxRows, max(1, rows)))) * scale)
    }
}

extension EnvironmentValues {
    @Entry var scale: CGFloat = 1
}

/// Главное окно: сверху график и числа, снизу очередь, с которой окно растёт вниз.
struct StatusView: View {
    let queue: CopyQueue
    let settings: AppSettings
    let drop: ([URL]) -> Void
    let openSettings: () -> Void
    let openHistory: () -> Void
    @State private var isTargeted = false

    var body: some View {
        let scale = settings.windowSize.rawValue
        VStack(spacing: 0) {
            Group {
                if let job = queue.current {
                    ActiveJob(queue: queue, job: job, openSettings: openSettings)
                } else if let report = queue.lastReport {
                    FinishedJob(report: report, openSettings: openSettings, openHistory: openHistory)
                } else {
                    Welcome(isIntercepting: settings.interceptsPaste, openSettings: openSettings, openHistory: openHistory)
                }
            }
            .padding(EdgeInsets(top: 0, leading: 14 * scale, bottom: 6 * scale, trailing: 14 * scale))
            .frame(height: (queue.rows.isEmpty ? Layout.height : Layout.top) * scale)
            if !queue.rows.isEmpty { QueueList(queue: queue) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Palette.window.opacity(0.82))
        .background(Glass())
        .ignoresSafeArea()
        .tint(Palette.teal)
        .environment(\.scale, scale)
        .environment(\.colorScheme, .dark)
        .overlay {
            if isTargeted {
                RoundedRectangle(cornerRadius: 14).strokeBorder(Palette.teal, lineWidth: 2).padding(3).ignoresSafeArea()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            Task { @MainActor in
                var files: [URL] = []
                for provider in providers {
                    if let file = await Self.url(from: provider) { files.append(file) }
                }
                if !files.isEmpty { drop(files) }
            }
            return true
        }
    }

    private static func url(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

/// Верхняя строка: слева кнопки окна, рядом что происходит, справа крупно скорость.
private struct Header<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: Trailing
    @Environment(\.scale) private var scale

    var body: some View {
        HStack(spacing: 8 * scale) {
            Text(title).font(.system(size: 12 * scale, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            trailing
        }
        // Место под кнопками окна: их размер от масштаба не зависит.
        .padding(.leading, 66)
        .frame(height: max(38, 34 * scale))
    }
}

private struct SettingsButton: View {
    let action: () -> Void
    @Environment(\.scale) private var scale
    var body: some View {
        Button(action: action) { Image(systemName: "gearshape").font(.system(size: 13 * scale)) }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .accessibilityLabel("Настройки").help("Настройки")
    }
}

private struct ActiveJob: View {
    let queue: CopyQueue
    let job: CopyJob
    let openSettings: () -> Void
    @Environment(\.scale) private var scale

    private var title: String {
        if queue.isPaused { return "Пауза" }
        switch queue.progress.phase {
        case .waiting, .scanning: return "Считаю файлы"
        case .comparing: return "Сравниваю"
        case .copying: return job.kind == .move ? "Перемещение" : "Копирование"
        case .verifying: return "Проверка хэш-сумм"
        case .finishing, .done: return "Завершаю"
        }
    }

    var body: some View {
        let progress = queue.progress
        let isVerifying = progress.phase == .verifying || progress.phase == .comparing
        let tint = Palette.tint(progress.phase)
        VStack(alignment: .leading, spacing: 8 * scale) {
            Header(title: title) {
                Text(Format.speed(queue.speed)).font(.system(size: 18 * scale, weight: .bold)).monospacedDigit()
                    .foregroundStyle(tint).fixedSize()
            }
            .padding(.bottom, -6 * scale)
            let speedScale = SpeedScale(peak: queue.samples.map(\.speed).max() ?? 0)
            HStack(spacing: 5 * scale) {
                SpeedAxis(speedScale: speedScale)
                SpeedGraph(samples: queue.samples, fraction: queue.fraction, tint: queue.isPaused ? Palette.paused : tint, top: speedScale.top)
            }
            .frame(maxHeight: .infinity)
            HStack(alignment: .top, spacing: 8 * scale) {
                if isVerifying {
                    Figure(label: "Всего", value: "\(progress.filesTotal)")
                    Figure(label: "Осталось", value: Format.bytes(progress.verifyTotal - progress.verifyDone))
                    Figure(label: progress.phase == .comparing ? "Сверено" : "Скопировано", value: Format.bytes(progress.verifyDone))
                } else {
                    Figure(label: "Осталось файлов", value: "\(progress.filesLeft) из \(progress.filesTotal)")
                    Figure(label: "Осталось данных", value: Format.bytes(progress.bytesLeft))
                    Figure(label: "Скопировано", value: Format.bytes(progress.bytesDone))
                }
                Figure(label: "Осталось времени", value: Format.time(queue.secondsLeft))
            }
            HStack(spacing: 8 * scale) {
                Button { queue.togglePause() } label: {
                    Label(queue.isPaused ? "Продолжить" : "Пауза", systemImage: queue.isPaused ? "play.fill" : "pause.fill")
                        .frame(minWidth: 80 * scale)
                }
                .buttonStyle(PlainButton(isMain: true))
                Button("Отменить") { queue.cancelCurrent() }.buttonStyle(PlainButton(isMain: false))
                Spacer()
                Text("\(Int(queue.fraction * 100)) %").font(.system(size: 14 * scale, weight: .bold)).monospacedDigit()
                SettingsButton(action: openSettings)
            }
        }
    }
}

/// Очередь: название и мелко «откуда → куда». Текущая строка цветом графика, у готовых зелёная галочка.
private struct QueueList: View {
    let queue: CopyQueue
    @Environment(\.scale) private var scale

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(queue.rows) { row in
                        QueueLine(row: row, tint: Palette.tint(queue.progress.phase)) { queue.remove(row.jobID) }
                            .equatable()
                            .frame(height: Layout.row * scale)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: queue.rows.first { $0.state == .active }?.id) { _, id in
                if let id { scroll.scrollTo(id, anchor: .center) }
            }
        }
        .padding(.horizontal, 8 * scale)
        .padding(.top, 4 * scale)
        .padding(.bottom, 6 * scale)
        .background(.white.opacity(0.05))
    }
}

private struct QueueLine: View, Equatable {
    let row: QueueRow
    let tint: Color
    let remove: () -> Void
    @Environment(\.scale) private var scale

    nonisolated static func == (a: Self, b: Self) -> Bool { a.row == b.row && a.tint == b.tint }

    var body: some View {
        HStack(spacing: 8 * scale) {
            FileIcon(path: row.path, size: 22 * scale)
            VStack(alignment: .leading, spacing: 0) {
                Text(row.name).font(.system(size: 12 * scale, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(row.state == .active ? AnyShapeStyle(tint) : AnyShapeStyle(.primary))
                HStack(spacing: 4 * scale) {
                    if row.isSame { Text("уже есть, совпадает").foregroundStyle(Palette.green).fixedSize() }
                    Text(row.from).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "arrow.right").font(.system(size: 8 * scale, weight: .semibold))
                        .accessibilityLabel(row.kind == .move ? "перемещение в" : "копирование в")
                    Text(row.to).lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 10 * scale)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if row.state == .done || row.state == .failed {
                FileActions(source: row.path, result: row.result, destination: row.destination, size: 12 * scale)
            }
            mark
        }
        .padding(.horizontal, 8 * scale)
        .frame(maxHeight: .infinity)
        .background(row.state == .active ? Color.white.opacity(0.09) : .clear, in: .rect(cornerRadius: 8 * scale))
        .help("\(row.from) → \(row.to)")
    }

    @ViewBuilder private var mark: some View {
        switch row.state {
        case .done:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 14 * scale)).foregroundStyle(Palette.green)
                .accessibilityLabel("Готово")
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13 * scale)).foregroundStyle(.orange)
                .accessibilityLabel("Ошибка")
        case .waiting:
            Button(action: remove) { Image(systemName: "xmark.circle.fill").font(.system(size: 13 * scale)) }
                .buttonStyle(.plain).foregroundStyle(.tertiary).accessibilityLabel("Убрать из очереди")
        case .active: EmptyView()
        }
    }
}

private struct FinishedJob: View {
    let report: JobReport
    let openSettings: () -> Void
    let openHistory: () -> Void
    @Environment(\.scale) private var scale

    var body: some View {
        VStack(alignment: .leading, spacing: 10 * scale) {
            Header(title: "Готово") { EmptyView() }.padding(.bottom, -8 * scale)
            HStack(alignment: .top, spacing: 10 * scale) {
                Image(systemName: report.isGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 26 * scale)).foregroundStyle(report.isGood ? Palette.green : .orange)
                VStack(alignment: .leading, spacing: 2 * scale) {
                    Text(report.headline).font(.system(size: 15 * scale, weight: .bold))
                    Text(report.details).font(.system(size: 12 * scale)).foregroundStyle(.secondary).lineLimit(4)
                }
            }
            let notes = report.problems + (report.notices ?? [])
            if !notes.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4 * scale) {
                        ForEach(Array(notes.enumerated()), id: \.offset) { Text($0.element).textSelection(.enabled) }
                    }
                    .font(.system(size: 11 * scale)).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 8 * scale) {
                if report.canSnapshot {
                    Button { Snapshot.save(report) } label: { Text("Сделать скриншот") }
                        .buttonStyle(PlainButton(isMain: true))
                }
                if !report.resultPaths.isEmpty {
                    Button("Показать в Finder") { Finder.reveal(report.resultPaths) }.buttonStyle(PlainButton(isMain: false))
                }
                Spacer()
                IconButton("clock.arrow.circlepath", "История копирования", size: 13 * scale, action: openHistory)
                SettingsButton(action: openSettings)
            }
        }
    }
}

private struct Welcome: View {
    let isIntercepting: Bool
    let openSettings: () -> Void
    let openHistory: () -> Void
    @Environment(\.scale) private var scale

    var body: some View {
        VStack(alignment: .leading, spacing: 9 * scale) {
            Header(title: "") { EmptyView() }.padding(.bottom, -9 * scale)
            Text("Kochur готов").font(.system(size: 16 * scale, weight: .bold))
            Text(isIntercepting
                ? "Копируйте в Finder как обычно: ⌘C на файлах, потом ⌘V в нужной папке. Чтобы переместить, нажмите ⌥⌘V."
                : "Копирование по ⌘V выключено. Включить его можно в настройках.")
            Text("Ещё файлы можно бросить на это окно или выбрать «Службы» в меню по правой кнопке мыши.")
            Text("Чтобы Kochur забирал и файлы, перетащенные мышкой внутри Finder, включите это в настройках.")
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            HStack {
                Button("Настройки", action: openSettings).buttonStyle(PlainButton(isMain: false))
                Button("История", action: openHistory).buttonStyle(PlainButton(isMain: false))
                Spacer()
            }
        }
        .font(.system(size: 12 * scale))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Figure: View {
    let label: String
    let value: String
    @Environment(\.scale) private var scale

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 10.5 * scale)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            Text(value).font(.system(size: 13 * scale, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Шкала слева от графика: подписи стоят ровно у линий сетки, сверху единица.
private struct SpeedAxis: View {
    let speedScale: SpeedScale
    @Environment(\.scale) private var scale

    var body: some View {
        GeometryReader { area in
            let half = 6 * scale
            ForEach(Array((speedScale.labels + [speedScale.unit]).enumerated()), id: \.offset) { line, text in
                let y = area.size.height * (1 - CGFloat(line) / 4)
                Text(text).font(.system(size: 9.5 * scale)).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    .frame(width: area.size.width, alignment: .trailing)
                    .position(x: area.size.width / 2, y: min(max(y, half), area.size.height - half))
            }
        }
        .frame(width: 28 * scale)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Шкала скорости, \(speedScale.unit)")
    }
}

/// График как в Windows: по ширине – сколько пройдено, по высоте – скорость, пунктир – скорость сейчас.
struct SpeedGraph: View {
    let samples: [SpeedSample]
    let fraction: Double
    let tint: Color
    /// Скорость у верхнего края.
    let top: Double

    var body: some View {
        Canvas { context, size in
            var grid = Path()
            for step in 1..<10 {
                let x = size.width * CGFloat(step) / 10
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
            }
            for step in 1..<4 {
                let y = size.height * CGFloat(step) / 4
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(.primary.opacity(0.09)))

            guard let first = samples.first, let last = samples.last else { return }
            let point = { (sample: SpeedSample) in
                CGPoint(x: size.width * sample.fraction, y: size.height * (1 - sample.speed / top))
            }
            var line = Path()
            line.move(to: CGPoint(x: 0, y: point(first).y))
            samples.forEach { line.addLine(to: point($0)) }
            let end = CGPoint(x: size.width * max(fraction, last.fraction), y: point(last).y)
            line.addLine(to: end)
            var area = line
            area.addLine(to: CGPoint(x: end.x, y: size.height))
            area.addLine(to: CGPoint(x: 0, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(tint.opacity(0.22)))
            context.stroke(line, with: .color(tint), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            var level = Path()
            level.move(to: CGPoint(x: 0, y: end.y))
            level.addLine(to: CGPoint(x: size.width, y: end.y))
            context.stroke(level, with: .color(tint.opacity(0.55)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            context.fill(Path(ellipseIn: CGRect(x: end.x - 3.5, y: end.y - 3.5, width: 7, height: 7)), with: .color(tint))
        }
        .background(.black.opacity(0.28))
        .clipShape(.rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.1)))
        .accessibilityLabel("График скорости")
    }
}

struct FileIcon: View {
    let path: String
    let size: CGFloat
    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: size, height: size)
    }
}

/// Полупрозрачная подложка окна.
private struct Glass: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.appearance = NSAppearance(named: .darkAqua)
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Кнопки рисуются сами: системные тускнеют, пока окно не активно, а это окно почти всегда не активно.
struct PlainButton: ButtonStyle {
    let isMain: Bool
    @Environment(\.scale) private var scale

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12 * scale, weight: .medium)).lineLimit(1)
            .foregroundStyle(isMain ? Palette.window : .white)
            .padding(.horizontal, 12 * scale).frame(height: 24 * scale)
            .background(isMain ? Palette.teal : .white.opacity(0.12), in: .capsule)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(.capsule)
    }
}

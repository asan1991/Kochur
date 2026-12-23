import CopyCore
import HistoryKit
import SwiftUI

/// Три значка у готового файла: скопировать, исходная папка, папка назначения.
struct FileActions: View {
    let source: String
    let result: String?
    let destination: String
    var size: CGFloat = 12

    var body: some View {
        let from = (source as NSString).deletingLastPathComponent
        HStack(spacing: size * 0.3) {
            IconButton("doc.on.doc", "Скопировать готовый файл в буфер обмена", size: size) { if let result { Finder.copy(result) } }
                .disabled(result.map { !Finder.exists($0) } ?? true)
            IconButton("folder", "Открыть исходную папку", size: size) { Finder.open(from, selecting: source) }.disabled(!Finder.exists(from))
            IconButton("folder.fill", "Открыть папку назначения", size: size, tint: Palette.teal) { Finder.open(destination, selecting: result) }
                .disabled(!Finder.exists(destination))
        }
    }
}

struct OperationsView: View {
    let store: OperationStore
    @State private var query = ""
    @State private var isClearing = false

    private var found: [HistoryKit.Operation] {
        let words = query.split(separator: " ")
        return store.operations.filter { item in
            words.allSatisfy { item.source.localizedCaseInsensitiveContains($0) || item.destination.localizedCaseInsensitiveContains($0) }
        }
    }

    var body: some View {
        let list = found
        VStack(spacing: 0) {
            HStack {
                TextField("Поиск по имени и папке", text: $query).textFieldStyle(.roundedBorder)
                Button("Очистить") { isClearing = true }.disabled(store.operations.isEmpty)
            }
            .padding(12)
            if list.isEmpty {
                Text(query.isEmpty ? "Здесь появятся скопированные и перемещённые файлы" : "Ничего не нашлось")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(list) { OperationRow(item: $0) }.listStyle(.inset)
            }
            if store.isMemoryOnly {
                Text("Ключ недоступен: история только в памяти, на диск не пишется").font(.caption).foregroundStyle(.orange).padding(6)
            }
        }
        .frame(minWidth: 480, minHeight: 300)
        .confirmationDialog("Стереть историю копирования?", isPresented: $isClearing) {
            Button("Стереть", role: .destructive) { store.clear() }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Сами файлы не изменятся.") }
    }
}

private struct OperationRow: View {
    let item: HistoryKit.Operation

    var body: some View {
        let from = ((item.source as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
        let to = (item.destination as NSString).abbreviatingWithTildeInPath
        HStack(spacing: 8) {
            Image(systemName: item.isGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(item.isGood ? Palette.green : .orange)
                .accessibilityLabel(item.isGood ? "Готово" : "Ошибка")
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Text("\(from) → \(to)").font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text((item.isSame ? "Уже было, совпало" : item.isMove ? "Перемещение" : "Копирование") + " · " + Format.moment(item.date))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            FileActions(source: item.source, result: item.result, destination: item.destination, size: 14)
        }
        .padding(.vertical, 2)
        .help("\(from) → \(to)")
    }
}

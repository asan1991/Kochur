// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Kochur",
    platforms: [.macOS(.v15)],
    targets: [
        // Движок, очередь и правила без окон, поэтому они проверяются тестами.
        .target(name: "CopyCore"),
        // История буфера обмена и копирования: шифрование, сроки, что не сохранять.
        .target(name: "HistoryKit"),
        // Обновления: список разрешённых адресов, проверка подписи, сборка новой версии из патча.
        .target(name: "UpdateKit"),
        // Скачивание. Входит только в помощника.
        .target(name: "FetchKit", dependencies: ["UpdateKit"]),
        // Программа с окном, настройками и уведомлениями. Сетевого кода в ней нет.
        .executableTarget(name: "Kochur", dependencies: ["CopyCore", "HistoryKit", "UpdateKit"]),
        // Помощник в песочнице: единственный, кто выходит в интернет. Файлов пользователя не видит.
        .executableTarget(name: "KochurNet", dependencies: ["FetchKit", "UpdateKit"]),
        // Только для тестов: копирование в отдельном процессе, который можно оборвать.
        .executableTarget(name: "CopyProbe", dependencies: ["CopyCore"], path: "Tests/CopyProbe"),
        .testTarget(name: "CopyCoreTests", dependencies: ["CopyCore", "CopyProbe"]),
        .testTarget(name: "HistoryKitTests", dependencies: ["HistoryKit"]),
        .testTarget(name: "UpdateKitTests", dependencies: ["FetchKit", "UpdateKit"]),
    ],
    swiftLanguageModes: [.v5]
)

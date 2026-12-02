// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ResfetchShell",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "ResfetchShell",
            path: "Sources/ResfetchShell",
            // 壳层不追求 Swift 6 的严格并发检查：这里只有"起进程 + 开 WebView"，
            // 所有状态都在主线程上，反而是 v5 模式更省事。
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)

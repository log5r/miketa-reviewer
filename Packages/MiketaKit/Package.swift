// swift-tools-version: 6.4
import PackageDescription

/// 全ターゲットに共通の設定（設計書 3.1）。既定の隔離は指定しない。
let commonSwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "MiketaKit",
    platforms: [.macOS("27.0"), .iOS("27.2")],
    products: [
        // 全 OS。iOS でのビルド検査はこのプロダクトだけを対象にする（設計書 1.3）
        .library(name: "MiketaCore", targets: ["DiffCore", "GitKit", "WorkspaceKit", "SyntaxKit", "AgentKit"]),
        // macOS 専用
        .library(name: "MiketaMac", targets: ["ProcessKit", "LocalHost", "GitCLI", "AgentClaudeCode"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", from: "1.0.2"),
        .package(url: "https://github.com/tree-sitter/swift-tree-sitter.git", exact: "0.10.0"),
        .package(path: "../MiketaGrammars"),
    ],
    targets: [
        .target(
            name: "DiffCore",
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "GitKit",
            dependencies: ["DiffCore"],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "WorkspaceKit",
            dependencies: ["DiffCore", "GitKit", "AgentKit"],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "AgentKit",
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "ProcessKit",
            dependencies: [
                .product(name: "Subprocess", package: "swift-subprocess"),
            ],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "GitCLI",
            dependencies: ["GitKit", "DiffCore", "ProcessKit"],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "AgentClaudeCode",
            dependencies: ["AgentKit", "ProcessKit"],
            swiftSettings: commonSwiftSettings
        ),
        // 記録を再生する偽のエージェントの CLI（設計書 6.3）。テストだけが使う
        .executableTarget(
            name: "FakeAgentCLI",
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "LocalHost",
            dependencies: ["WorkspaceKit", "ProcessKit", "GitCLI", "AgentKit", "AgentClaudeCode"],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "SyntaxKit",
            dependencies: [
                .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
                .product(name: "MiketaGrammars", package: "MiketaGrammars"),
            ],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "DiffCoreTests",
            dependencies: ["DiffCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "GitKitTests",
            dependencies: ["GitKit"],
            resources: [.copy("Fixtures")],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "WorkspaceKitTests",
            dependencies: ["WorkspaceKit", "GitKit", "DiffCore", "AgentKit"],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "AgentKitTests",
            dependencies: ["AgentKit"],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "AgentClaudeCodeTests",
            dependencies: ["AgentClaudeCode", "AgentKit", "ProcessKit", "FakeAgentCLI"],
            resources: [.copy("Fixtures")],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "ProcessKitTests",
            dependencies: ["ProcessKit"],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "GitCLITests",
            dependencies: ["GitCLI", "GitKit", "ProcessKit", "DiffCore"],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "LocalHostTests",
            dependencies: ["LocalHost", "WorkspaceKit", "ProcessKit", "GitCLI", "GitKit", "DiffCore", "AgentKit", "AgentClaudeCode"],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "SyntaxKitTests",
            dependencies: ["SyntaxKit"],
            swiftSettings: commonSwiftSettings
        ),
        // 性能テスト（設計書 10.3）。MIKETA_PERF=1 のときだけ動く。`-c release` で実行する
        .testTarget(
            name: "PerformanceTests",
            dependencies: ["DiffCore", "SyntaxKit", "WorkspaceKit", "LocalHost", "GitCLI", "GitKit", "ProcessKit"],
            swiftSettings: commonSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)

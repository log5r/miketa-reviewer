// swift-tools-version: 6.4
import PackageDescription

/// tree-sitter の文法とクエリ（設計書 1.1）。
///
/// `Sources/TreeSitter*`、`Sources/MiketaGrammars/Queries`、`QuerySources` は `scripts/update-grammars.sh` が
/// `scripts/grammars.lock` から作る。直接編集しない。文法を足すときは、固定ファイルに行を足して
/// スクリプトを実行し、ここに C ターゲットを足して `MiketaGrammars` の依存に加える。

/// 文法の C ターゲット。`directory` は `parser.c` のあるディレクトリ（ターゲットの根からの相対パス）。
/// 取り込んだ C のコードは警告を出さないことを確かめてある。警告を出す文法は、`disabledWarnings` で
/// そのターゲットに限って抑える（設計書 1.1）。
func grammarTarget(
    _ name: String, directory: String = "src", hasScanner: Bool = true, disabledWarnings: [String] = []
) -> Target {
    .target(
        name: name,
        exclude: ["LICENSE"],
        sources: ["\(directory)/parser.c"] + (hasScanner ? ["\(directory)/scanner.c"] : []),
        cSettings: [.headerSearchPath(directory)] + disabledWarnings.map { .disableWarning($0) }
    )
}

let grammarTargets: [Target] = [
    grammarTarget("TreeSitterSwift"),
    grammarTarget("TreeSitterJSON", hasScanner: false),
    grammarTarget("TreeSitterC", hasScanner: false),
    grammarTarget("TreeSitterCPP"),
    grammarTarget("TreeSitterObjC", hasScanner: false),
    // scanner.c が size_t を 32 ビットの整数に入れる（長さは 32 ビットに収まる）
    grammarTarget("TreeSitterPython", disabledWarnings: ["shorten-64-to-32"]),
    grammarTarget("TreeSitterJavaScript"),
    grammarTarget("TreeSitterTypeScript", directory: "typescript/src"),
    grammarTarget("TreeSitterTSX", directory: "tsx/src"),
    grammarTarget("TreeSitterYAML", disabledWarnings: ["shorten-64-to-32"]),
    grammarTarget("TreeSitterTOML"),
    grammarTarget("TreeSitterMarkdown", directory: "tree-sitter-markdown/src"),
    grammarTarget("TreeSitterBash"),
    grammarTarget("TreeSitterGo", hasScanner: false),
    grammarTarget("TreeSitterRust"),
    grammarTarget("TreeSitterHTML"),
    grammarTarget("TreeSitterCSS"),
]

let package = Package(
    name: "MiketaGrammars",
    platforms: [.macOS("27.2"), .iOS("27.2")],
    products: [
        .library(name: "MiketaGrammars", targets: ["MiketaGrammars"]),
    ],
    targets: [
        .target(
            name: "MiketaGrammars",
            dependencies: grammarTargets.map { .target(name: $0.name) },
            resources: [.copy("Queries")],
            swiftSettings: [
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ]
        ),
    ] + grammarTargets,
    swiftLanguageModes: [.v6]
)

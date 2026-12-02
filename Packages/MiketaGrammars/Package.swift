// swift-tools-version: 6.4
import PackageDescription

/// tree-sitter の文法とクエリ（設計書 1.1）。
///
/// `Sources/TreeSitter*` と `Sources/MiketaGrammars/Queries` は `scripts/update-grammars.sh` が
/// `scripts/grammars.lock` から作る。直接編集しない。文法を足すときは、固定ファイルに行を足して
/// スクリプトを実行し、ここに C ターゲットを足して `MiketaGrammars` の依存に加える。
let grammarCSettings: [CSetting] = [
    .headerSearchPath("src"),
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
            dependencies: ["TreeSitterSwift", "TreeSitterJSON"],
            resources: [.copy("Queries")],
            swiftSettings: [
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ]
        ),
        .target(
            name: "TreeSitterSwift",
            exclude: ["LICENSE"],
            sources: ["src/parser.c", "src/scanner.c"],
            cSettings: grammarCSettings
        ),
        .target(
            name: "TreeSitterJSON",
            exclude: ["LICENSE"],
            sources: ["src/parser.c"],
            cSettings: grammarCSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)

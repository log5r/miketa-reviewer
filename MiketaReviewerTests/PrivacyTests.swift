import Foundation
import Testing

/// 利用状況を送らないこと（NFR-13）と、保護された場所の用途説明（NFR-17）。
///
/// NFR-13: アプリはサンドボックスの外で動く（仕様 7.1）ので、entitlements はネットワークへの接続を制限しない。
/// 代わりに、製品のコード（アプリと、アプリにリンクするパッケージ）がネットワークへ出る API や解析・クラッシュ報告の
/// SDK を使っていないことを、ソースの文字列で確かめる。git やエージェントの CLI を子プロセスとして実行するのは
/// 利用者の操作によるもので、ここでは対象にしない。ネットワークへ出る経路を足すとき（Sparkle の更新の確認など）は、
/// NFR-13 に照らして確かめたうえで、許す理由を添えてここを直す。
struct PrivacyTests {
    /// リポジトリの根（このファイルの 2 つ上）
    private static let repositoryRoot = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()

    /// 製品のコードのディレクトリ（テストと、取り込んだ文法の C のコードを除く）
    private static let productSourceDirectories = [
        "MiketaReviewer",
        "Packages/MiketaKit/Sources",
        "Packages/MiketaGrammars/Sources/MiketaGrammars",
    ]

    /// ネットワークへ出る API、解析・クラッシュ報告の SDK（正規表現）
    private static let forbiddenPatterns = [
        #"\bimport\s+(Network|MetricKit|CFNetwork)\b"#,
        #"\bURLSession\b"#,
        #"\bURLRequest\b"#,
        #"\bNSURLConnection\b"#,
        #"\bNSURLDownload\b"#,
        #"\bNW(Connection|Listener|Browser|PathMonitor|Endpoint)\b"#,
        #"\bnw_[a-z_]+\("#,
        #"\bCF(Socket|ReadStream|WriteStream|StreamCreatePairWithSocket)"#,
        #"\b(socket|connect|getaddrinfo|sendto)\("#,
        #"\bWKWebView\b"#,
        #"\b(Firebase|Crashlytics|Sentry|AppCenter|Bugsnag|TelemetryDeck|Mixpanel|Amplitude|PLCrashReporter)"#,
    ]

    /// 用途説明が要る保護された場所（仕様 NFR-17）
    static let usageDescriptionKeys = [
        "NSDocumentsFolderUsageDescription",
        "NSDesktopFolderUsageDescription",
        "NSDownloadsFolderUsageDescription",
        "NSRemovableVolumesUsageDescription",
        "NSNetworkVolumesUsageDescription",
        "NSFileProviderDomainUsageDescription",
        "NSLocalNetworkUsageDescription",
    ]

    private static func productSourceFiles() throws -> [URL] {
        var files: [URL] = []
        for directory in productSourceDirectories {
            let url = repositoryRoot.appending(path: directory, directoryHint: .isDirectory)
            let enumerator = try #require(FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil))
            for case let file as URL in enumerator where file.pathExtension == "swift" {
                files.append(file)
            }
        }
        return files
    }

    /// 製品のコードに、ネットワークへ出る API や解析・クラッシュ報告の SDK がない（NFR-13）。
    @Test func productCodeDoesNotReachTheNetwork() throws {
        let files = try Self.productSourceFiles()
        #expect(files.count > 50)
        // 既定の語の境界（Unicode の規則）では「URLSession.shared」が 1 語になり、`\b` が「.」の前に当たらない
        let expressions = try Self.forbiddenPatterns.map { try Regex($0).wordBoundaryKind(.simple) }
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (pattern, expression) in zip(Self.forbiddenPatterns, expressions) {
                let path = file.path(percentEncoded: false).replacing(Self.repositoryRoot.path(percentEncoded: false), with: "")
                #expect(text.firstMatch(of: expression) == nil, "\(path) matches \(pattern)")
            }
        }
    }

    /// 依存は仕様 7.8 で決めたものだけで、解析・クラッシュ報告の SDK を含まない（NFR-13）。
    /// 7.8 で決めた依存（Sparkle など）を足すときは、ここにも足す
    @Test func dependenciesAreTheDecidedOnes() throws {
        struct Resolved: Decodable {
            struct Pin: Decodable { var identity: String }
            var pins: [Pin]
        }
        for relativePath in [
            "Packages/MiketaKit/Package.resolved",
            "MiketaReviewer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        ] {
            let data = try Data(contentsOf: Self.repositoryRoot.appending(path: relativePath))
            let identities = Set(try JSONDecoder().decode(Resolved.self, from: data).pins.map(\.identity))
            #expect(identities == ["swift-subprocess", "swift-system", "swift-tree-sitter", "tree-sitter"], "\(relativePath)")
        }
    }

    /// 保護された場所の用途説明が、アプリの Info.plist にある（NFR-17）。
    @Test(arguments: usageDescriptionKeys)
    func declaresUsageDescription(key: String) throws {
        let description = try #require(Bundle.main.infoDictionary?[key] as? String)
        #expect(description.contains("MiketaReviewer"))
        #expect(description.contains("git"))
    }

    /// 用途説明が日本語に訳されている（NFR-17、NFR-10）。
    @Test(arguments: usageDescriptionKeys)
    func localizesUsageDescriptionInJapanese(key: String) throws {
        let url = try #require(Bundle.main.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: nil, localization: "ja"))
        let strings = try #require(NSDictionary(contentsOf: url) as? [String: String])
        let japanese = try #require(strings[key])
        #expect(japanese != Bundle.main.infoDictionary?[key] as? String)
        #expect(japanese.contains("MiketaReviewer"))
        #expect(japanese.contains("使用します"))
    }
}

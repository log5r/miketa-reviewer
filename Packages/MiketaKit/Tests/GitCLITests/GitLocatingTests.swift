import Foundation
import GitCLI
import ProcessKit
import Testing

/// git の実行ファイルの探索と、そのエラー（設計書 4.3、4.4）。
///
/// 偽のシムと `xcode-select` を一時ディレクトリに置く。実際の `/usr/bin/git` は実行しない。
struct GitLocatingTests {
    /// 一時ディレクトリに、空の PATH の項目、偽のシム、偽の xcode-select を置く
    func withFakeTools<T>(
        xcodeSelectSucceeds: Bool,
        versionOutput: String = "echo 'git version 2.54.0'",
        _ body: (_ locator: ExecutableLocator, _ shim: URL, _ shimRan: URL, _ emptyPath: URL) async throws -> T
    ) async throws -> T {
        try await TemporaryRepository.with(initialCommit: false) { repository in
            let empty = repository.root.appending(path: "empty-bin", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            let shimRan = repository.root.appending(path: "shim-ran")
            let shim = try repository.writeExecutable(
                "git-shim",
                "#!/bin/sh\n/usr/bin/touch '\(shimRan.path(percentEncoded: false))'\n\(versionOutput)\n"
            )
            let developer = repository.root.appending(path: "Developer", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: developer, withIntermediateDirectories: true)
            let xcodeSelect = try repository.writeExecutable(
                "xcode-select",
                xcodeSelectSucceeds
                    ? "#!/bin/sh\necho '\(developer.path(percentEncoded: false))'\n"
                    : "#!/bin/sh\necho 'xcode-select: error: no developer tools were found' >&2\nexit 2\n"
            )
            var configuration = ExecutableLocator.Configuration()
            configuration.gitShim = shim
            configuration.xcodeSelect = xcodeSelect
            configuration.workingDirectory = repository.root
            return try await body(ExecutableLocator(configuration: configuration), shim, shimRan, empty)
        }
    }

    @Test func missingGitIsNotFound() async throws {
        try await withFakeTools(xcodeSelectSucceeds: true) { locator, shim, _, empty in
            try FileManager.default.removeItem(at: shim)
            let error = await gitError {
                _ = try await GitRepositoryExecutor.locateGit(
                    override: nil,
                    environment: ProcessEnvironment(["PATH": empty.path(percentEncoded: false)]),
                    locator: locator
                )
            }
            #expect(error == .gitNotFound(nil))
        }
    }

    @Test func unverifiableShimIsNotUsedOrRun() async throws {
        try await withFakeTools(xcodeSelectSucceeds: false) { locator, _, shimRan, empty in
            let error = await gitError {
                _ = try await GitRepositoryExecutor.locateGit(
                    override: nil,
                    environment: ProcessEnvironment(["PATH": empty.path(percentEncoded: false)]),
                    locator: locator
                )
            }
            #expect(error == .gitNotFound(nil))
            #expect(!FileManager.default.fileExists(atPath: shimRan.path(percentEncoded: false)))
        }
    }

    @Test func unverifiableShimAsOverrideIsNotRunnable() async throws {
        try await withFakeTools(xcodeSelectSucceeds: false) { locator, shim, shimRan, empty in
            let error = await gitError {
                _ = try await GitRepositoryExecutor.locateGit(
                    override: shim,
                    environment: ProcessEnvironment(["PATH": empty.path(percentEncoded: false)]),
                    locator: locator
                )
            }
            #expect(error == .gitNotRunnable(shim))
            #expect(!FileManager.default.fileExists(atPath: shimRan.path(percentEncoded: false)))
        }
    }

    @Test func verifiedShimIsUsed() async throws {
        try await withFakeTools(xcodeSelectSucceeds: true) { locator, shim, shimRan, empty in
            let located = try await GitRepositoryExecutor.locateGit(
                override: nil,
                environment: ProcessEnvironment(["PATH": empty.path(percentEncoded: false)]),
                locator: locator
            )
            #expect(located.url == shim)
            #expect(located.source == .commandLineToolsShim)
            #expect(located.version == "git version 2.54.0")
            // 印のファイルが書かれる（シムを実行しないことを確かめるテストの前提）
            #expect(FileManager.default.fileExists(atPath: shimRan.path(percentEncoded: false)))
        }
    }

    @Test(arguments: [
        ("echo 'git version 2.37.9'", "git version 2.37.9" as String?),
        ("echo 'git version 2.31.0'", "git version 2.31.0"),
        ("echo 'git version 1.9.5'", "git version 1.9.5"),
        // 版を読めない、取れない git も断る
        ("echo 'hub version 2.14.2'", "hub version 2.14.2"),
        ("exit 1", nil),
        (":", nil),
    ])
    func gitThatIsTooOldOrUnknownIsUnsupported(versionOutput: String, line: String?) async throws {
        try await withFakeTools(xcodeSelectSucceeds: true, versionOutput: versionOutput) { locator, shim, _, empty in
            for override in [nil, shim] {
                let error = await gitError {
                    _ = try await GitRepositoryExecutor.locateGit(
                        override: override,
                        environment: ProcessEnvironment(["PATH": empty.path(percentEncoded: false)]),
                        locator: locator
                    )
                }
                #expect(error == .gitUnsupported(shim, version: line))
            }
        }
    }

    @Test func minimumVersionIsAccepted() async throws {
        try await withFakeTools(xcodeSelectSucceeds: true, versionOutput: "echo 'git version 2.38.0'") { locator, shim, _, empty in
            let located = try await GitRepositoryExecutor.locateGit(
                override: shim,
                environment: ProcessEnvironment(["PATH": empty.path(percentEncoded: false)]),
                locator: locator
            )
            #expect(located.url == shim)
        }
    }

    @Test func missingOverrideIsNotFound() async throws {
        try await withFakeTools(xcodeSelectSucceeds: true) { locator, _, _, empty in
            let missing = empty.appending(path: "no-such-git")
            let error = await gitError {
                _ = try await GitRepositoryExecutor.locateGit(
                    override: missing,
                    environment: ProcessEnvironment(["PATH": empty.path(percentEncoded: false)]),
                    locator: locator
                )
            }
            #expect(error == .gitNotFound(missing))
        }
    }

    @Test func overrideThatCannotRunIsNotRunnable() async throws {
        try await withFakeTools(xcodeSelectSucceeds: true) { locator, _, _, empty in
            let error = await gitError {
                _ = try await GitRepositoryExecutor.locateGit(
                    override: empty,
                    environment: ProcessEnvironment(["PATH": empty.path(percentEncoded: false)]),
                    locator: locator
                )
            }
            #expect(error == .gitNotRunnable(empty))
        }
    }

    @Test func gitOnThePathIsFound() async throws {
        let located = try await GitRepositoryExecutor.locateGit(
            override: nil,
            environment: ProcessEnvironment(["PATH": TemporaryRepository.searchPath])
        )
        #expect(located.version?.hasPrefix("git version") == true)
    }
}

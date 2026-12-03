import Foundation
@testable import ProcessKit
import Testing

/// 一時ディレクトリに実行できるスクリプトを書く
@discardableResult
func writeExecutable(_ script: String, named name: String, in directory: URL) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: name, directoryHint: .notDirectory)
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path(percentEncoded: false))
    return url
}

/// 偽のログインシェル。ユーザーの実際のシェルと rc の代わりに使う。
///
/// 受け取った引数を `$FAKE_SHELL_ARGUMENTS` に NUL 区切りで書き、起動のたびに `$FAKE_SHELL_RUNS` に 1 行足す。
/// rc の代わりに標準出力と標準エラーへ雑音を出し、変数を足してから、最後の引数（シェルに渡したコマンド）を
/// `/bin/sh` で実行する。nu の `^` は取り除く。終了コードは `$FAKE_SHELL_STATUS`（既定 0）。
/// `beforeCommand` は rc の代わりに、コマンドの前に実行する。
func makeFakeShell(named name: String, in directory: URL, beforeCommand: String = "") throws -> URL {
    try writeExecutable(
        """
        #!/bin/sh
        if [ -n "$FAKE_SHELL_ARGUMENTS" ]; then printf '%s\\0' "$@" > "$FAKE_SHELL_ARGUMENTS"; fi
        if [ -n "$FAKE_SHELL_RUNS" ]; then echo run >> "$FAKE_SHELL_RUNS"; fi
        echo "NOISE_FROM_STDOUT=1"
        printf 'NOISE_WITH_NUL=1\\0'
        echo "noise on standard error" >&2
        export FROM_RC=yes
        export SEEN_DISABLE_AUTO_UPDATE="$DISABLE_AUTO_UPDATE"
        export SEEN_IDENTIFIER="$MIKETA_RESOLVING_SHELL_ENVIRONMENT"
        export SHLVL=7 PWD=/fake/pwd _=/fake/underscore
        \(beforeCommand)
        for last; do :; done
        /bin/sh -c "${last#^}"
        echo "NOISE_AFTER_COMMAND=1"
        exit ${FAKE_SHELL_STATUS:-0}
        """,
        named: name,
        in: directory
    )
}

/// 偽の `path_helper`。`-s` の形式で PATH を出す
func makeFakePathHelper(path: String, in directory: URL) throws -> URL {
    try writeExecutable(
        """
        #!/bin/sh
        printf 'PATH="%s"; export PATH;\\nMANPATH="/fake/man"; export MANPATH;\\n' '\(path)'
        """,
        named: "path_helper",
        in: directory
    )
}

/// テスト用の構成。偽のシェル、偽の `path_helper`、一時ディレクトリの作業ディレクトリを使う
func fakeShellConfiguration(
    shell: URL?,
    directory: URL,
    environment extra: [String: String] = [:],
    knownDirectories: [URL] = []
) throws -> ShellEnvironment.Configuration {
    var environment = testEnvironment
    environment["FAKE_SHELL_ARGUMENTS"] = directory.appending(path: "arguments").path(percentEncoded: false)
    environment["FAKE_SHELL_RUNS"] = directory.appending(path: "runs").path(percentEncoded: false)
    for (name, value) in extra {
        environment[name] = value
    }
    var configuration = ShellEnvironment.Configuration(
        shell: shell,
        baseEnvironment: environment,
        workingDirectory: directory,
        knownDirectories: knownDirectories
    )
    configuration.pathHelper = try makeFakePathHelper(
        path: "/helper/a:/helper/b",
        in: directory.appending(path: "helper", directoryHint: .isDirectory)
    )
    configuration.terminationGracePeriod = .milliseconds(500)
    return configuration
}

/// 偽のシェルが受け取った引数
func recordedArguments(in directory: URL) throws -> [String] {
    let data = try Data(contentsOf: directory.appending(path: "arguments"))
    return data.split(separator: 0, omittingEmptySubsequences: false).dropLast().map {
        String(decoding: $0, as: UTF8.self)
    }
}

/// 偽のシェルが起動された回数
func recordedRuns(in directory: URL) -> Int {
    guard let text = try? String(contentsOf: directory.appending(path: "runs"), encoding: .utf8) else { return 0 }
    return text.split(whereSeparator: \.isNewline).count
}

/// PATH に入れるディレクトリの表記（末尾の `/` を除く）
func pathString(_ url: URL) -> String {
    var path = url.path(percentEncoded: false)
    while path.count > 1, path.hasSuffix("/") {
        path.removeLast()
    }
    return path
}

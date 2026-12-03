import Foundation
import XCTest

/// UI テストのプロセスで git を動かす（T40、T41）。ユーザーとシステムの設定は読まない
/// （アプリも `-MiketaIsolateGitConfig YES` で同じにする）
enum UITestGit {
    /// `arguments` を `folder` で実行し、標準出力を返す。終了コードが 0 でなければ失敗にする
    @discardableResult
    static func run(_ arguments: [String], in folder: URL, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " ")) failed", file: file, line: line)
        return String(decoding: data, as: UTF8.self)
    }

    /// 開くためのフォルダをリポジトリ（ブランチは `branch`）にし、`files` を最初のコミットに入れる
    @MainActor
    static func makeRepository(_ launch: UITestLaunch, files: [String], branch: String = "main") throws {
        let folder = launch.workspaceFolder
        try run(["init", "--quiet", "--initial-branch=\(branch)"], in: folder)
        for file in files {
            try launch.createItem(file)
        }
        try run(["add", "--all"], in: folder)
        try run(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--quiet", "-m", "Initial"], in: folder)
    }
}

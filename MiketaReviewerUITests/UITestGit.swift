import Foundation
import XCTest

/// UI テストのプロセスで git を動かす（T40、T41）。ユーザーとシステムの設定は読まない
/// （アプリも `-MiketaIsolateGitConfig YES` で同じにする）
enum UITestGit {
    /// 実行する git。UI テストのランナーは App Sandbox の中で動き、`/usr/bin/git`（xcrun のシム）は
    /// 「xcrun: error: cannot be used within an App Sandbox.」で失敗する。そのため、選ばれている開発者ディレクトリの
    /// git を直接実行する（`xcode-select` のリンク、Xcode の既定の場所、Command Line Tools の順に探す）
    static let executableURL: URL = {
        var developerDirectories: [String] = []
        if let directory = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] {
            developerDirectories.append(directory)
        }
        if let directory = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") {
            developerDirectories.append(directory)
        }
        developerDirectories += ["/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools"]
        let candidates = developerDirectories.map { "\($0)/usr/bin/git" } + ["/usr/bin/git"]
        let path = candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/git"
        return URL(filePath: path)
    }()

    /// `arguments` を `folder` で実行し、標準出力を返す。`expectingSuccess` なら、終了コードが 0 でなければ失敗にする
    /// （競合するマージのように、0 以外で終わるのが期待どおりのときは false を渡す）
    @discardableResult
    static func run(
        _ arguments: [String], in folder: URL, expectingSuccess: Bool = true, file: StaticString = #filePath, line: UInt = #line
    ) throws -> String {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = folder
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        try process.run()
        // 標準エラーは小さいので、標準出力を読み切ってから読む
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorOutput.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard expectingSuccess else { return String(decoding: data, as: UTF8.self) }
        XCTAssertEqual(
            process.terminationStatus, 0,
            "git \(arguments.joined(separator: " ")) failed: \(String(decoding: errorData, as: UTF8.self))",
            file: file, line: line
        )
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

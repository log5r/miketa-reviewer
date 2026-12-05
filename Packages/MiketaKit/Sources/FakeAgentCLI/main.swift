// 記録を再生する偽のエージェントの CLI（設計書 6.3、6.7）。プロバイダの結合テストが、ログインせずに
// プロセスの経路まで含めて回すために使う。
//
// 環境変数:
// - `FAKE_AGENT_SCENARIO`: 筋書きの JSON ファイル（手順の配列）
// - `FAKE_AGENT_LOG`: 受け取ったものを書き出す JSON Lines のファイル。1 行目は `{"arguments", "cwd"}`、
//   受け取った行は `{"line"}`、子プロセスを作ったら `{"childPID"}`
//
// 手順（どれも 1 つのキーを持つオブジェクト）:
// - `{"expect": "type"}` / `{"expect": "type:subtype"}`: その種類の行を受け取るまで読む。`control_request` は
//   `request.subtype`、`control_response` は `response.subtype` と比べる。標準入力が閉じたら終わる（終了コード 0）
// - `{"send": 値}`: 1 行で書く。文字列 `"$request_id"` は、最後に `expect` で受け取った制御要求の ID に置き換える
// - `{"stderr": 文字列}`: 標準エラーに 1 行書く
// - `{"write": {"path", "content"}}`: 作業ディレクトリからの相対パスにファイルを書く
// - `{"sleep": 秒}`
// - `{"spawnChild": true}`: 同じプロセスグループに `/bin/sleep 300` を作る
// - `{"ignoreTerm": true}`: SIGTERM を無視する
// - `{"exit": 終了コード}`
// 手順を終えたら、標準入力が閉じるまで読んで、終了コード 0 で終わる。
//
// 検出（設計書 6.8）のために、`--version` には `FAKE_AGENT_VERSION`（既定 `2.1.337`）を、`auth status` には
// ログイン済みの JSON を返して終わる（筋書きは読まない）。アプリの UI テスト（設計書 10.2）が `claude` の代わりに使う。
import Foundation

let environment = ProcessInfo.processInfo.environment

let commandLine = Array(CommandLine.arguments.dropFirst())
if commandLine == ["--version"] {
    print("\(environment["FAKE_AGENT_VERSION"] ?? "2.1.337") (Claude Code)")
    exit(0)
}
if commandLine == ["auth", "status"] {
    print(#"{"loggedIn":true,"authMethod":"fake"}"#)
    exit(0)
}
let logHandle: FileHandle? = environment["FAKE_AGENT_LOG"].flatMap { path in
    FileManager.default.createFile(atPath: path, contents: nil)
    return FileHandle(forWritingAtPath: path)
}

func log(_ object: [String: Any]) {
    guard let logHandle, let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
    logHandle.write(data + Data([0x0A]))
}

func writeLine(_ handle: FileHandle, _ data: Data) {
    handle.write(data + Data([0x0A]))
}

log(["arguments": Array(CommandLine.arguments.dropFirst()), "cwd": FileManager.default.currentDirectoryPath])

let steps: [[String: Any]] = {
    guard let path = environment["FAKE_AGENT_SCENARIO"],
          let data = FileManager.default.contents(atPath: path),
          let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
    return array
}()

nonisolated(unsafe) var lastRequestID: Any?

/// 1 行を読んで記録する。標準入力が閉じたら nil
func receive() -> [String: Any]? {
    guard let line = readLine(strippingNewline: true) else { return nil }
    log(["line": line])
    let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    return object ?? [:]
}

func matches(_ object: [String: Any], _ pattern: String) -> Bool {
    let parts = pattern.split(separator: ":", maxSplits: 1).map(String.init)
    guard object["type"] as? String == parts[0] else { return false }
    guard parts.count == 2 else { return true }
    let inner = (object["request"] ?? object["response"]) as? [String: Any]
    return inner?["subtype"] as? String == parts[1]
}

func substitute(_ value: Any) -> Any {
    switch value {
    case let text as String where text == "$request_id":
        return lastRequestID ?? NSNull()
    case let array as [Any]:
        return array.map(substitute)
    case let object as [String: Any]:
        return object.mapValues(substitute)
    default:
        return value
    }
}

func drainAndExit() -> Never {
    while receive() != nil {}
    exit(0)
}

for step in steps {
    if let pattern = step["expect"] as? String {
        while true {
            guard let object = receive() else { exit(0) }
            if matches(object, pattern) {
                if let id = object["request_id"] { lastRequestID = id }
                break
            }
        }
    } else if let value = step["send"] {
        let data = (try? JSONSerialization.data(withJSONObject: substitute(value), options: [.sortedKeys])) ?? Data()
        writeLine(.standardOutput, data)
    } else if let text = step["stderr"] as? String {
        writeLine(.standardError, Data(text.utf8))
    } else if let file = step["write"] as? [String: String], let path = file["path"] {
        FileManager.default.createFile(atPath: path, contents: Data((file["content"] ?? "").utf8))
    } else if let seconds = step["sleep"] as? Double {
        Thread.sleep(forTimeInterval: seconds)
    } else if step["spawnChild"] != nil {
        // posix_spawn の既定では、子は親のプロセスグループに入る
        var pid: pid_t = 0
        let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("300"), nil]
        defer { arguments.forEach { free($0) } }
        if posix_spawn(&pid, "/bin/sleep", nil, nil, arguments, environ) == 0 {
            log(["childPID": Int(pid)])
        }
    } else if step["ignoreTerm"] != nil {
        signal(SIGTERM, SIG_IGN)
    } else if let code = step["exit"] as? Int {
        exit(Int32(code))
    }
}
drainAndExit()

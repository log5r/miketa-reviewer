import AgentKit
import Foundation
import ProcessKit

/// 外部で作られたセッションの一覧（T69。設計書 6.7 の「外部のセッションの一覧」。仕様 AG-10、計画 3 の M11）。
///
/// Claude Code には一覧の公式の手段がないので、CLI がセッションを保存する内部ファイル
/// （`<設定のディレクトリ>/projects/<作業ディレクトリを変換した名前>/<ID>.jsonl`）を最善努力で読む。形式は版ごとに
/// 変わりうるので、読むのは題名（最初の利用者の発言）だけにし、日時はファイルの変更日時にする。会話の中身は読まない
public enum ClaudeCodeSessionFiles {
    /// 各ファイルの先頭から読む量。最初の発言はふつう先頭の数行にある
    public static let readLimit = 1 << 20
    /// CLI がディレクトリ名を切る長さ。超えると切って後ろに識別子を足す
    static let directoryNameLimit = 200
    /// 題名として返す文字数の上限（1 行にして切るのは呼ぶ側）
    static let promptLimit = 1000
    /// CLI が利用者の発言の形で入れる印。題名にしない
    static let markerPrefixes = ["<command-", "<local-command-", "<system-reminder", "<bash-", "<user-prompt-submit-hook"]

    /// セッションを保存するディレクトリ。環境の `CLAUDE_CONFIG_DIR`、なければ `~/.claude` の下の `projects`
    public static func projectsDirectory(environment: ProcessEnvironment, home: URL) -> URL {
        let configDirectory: URL
        if let configured = environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty {
            configDirectory = URL(filePath: (configured as NSString).expandingTildeInPath, directoryHint: .isDirectory)
        } else {
            configDirectory = home.appending(path: ".claude", directoryHint: .isDirectory)
        }
        return configDirectory.appending(path: "projects", directoryHint: .isDirectory)
    }

    /// 作業ディレクトリのパスから、CLI が使うディレクトリ名を作る。英数字（ASCII）以外の UTF-16 の単位をそれぞれ `-` にする
    static func directoryName(for path: String) -> String {
        String(path.utf16.map { unit -> Character in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: Character(UnicodeScalar(UInt8(unit)))
            default: "-"
            }
        })
    }

    /// 作業ディレクトリ `cwd` のセッションの一覧。新しい順。開けないファイルと、読める範囲に発言がないファイルは除く。
    /// メインアクターの外で動く
    @concurrent
    public static func summaries(projectsDirectory: URL, cwd: URL, readLimit: Int = readLimit) async -> [AgentSessionSummary] {
        var latest: [AgentSessionID: AgentSessionSummary] = [:]
        for directory in projectDirectories(in: projectsDirectory, cwd: cwd) {
            for summary in summaries(inProjectDirectory: directory, readLimit: readLimit) {
                if Task.isCancelled { return [] }
                if let existing = latest[summary.id], (existing.updatedAt ?? .distantPast) >= (summary.updatedAt ?? .distantPast) {
                    continue
                }
                latest[summary.id] = summary
            }
        }
        return latest.values.sorted { lhs, rhs in
            let left = lhs.updatedAt ?? .distantPast
            let right = rhs.updatedAt ?? .distantPast
            return left != right ? left > right : lhs.id.rawValue < rhs.id.rawValue
        }
    }

    /// `cwd` のセッションがあるディレクトリ。シンボリックリンクを解決したパスでも探す。長い名前は、先頭が同じものを探す
    static func projectDirectories(in projectsDirectory: URL, cwd: URL) -> [URL] {
        let paths = Set([cwd.standardizedFileURL.path(percentEncoded: false), cwd.resolvingSymlinksInPath().path(percentEncoded: false)])
            .map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        let fileManager = FileManager.default
        var found: [URL] = []
        for path in Set(paths).sorted() {
            let name = directoryName(for: path)
            if name.count <= directoryNameLimit {
                let directory = projectsDirectory.appending(path: name, directoryHint: .isDirectory)
                var isDirectory: ObjCBool = false
                if fileManager.fileExists(atPath: directory.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue {
                    found.append(directory)
                }
            } else {
                let prefix = String(name.prefix(directoryNameLimit)) + "-"
                let entries = (try? fileManager.contentsOfDirectory(
                    at: projectsDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
                )) ?? []
                found += entries.filter { entry in
                    entry.lastPathComponent.hasPrefix(prefix)
                        && (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                }
            }
        }
        return found
    }

    /// ディレクトリの直下の `<UUID>.jsonl` を読む
    static func summaries(inProjectDirectory directory: URL, readLimit: Int) -> [AgentSessionSummary] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.compactMap { entry -> AgentSessionSummary? in
            guard entry.pathExtension == "jsonl",
                  let uuid = UUID(uuidString: entry.deletingPathExtension().lastPathComponent),
                  let values = try? entry.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let handle = try? FileHandle(forReadingFrom: entry)
            else { return nil }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: readLimit), let prompt = firstPrompt(in: data, isComplete: data.count < readLimit) else {
                return nil
            }
            return AgentSessionSummary(
                id: AgentSessionID(uuid.uuidString.lowercased()),
                provider: .claudeCode,
                title: prompt,
                updatedAt: values.contentModificationDate
            )
        }
    }

    /// 最初の利用者の発言の文字列。`isComplete` が偽なら、最後の行（途中で切れているかもしれない）は読まない
    static func firstPrompt(in data: Data, isComplete: Bool) -> String? {
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        if !isComplete, data.last != UInt8(ascii: "\n"), !lines.isEmpty {
            lines.removeLast()
        }
        let userMarker = Data(#""user""#.utf8)
        for line in lines where line.range(of: userMarker) != nil {
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  object["type"] as? String == "user",
                  object["isMeta"] as? Bool != true,
                  object["isSidechain"] as? Bool != true,
                  let message = object["message"] as? [String: Any],
                  let text = promptText(message["content"])
            else { continue }
            return String(text.prefix(promptLimit))
        }
        return nil
    }

    /// 発言の内容の文字列（文字列か、`text` の要素の最初のもの）。空のもの、CLI が入れる印で始まるものは nil
    private static func promptText(_ content: Any?) -> String? {
        let text: String?
        if let string = content as? String {
            text = string
        } else if let blocks = content as? [[String: Any]] {
            text = blocks.first { $0["type"] as? String == "text" }?["text"] as? String
        } else {
            text = nil
        }
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              !markerPrefixes.contains(where: { trimmed.hasPrefix($0) })
        else { return nil }
        return trimmed
    }
}

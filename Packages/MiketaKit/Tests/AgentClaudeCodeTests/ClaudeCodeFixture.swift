import AgentKit
import Foundation
import Testing

/// 実際の `claude` から採った記録（`Fixtures/*.jsonl`）。1 行目は見出し（CLI の版と起動引数）で、
/// 2 行目からは `{"dir": "in" | "out" | "err" | "exit", "line": …}`
struct ClaudeCodeFixture {
    struct Line {
        enum Direction: String { case input = "in", output = "out", error = "err", exit }
        var direction: Direction
        var text: String
        var data: Data { Data(text.utf8) }
        var json: JSONValue? { JSONValue(parsing: data) }
    }

    let name: String
    let cliVersion: String
    let arguments: [String]
    let lines: [Line]

    init(_ name: String) throws {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures"))
        let text = try String(contentsOf: url, encoding: .utf8)
        let rows = text.split(separator: "\n").map { JSONValue(parsing: Data($0.utf8)) }
        let header = try #require(rows.first ?? nil)
        self.name = name
        cliVersion = try #require(header["cliVersion"]?.stringValue)
        arguments = header["arguments"]?.arrayValue?.compactMap(\.stringValue) ?? []
        lines = rows.dropFirst().compactMap { row in
            guard let row, let direction = row["dir"]?.stringValue.flatMap(Line.Direction.init(rawValue:)) else { return nil }
            return Line(direction: direction, text: row["line"]?.stringValue ?? "")
        }
    }

    var inputs: [Line] { lines.filter { $0.direction == .input } }
    var outputs: [Line] { lines.filter { $0.direction == .output } }

    static let names = [
        "text", "tools", "edit-write", "edit-all", "interrupt", "controls", "max-turns", "thinking", "reference",
        "no-initialize",
    ]
}

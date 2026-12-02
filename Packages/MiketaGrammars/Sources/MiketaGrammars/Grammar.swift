import Foundation
import TreeSitterJSON
import TreeSitterSwift

/// 取り込んだ文法（`scripts/grammars.lock` の id）。
///
/// 文法とクエリの中身は `scripts/update-grammars.sh` が取り込む。ハイライトでの使い方は `SyntaxKit` が決める。
public enum Grammar: String, CaseIterable, Sendable {
    case swift
    case json

    /// tree-sitter の言語（`const TSLanguage *`）。文法の静的なデータを指し、解放しない。
    public var language: OpaquePointer {
        switch self {
        case .swift: tree_sitter_swift()
        case .json: tree_sitter_json()
        }
    }

    /// 取り込んだクエリ（`highlights` など、拡張子 `.scm` を除いた名前）の URL。取り込んでいなければ nil。
    public func queryURL(named name: String) -> URL? {
        Bundle.module.url(forResource: name, withExtension: "scm", subdirectory: "Queries/\(rawValue)")
    }
}

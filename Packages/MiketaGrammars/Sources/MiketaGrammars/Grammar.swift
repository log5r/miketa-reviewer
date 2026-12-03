import Foundation
import TreeSitterBash
import TreeSitterC
import TreeSitterCPP
import TreeSitterCSS
import TreeSitterGo
import TreeSitterHTML
import TreeSitterJavaScript
import TreeSitterJSON
import TreeSitterMarkdown
import TreeSitterObjC
import TreeSitterPython
import TreeSitterRust
import TreeSitterSwift
import TreeSitterTOML
import TreeSitterTSX
import TreeSitterTypeScript
import TreeSitterYAML

/// 取り込んだ文法（`scripts/grammars.lock` の id）。
///
/// 文法とクエリの中身は `scripts/update-grammars.sh` が取り込む。ハイライトでの使い方は `SyntaxKit` が決める。
public enum Grammar: String, CaseIterable, Sendable {
    case swift
    case json
    case c
    case cpp
    case objc
    case python
    case javascript
    case typescript
    case tsx
    case yaml
    case toml
    case markdown
    case bash
    case go
    case rust
    case html
    case css

    /// tree-sitter の言語（`const TSLanguage *`）。文法の静的なデータを指し、解放しない。
    public var language: OpaquePointer {
        switch self {
        case .swift: tree_sitter_swift()
        case .json: tree_sitter_json()
        case .c: tree_sitter_c()
        case .cpp: tree_sitter_cpp()
        case .objc: tree_sitter_objc()
        case .python: tree_sitter_python()
        case .javascript: tree_sitter_javascript()
        case .typescript: tree_sitter_typescript()
        case .tsx: tree_sitter_tsx()
        case .yaml: tree_sitter_yaml()
        case .toml: tree_sitter_toml()
        case .markdown: tree_sitter_markdown()
        case .bash: tree_sitter_bash()
        case .go: tree_sitter_go()
        case .rust: tree_sitter_rust()
        case .html: tree_sitter_html()
        case .css: tree_sitter_css()
        }
    }

    /// 取り込んだクエリ（`highlights` など、拡張子 `.scm` を除いた名前）の URL。取り込んでいなければ nil。
    public func queryURL(named name: String) -> URL? {
        Bundle.module.url(forResource: name, withExtension: "scm", subdirectory: "Queries/\(rawValue)")
    }
}

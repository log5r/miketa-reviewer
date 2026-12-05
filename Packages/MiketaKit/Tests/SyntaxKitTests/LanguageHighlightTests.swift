import Foundation
@testable import SyntaxKit
import Testing

/// 言語ごとの固定例のハイライト（T18）。Swift と JSON は SyntaxHighlighterTests。
struct LanguageHighlightTests {
    /// 固定例と、期待するトークン種別
    struct Sample: Sendable, CustomTestStringConvertible {
        struct Expectation: Sendable {
            var token: String
            /// この文字列の後ろで最初に現れた `token` を見る
            var after: String?
            /// nil は塗らないこと
            var kind: TokenKind?
        }

        var language: LanguageID
        var text: String
        var expectations: [Expectation]

        var testDescription: String { language.rawValue }
    }

    private static func expect(_ token: String, after: String? = nil, _ kind: TokenKind?) -> Sample.Expectation {
        Sample.Expectation(token: token, after: after, kind: kind)
    }

    static let samples: [Sample] = [
        Sample(language: .c, text: """
            #include <stdio.h>
            #define MAX_SIZE 10
            /* block */
            typedef struct Point { int x; float y; } Point;
            static int add(int a, int b) {
                // comment
                if (a > MAX_SIZE) return -1;
                char c = 'z';
                printf("%d\\n", a + b);
                p->x = 1;
                return NULL == 0 ? true : false;
            }
            """, expectations: [
                expect("#include", .keyword),
                expect("<stdio.h>", .string),
                expect("#define", .preprocessor),
                expect("MAX_SIZE", .preprocessor),
                expect("/* block */", .comment),
                expect("typedef", .keyword),
                expect("Point", .type),
                expect("int", .type),
                expect("add", .function),
                expect("a", after: "add(int ", .variable),
                expect("// comment", .comment),
                expect("if", .keyword),
                expect("MAX_SIZE", after: "a > ", .constant),
                expect("-1", .number),
                expect("'z'", .character),
                expect("printf", .function),
                expect("\\n", .stringEscape),
                expect("->", .operator),
                expect("x", after: "p->", .property),
                expect("NULL", .constant),
                expect("true", .constant),
                expect(";", after: "return -1", .punctuation),
            ]),
        Sample(language: .cpp, text: """
            #include <vector>
            namespace app {
            template <typename T>
            class Box : public Base {
            public:
                explicit Box(T value) : value_(value) {}
                auto get() const -> T { return this->value_; }
            private:
                T value_;
            };
            }
            int main() { std::vector<int> v{1, 2}; v.push_back(nullptr == 0); return 0; }
            """, expectations: [
                expect("#include", .keyword),
                expect("namespace", .keyword),
                expect("app", .namespace),
                expect("template", .keyword),
                expect("typename", .keyword),
                expect("class", .keyword),
                expect("Box", .type),
                expect("public", .keyword),
                expect("Box", after: "explicit ", .function),
                expect("value", after: "Box(T ", .variable),
                expect("value_", .property),
                expect("auto", .type),
                expect("get", .function),
                expect("this", .builtinVariable),
                expect("std", .namespace),
                expect("vector", after: "std::", .type),
                expect("push_back", .function),
                expect("nullptr", .constant),
                expect("1", after: "v{", .number),
            ]),
        Sample(language: .objectiveC, text: """
            #import <Foundation/Foundation.h>
            @interface Greeter : NSObject
            @property (nonatomic, copy) NSString *name;
            - (void)greet:(NSString *)who;
            @end
            @implementation Greeter
            - (void)greet:(NSString *)who {
                // comment
                NSLog(@"Hello, %@", who);
                [self.name length];
                if (YES) { return; }
            }
            @end
            """, expectations: [
                expect("#import", .keyword),
                expect("<Foundation/Foundation.h>", .string),
                expect("@interface", .keyword),
                expect("Greeter", .type),
                expect("NSObject", .type),
                expect("@property", .keyword),
                expect("nonatomic", .constant),
                expect("NSString", .type),
                expect("greet:", .function),
                expect("who", .variable),
                expect("@end", .keyword),
                expect("// comment", .comment),
                expect("NSLog", .function),
                expect("\"Hello, %@\"", .string),
                expect("self", .builtinVariable),
                expect("name", after: "self.", .property),
                expect("length", .function),
                expect("if", .keyword),
                expect("YES", .constant),
            ]),
        Sample(language: .python, text: """
            import os
            from typing import List

            @dataclass
            class Point(Base):
                \"\"\"Doc string.\"\"\"
                MAX = 10

                def move(self, dx: int) -> None:
                    # comment
                    value = len("text\\n") + 1.5
                    if dx is None or True:
                        print(f"x={self.x}")
                    return Point()
            """, expectations: [
                expect("import", .keyword),
                expect("os", .namespace),
                expect("List", .type),
                expect("@dataclass", .attribute),
                expect("class", after: "@dataclass\n", .keyword),
                expect("Point", .type),
                expect("\"\"\"Doc string.\"\"\"", .documentationComment),
                expect("MAX", .constant),
                expect("10", .number),
                expect("def", .keyword),
                expect("move", .function),
                expect("self", .builtinVariable),
                expect("dx", .variable),
                expect("int", .type),
                expect("# comment", .comment),
                expect("len", .function),
                expect("\\n", .stringEscape),
                expect("1.5", .number),
                expect("None", after: "is ", .constant),
                expect("True", .constant),
                expect("x", after: "self.", .property),
                expect("return", .keyword),
            ]),
        Sample(language: .javaScript, text: """
            import { readFile } from "fs";
            // comment
            const MAX = 10;
            export default class Widget extends Base {
              constructor(name) { super(); this.name = name; }
              async render(items = []) {
                const re = /ab+c/g;
                for (const item of items) { console.log(`item ${item.id}`, 1.5, null, true); }
                return <div className="x">{this.name}</div>;
              }
            }
            """, expectations: [
                expect("import", .keyword),
                expect("readFile", .variable),
                expect("\"fs\"", .string),
                expect("// comment", .comment),
                expect("const", .keyword),
                expect("MAX", .constant),
                expect("10", .number),
                expect("Widget", .type),
                expect("constructor", .function),
                expect("name", after: "constructor(", .variable),
                expect("super", .builtinVariable),
                expect("this", .builtinVariable),
                expect("name", after: "this.", .property),
                expect("async", .keyword),
                expect("render", .function),
                expect("ab+c", .regex),
                expect("for", .keyword),
                expect("log", .function),
                expect("`item ", .string),
                expect("${", .punctuation),
                expect("null", .constant),
                expect("true", .constant),
                expect("div", .tag),
                expect("className", .tagAttribute),
            ]),
        Sample(language: .typeScript, text: """
            import type { Foo } from "./foo";
            interface Point { x: number; readonly y?: string }
            type Alias = Point | null;
            enum Color { Red = 1 }
            export function area<T extends Point>(p: T, scale = 2): number {
              // comment
              const value: Array<string> = [];
              return p.x * scale as number;
            }
            """, expectations: [
                expect("import", .keyword),
                expect("Foo", .type),
                expect("interface", .keyword),
                expect("Point", .type),
                expect("x", after: "{ ", .property),
                expect("number", .type),
                expect("readonly", .keyword),
                expect("type", after: "}\n", .keyword),
                expect("null", .constant),
                expect("enum", .keyword),
                expect("Red", .property),
                expect("function", .keyword),
                expect("area", .function),
                expect("extends", .keyword),
                expect("p", after: "area<T extends Point>(", .variable),
                expect("// comment", .comment),
                expect("Array", .type),
                expect("x", after: "p.", .property),
                expect("as", after: "scale ", .keyword),
            ]),
        Sample(language: .tsx, text: """
            import React from "react";
            type Props = { title: string };
            export const Card = ({ title }: Props): JSX.Element => {
              return <Card.Header className="card" onClick={() => null}>{title}</Card.Header>;
            };
            """, expectations: [
                expect("import", .keyword),
                expect("type", .keyword),
                expect("Props", .type),
                expect("title", .property),
                expect("string", .type),
                expect("Card", .function),
                expect("title", after: "({ ", .variable),
                expect("=>", .operator),
                expect("Card", after: "<", .tag),
                expect("Header", after: "<Card.", .tag),
                expect("className", .tagAttribute),
                expect("\"card\"", .string),
                expect("onClick", .tagAttribute),
                expect("null", .constant),
            ]),
        Sample(language: .yaml, text: """
            # comment
            name: miketa
            version: 1.2
            enabled: true
            empty: null
            list:
              - "quoted"
              - &anchor plain
            ref: *anchor
            tagged: !custom value
            """, expectations: [
                expect("# comment", .comment),
                expect("name", .property),
                expect(":", .punctuation),
                expect("miketa", .string),
                expect("1.2", .number),
                expect("true", .constant),
                expect("null", .constant),
                expect("-", .punctuation),
                expect("\"quoted\"", .string),
                expect("anchor", .label),
                expect("!custom", .type),
            ]),
        Sample(language: .toml, text: """
            # comment
            [package]
            name = "miketa"
            version = 1
            ratio = 0.5
            enabled = false
            date = 1979-05-27T07:32:00Z
            [[bin]]
            path.to = 'literal'
            """, expectations: [
                expect("# comment", .comment),
                expect("[", .punctuation),
                expect("package", .property),
                expect("name", .property),
                expect(" ", after: "name", nil),
                expect("=", .operator),
                expect("\"miketa\"", .string),
                expect("1", after: "version = ", .number),
                expect("0.5", .number),
                expect("false", .constant),
                expect("1979-05-27T07:32:00Z", .string),
                expect("[[", .punctuation),
                expect("to", after: "path.", .property),
                expect("'literal'", .string),
            ]),
        Sample(language: .markdown, text: """
            # Heading 1

            Some *emphasis* and `code`.

            ## Heading 2

            - item one
            - [x] done

            > quoted

            ```swift
            let x = 1
            ```

            [label]: https://example.com
            """, expectations: [
                expect("# Heading 1", .markupHeading),
                expect("## Heading 2", .markupHeading),
                // 段落の中（強調やコードのスパン）は埋め込みの文法（markdown_inline）が受け持つので塗らない
                expect("Some *emphasis* and `code`.", nil),
                expect("- ", .markupList),
                expect("[x]", .markupList),
                expect("> ", .punctuation),
                expect("quoted", .markupQuote),
                expect("```", .markupRaw),
                expect("swift", .label),
                expect("let x = 1", .markupRaw),
                expect("[label]", .markupLink),
                expect("https://example.com", .url),
            ]),
        Sample(language: .bash, text: """
            #!/bin/bash
            # comment
            export NAME="miketa $HOME"
            function greet() {
              local who=${1:-world}
              if [[ -n "$who" ]]; then
                echo "hi $who" | grep -q hi && return 0
              fi
            }
            greet "$@"
            """, expectations: [
                expect("#!/bin/bash", .preprocessor),
                expect("# comment", .comment),
                expect("export", .keyword),
                expect("NAME", .constant),
                expect("\"miketa ", .string),
                expect("$", after: "miketa ", .punctuation),
                expect("HOME", .builtinVariable),
                expect("function", .keyword),
                expect("greet", .function),
                expect("local", .keyword),
                expect("who", .variable),
                expect("if", .keyword),
                expect("-n", .operator),
                expect("then", .keyword),
                expect("echo", .function),
                expect("|", .operator),
                expect("-q", .variable),
                expect("&&", .operator),
                expect("0", after: "return ", .number),
                expect("fi", .keyword),
            ]),
        Sample(language: .go, text: """
            package main

            import "fmt"

            // Point is a point.
            type Point struct {
                X int
            }

            func (p *Point) Move(dx int) error {
                s := "text\\n"
                fmt.Println(s, len(s), 1.5, nil, true)
                return nil
            }
            """, expectations: [
                expect("package", .keyword),
                expect("import", .keyword),
                expect("\"fmt\"", .string),
                expect("// Point is a point.", .comment),
                expect("type", .keyword),
                expect("Point", after: "type ", .type),
                expect("struct", .keyword),
                expect("X", .property),
                expect("int", after: "X ", .type),
                expect("func", .keyword),
                expect("p", after: "func (", .variable),
                expect("Move", .function),
                expect(":=", .operator),
                expect("\\n", .stringEscape),
                expect("Println", .function),
                expect("len", .function),
                expect("1.5", .number),
                expect("nil", .constant),
                expect("true", .constant),
                expect("return", .keyword),
            ]),
        Sample(language: .rust, text: """
            use std::collections::HashMap;

            /// Doc comment
            #[derive(Debug)]
            pub struct Point { x: i32, name: String }

            const MAX: u32 = 10;

            impl Point {
                pub fn new(x: i32) -> Self {
                    // comment
                    let s = String::from("text\\n");
                    println!("{}", s);
                    Self { x, name: s }
                }
            }
            """, expectations: [
                expect("use", .keyword),
                expect("std", .namespace),
                expect("HashMap", .type),
                expect("/// Doc comment", .documentationComment),
                expect("derive", .preprocessor),
                expect("Debug", .type),
                expect("pub", .keyword),
                expect("struct", .keyword),
                expect("Point", .type),
                expect("x", after: "{ ", .property),
                expect("i32", .type),
                expect("MAX", .constant),
                expect("10", .number),
                expect("fn", .keyword),
                expect("new", .function),
                expect("Self", .type),
                expect("// comment", .comment),
                expect("let", .keyword),
                expect("from", .function),
                expect("\\n", .stringEscape),
                expect("println!", .preprocessor),
                expect("s", after: "\"{}\", ", .variable),
            ]),
        Sample(language: .html, text: """
            <!DOCTYPE html>
            <html lang="en">
            <!-- comment -->
            <head><title>Page</title></head>
            <body>
              <h1>Heading</h1>
              <a href="https://example.com">link &amp; more</a>
              <b>bold</b> <i>italic</i>
            </body>
            </html>
            """, expectations: [
                expect("<!", .punctuation),
                expect("DOCTYPE html", .constant),
                expect("html", after: "<!DOCTYPE html>\n<", .tag),
                expect("lang", .tagAttribute),
                expect("\"en\"", .string),
                expect("<!-- comment -->", .comment),
                expect("Page", .markupHeading),
                expect("Heading", .markupHeading),
                expect("href", .tagAttribute),
                expect("https://example.com", .url),
                expect("link", .markupLink),
                expect("&amp;", .keyword),
                expect("bold", .markupStrong),
                expect("italic", .markupEmphasis),
                expect("</", .punctuation),
            ]),
        Sample(language: .css, text: """
            @import url("base.css");
            /* comment */
            @media (max-width: 600px) {
              .card > #main:hover, a::before {
                color: #fff;
                margin: 0 auto 10px;
                font-family: "Helvetica", sans-serif !important;
                --custom-prop: calc(100% - 2em);
              }
            }
            """, expectations: [
                expect("@import", .keyword),
                expect("url", .function),
                expect("\"base.css\"", .string),
                expect("/* comment */", .comment),
                expect("@media", .preprocessor),
                expect("max-width", .property),
                expect("600", .number),
                expect("card", .type),
                expect(">", after: "card ", .operator),
                expect("main", .constant),
                expect("hover", .attribute),
                expect("a", after: ", ", .tag),
                expect("color", .property),
                expect("fff", .string),
                expect("!important", .keyword),
                expect("--custom-prop", .variable),
                expect("calc", .function),
            ]),
    ]

    @Test(arguments: samples)
    func highlightsFixedSample(sample: Sample) async throws {
        let highlighter = SyntaxHighlighter()
        let tree = try await highlighter.parse(sample.text, language: sample.language)
        let runs = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)

        #expect(tree.sExpression?.contains("ERROR") == false, "\(sample.language) sample has syntax errors")
        for expectation in sample.expectations {
            let kind = HighlightTestSupport.kind(
                of: expectation.token, in: sample.text, after: expectation.after, runs: runs
            )
            if let expected = expectation.kind {
                #expect(kind == expected, "\(sample.language): \(expectation.token)")
            } else {
                // 塗らない: どの区間とも重ならない
                let target = try #require(HighlightTestSupport.range(
                    of: expectation.token, in: sample.text, after: expectation.after
                ))
                #expect(!runs.contains { $0.range.overlaps(target) }, "\(sample.language): \(expectation.token)")
            }
        }
        HighlightTestSupport.assertWellFormed(runs, in: 0..<tree.utf16Length)
    }

    /// 編集を重ねた増分パースの結果が、全体からパースした結果と一致する（外部スキャナの状態の保存と復元を含む）。
    ///
    /// パースを区切らない（止めない）パーサで比べる。止めて再開したパースは、構文エラーを含む文書でエラー回復の
    /// 形が変わりうるため（設計書 8.3）、区切ると遅い機械でだけ結果が食い違う。
    @Test(arguments: samples)
    func incrementalParseMatchesFullParse(sample: Sample) async throws {
        let highlighter = SyntaxHighlighter(parseSlice: 0)
        var tree = try await highlighter.parse(sample.text, language: sample.language)

        for (edit, text) in Self.randomEdits(of: sample) {
            tree = try await highlighter.reparse(tree, edit: edit, newText: text)
            let full = try await highlighter.parse(text, language: sample.language)
            #expect(tree.sExpression == full.sExpression)
            let incrementalRuns = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)
            let fullRuns = try await highlighter.highlights(full, in: 0..<full.utf16Length)
            #expect(incrementalRuns == fullRuns)
        }
    }

    /// 区切りごとに止めて再開したパース（増分と全体）が、構文エラーを含まない文書では、止めずにパースした結果と一致する。
    @Test(arguments: samples)
    func slicedParseMatchesUnslicedParseWithoutErrors(sample: Sample) async throws {
        let halts = CheckpointCounter(cancelAt: nil)
        // tree-sitter はタイムアウトを 100 回の操作ごとに確かめるので、1 マイクロ秒ならほぼ毎回止まる
        let sliced = SyntaxHighlighter(parseSlice: 0.000_001, cancellationCheckpoint: halts.reach)
        let unsliced = SyntaxHighlighter(parseSlice: 0)
        var tree = try await sliced.parse(sample.text, language: sample.language)
        var parses = 1
        #expect(tree.sExpression == (try await unsliced.parse(sample.text, language: sample.language)).sExpression)

        for (edit, text) in Self.randomEdits(of: sample) {
            tree = try await sliced.reparse(tree, edit: edit, newText: text)
            parses += 1
            let expected = try await unsliced.parse(text, language: sample.language)
            guard !expected.hasError else { continue }
            #expect(tree.sExpression == expected.sExpression)
            #expect((try await sliced.parse(text, language: sample.language)).sExpression == expected.sExpression)
            parses += 1
        }
        // フックは区切りごとに 1 回呼ばれる。パースの回数より多ければ、途中で止めて再開している
        #expect(halts.count > parses, "\(halts.count) \(parses)")
    }

    /// 固定例に、種で決まる 20 回の編集を順に加えたもの（編集と、編集後の文書）
    private static func randomEdits(of sample: Sample) -> [(edit: TextEdit, text: String)] {
        // 固定例の語と、構文を崩しやすい文字を挿し込む（順序を固定するため Set は使わない）
        let pieces = sample.text.split(whereSeparator: \.isWhitespace).map(String.init) + ["\n", " ", "\"", "😀"]
        var generator = SeededGenerator(seed: UInt64(sample.language.rawValue.utf8.reduce(0) { $0 &* 31 &+ UInt64($1) }))
        var text = sample.text
        var edits: [(edit: TextEdit, text: String)] = []
        for _ in 0..<20 {
            var units = Array(text.utf16)
            let boundaries = HighlightTestSupport.characterBoundaries(of: text)
            let start = boundaries.randomElement(using: &generator)!
            let end = boundaries.filter { $0 >= start && $0 <= start + 12 }.randomElement(using: &generator)!
            let replacement = (0..<Int.random(in: 0...2, using: &generator))
                .map { _ in pieces.randomElement(using: &generator)! }.joined()
            units.replaceSubrange(start..<end, with: Array(replacement.utf16))
            text = String(decoding: units, as: UTF16.self)
            edits.append((TextEdit(range: start..<end, replacementLength: replacement.utf16.count), text))
        }
        return edits
    }

    /// 対応する言語のすべてに固定例がある
    @Test func everyLanguageHasSample() {
        let covered = Set(Self.samples.map(\.language)).union([.swift, .json])
        #expect(Set(LanguageRegistry.languages) == covered)
    }
}

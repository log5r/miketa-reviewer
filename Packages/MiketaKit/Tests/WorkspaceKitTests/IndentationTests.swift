import Testing
import WorkspaceKit

struct IndentationTests {
    @Test(arguments: [
        ("タブ", "func a() {\n\tif x {\n\t\ty()\n\t}\n}\n", Indentation.tabs),
        ("スペース 4", "func a() {\n    if x {\n        y()\n    }\n}\n", .spaces(width: 4)),
        ("スペース 2", "a:\n  b:\n    c: 1\n  d: 2\n", .spaces(width: 2)),
        ("CR だけの改行", "a\r  b\r    c\r", .spaces(width: 2)),
        ("CRLF の改行", "a\r\n\tb\r\n", .tabs),
        // 2 と 4 が同数なら小さいほう
        ("幅が同数", "a\n  b\nc\n    d\n", .spaces(width: 2)),
        // 差が 2〜8 に入らなければ幅は分からない
        ("幅が判定できない", "a\n          b\n          c\n", .spaces(width: nil)),
        // タブの行のほうが多い。桁揃えのスペースが少し混じる
        ("タブが多数", "a\n\tb\n\tc\n\td\n    e\n", .tabs),
        // ブロックコメントの「 *」はスペース 1 個なので数えない
        ("ブロックコメント", "/**\n * doc\n */\nfunc a() {\n\tb()\n}\n", .tabs),
    ] as [(String, String, Indentation)])
    func detects(name: String, text: String, expected: Indentation) {
        #expect(Indentation.detect(in: text) == expected, "\(name)")
    }

    @Test(arguments: [
        "",
        "no indentation\nat all\n",
        "   \n\t\n",                     // 空白だけの行は数えない
        "a\n\tb\n    c\n",               // タブとスペースが同数
        "a\n  \tb\n",                    // スペースの後にタブが続く行は数えない
    ])
    func undetermined(text: String) {
        #expect(Indentation.detect(in: text) == nil)
    }
}

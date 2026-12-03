@testable import SyntaxKit
import Testing

struct CaptureNameMappingTests {
    @Test func resolvesExactNames() {
        #expect(CaptureNameMapping.resolve("keyword") == .token(.keyword))
        #expect(CaptureNameMapping.resolve("comment.documentation") == .token(.documentationComment))
        #expect(CaptureNameMapping.resolve("variable.builtin") == .token(.builtinVariable))
        #expect(CaptureNameMapping.resolve("string.special.key") == .token(.property))
    }

    /// 表にない細分は、末尾の要素を外して探す（nvim-treesitter の細かい名前を同じ表で引ける）。
    @Test func fallsBackToParentNames() {
        #expect(CaptureNameMapping.resolve("keyword.conditional.ternary") == .token(.keyword))
        #expect(CaptureNameMapping.resolve("keyword.directive.define") == .token(.preprocessor))
        #expect(CaptureNameMapping.resolve("function.method.call") == .token(.function))
        #expect(CaptureNameMapping.resolve("markup.heading.1") == .token(.markupHeading))
        #expect(CaptureNameMapping.resolve("comment.todo") == .token(.comment))
    }

    @Test func ignoresKnownNamesThatAreNotColored() {
        #expect(CaptureNameMapping.resolve("spell") == .ignored)
        #expect(CaptureNameMapping.resolve("nospell") == .ignored)
        #expect(CaptureNameMapping.resolve("markup.strikethrough") == .ignored)
        #expect(CaptureNameMapping.resolve("_name") == .ignored)
    }

    @Test func reportsUnknownNames() {
        #expect(CaptureNameMapping.resolve("local.scope") == .unknown)
        #expect(CaptureNameMapping.resolve("injection.content") == .unknown)
        #expect(CaptureNameMapping.resolve("") == .unknown)
    }

    /// すべてのトークン種別に、対応表から届く（使われない種別を作らない）。
    @Test func everyTokenKindIsReachable() {
        let reachable = Set(CaptureNameMapping.table.values.compactMap { $0 })
        #expect(reachable == Set(TokenKind.allCases))
    }
}

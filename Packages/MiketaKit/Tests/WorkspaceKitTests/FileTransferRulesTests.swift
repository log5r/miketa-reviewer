import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func paths(_ strings: String...) -> [WorkspacePath] { strings.map(path) }

/// ドロップと貼り付けで動かす項目（T15。設計 2.5 の「移動とコピー＆ペースト」。仕様 FT-02）
struct FileTransferRulesTests {
    /// 別のフォルダへは、移動もコピーもそのまま受け付ける（親と子が両方あれば親だけ、順序は保つ）
    @Test func acceptsItemsIntoAnotherFolder() {
        let items = paths("b.txt", "src", "src/a.txt", "b.txt")
        #expect(FileTransferRules.items(items, for: .move, into: path("lib")) == paths("b.txt", "src"))
        #expect(FileTransferRules.items(items, for: .copy, into: path("lib")) == paths("b.txt", "src"))
        #expect(FileTransferRules.items(paths("src/a.txt"), for: .move, into: .root) == paths("src/a.txt"))
    }

    /// 自分自身と自分の配下へは、移動もコピーもできない（1 つでも当たれば全体を受け付けない）
    @Test func rejectsTheItemItselfAndItsDescendants() {
        for operation in [FileTransferOperation.move, .copy] {
            #expect(FileTransferRules.items(paths("src"), for: operation, into: path("src")) == nil)
            #expect(FileTransferRules.items(paths("src"), for: operation, into: path("src/core")) == nil)
            #expect(FileTransferRules.items(paths("a.txt", "src"), for: operation, into: path("src/core/deep")) == nil)
        }
        // 名前が前方一致するだけのフォルダは配下ではない
        #expect(FileTransferRules.items(paths("src"), for: .move, into: path("srcx")) == paths("src"))
    }

    /// 同じ場所への移動は何もしない。コピーは同じ場所でも受け付ける（複製の名前になる）
    @Test func movingWithinTheSameFolderIsANoOp() {
        #expect(FileTransferRules.items(paths("src/a.txt"), for: .move, into: path("src")) == nil)
        #expect(FileTransferRules.items(paths("a.txt", "b.txt"), for: .move, into: .root) == nil)
        #expect(FileTransferRules.items(paths("a.txt", "lib/b.txt"), for: .move, into: .root) == paths("lib/b.txt"))
        #expect(FileTransferRules.items(paths("src/a.txt"), for: .copy, into: path("src")) == paths("src/a.txt"))
    }

    /// 項目がない、ルートを含む
    @Test func rejectsEmptyAndRoot() {
        #expect(FileTransferRules.items([], for: .copy, into: .root) == nil)
        #expect(FileTransferRules.items([WorkspacePath.root], for: .copy, into: path("src")) == nil)
    }
}

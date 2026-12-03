import AppKit
import WorkspaceKit

/// `NSOutlineView` に対する行の操作の 1 つ（設計書 2.5）。親が nil の操作は最上位の行（ルートの子）に当たる。
enum FileTreeRowOperation {
    /// 項目を折りたたむ
    case collapse(FileTreeNode)
    /// 親の子を取り除く。添字は前の写しのもの
    case remove(IndexSet, parent: FileTreeNode?)
    /// 親の子を挿入する。添字は後の写しのもの
    case insert(IndexSet, parent: FileTreeNode?)
    /// 同じ項目のまま内容が変わったので、行を作り直す
    case reload(FileTreeNode)
    /// 項目を展開する
    case expand(FileTreeNode)
}

extension FileTreeRowOperation: Equatable {
    /// 項目は同一性で比べる（`FileTreeNode` の同一性がそのまま行の項目になる）
    static func == (lhs: FileTreeRowOperation, rhs: FileTreeRowOperation) -> Bool {
        switch (lhs, rhs) {
        case let (.collapse(a), .collapse(b)), let (.reload(a), .reload(b)), let (.expand(a), .expand(b)):
            a === b
        case let (.remove(a, p), .remove(b, q)), let (.insert(a, p), .insert(b, q)):
            a == b && p === q
        default:
            false
        }
    }
}

/// モデルの差（`FileTreeDifference`）を行の操作の列に写す（設計書 2.5）。`NSOutlineView` には触れない。
///
/// 順序は、折りたたみ（深いものが先）、親ごとの削除・挿入（浅い親が先）、再読込、展開（親が先）。
/// 削除と挿入は `beginUpdates` と `endUpdates` の間で行う。移動は差に現れないので作らない。
enum FileTreeRowUpdate {
    static func operations(
        for difference: FileTreeDifference,
        in snapshot: FileTreeSnapshot,
        root: FileTreeNode
    ) -> [FileTreeRowOperation] {
        var operations: [FileTreeRowOperation] = difference.collapsed.map { .collapse($0) }
        var reloads: [FileTreeRowOperation] = []
        for change in difference.childChanges {
            // ルートは行にしないので、ルートの子は親のない最上位の行になる
            let parent = change.parent === root ? nil : change.parent
            if !change.removed.isEmpty {
                operations.append(.remove(change.removed, parent: parent))
            }
            if !change.inserted.isEmpty {
                operations.append(.insert(change.inserted, parent: parent))
            }
            if !change.updated.isEmpty {
                let children = snapshot.children(of: change.parent)
                reloads += change.updated.compactMap { children.indices.contains($0) ? .reload(children[$0]) : nil }
            }
        }
        operations += reloads
        operations += difference.expanded.map { .expand($0) }
        return operations
    }
}

extension NSOutlineView {
    /// 行の操作を当てる。データソースは、呼ぶ前に後の写しから答えるようにしておく（設計書 2.5）。
    /// アニメーションは付けない（外部の変化が続いても行が揺れないように）
    func apply(_ operations: [FileTreeRowOperation]) {
        for case .collapse(let node) in operations {
            collapseItem(node)
        }
        beginUpdates()
        for operation in operations {
            switch operation {
            case let .remove(indexes, parent):
                removeItems(at: indexes, inParent: parent, withAnimation: [])
            case let .insert(indexes, parent):
                insertItems(at: indexes, inParent: parent, withAnimation: [])
            default:
                break
            }
        }
        endUpdates()
        for case .reload(let node) in operations {
            reloadItem(node, reloadChildren: false)
        }
        for case .expand(let node) in operations {
            expandItem(node)
        }
    }
}

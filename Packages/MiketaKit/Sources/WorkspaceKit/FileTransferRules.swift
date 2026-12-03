import Foundation

/// 移動かコピーか（T15。設計 2.5 の「移動とコピー＆ペースト」）
public enum FileTransferOperation: Sendable, Hashable {
    case move
    case copy
}

/// ドロップと貼り付けで動かす項目の決め方（T15。設計 2.5。仕様 FT-02）。純粋な関数で、ディスクに触れない
public enum FileTransferRules {
    /// ドロップ・貼り付けで実際に動かす項目（親と子が両方あれば親だけ。重複を除き、順序は保つ）。受け付けないなら nil。
    ///
    /// - `directory` がどれかの項目自身か配下なら nil（自分の中へは移せず、コピーもできない）
    /// - 移動では、すでに `directory` の直下にある項目を除く（同じ場所への移動は何もしない）。残りがなければ nil
    /// - 項目がなければ nil。ルートは動かせないので nil
    public static func items(
        _ paths: some Sequence<WorkspacePath>,
        for operation: FileTransferOperation,
        into directory: WorkspacePath
    ) -> [WorkspacePath]? {
        let outermost = WorkspacePath.outermost(paths)
        guard !outermost.isEmpty,
              !outermost.contains(where: { $0.isRoot || directory.isSelfOrDescendant(of: $0) })
        else { return nil }
        let items = switch operation {
        case .move: outermost.filter { $0.parent != directory }
        case .copy: outermost
        }
        return items.isEmpty ? nil : items
    }
}

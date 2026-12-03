import CoreServices
import WorkspaceKit

/// FSEvents のフラグを `ChangeScope` に変える（設計 3.5）。
///
/// FSEvents のフラグは同じパスの過去の変化のものが重なり、名前変更では元と先の区別もないので、
/// 作成・変更・削除・名前変更の区別には使わない。配下を見直す必要があるかどうかだけを決める。
enum FSEventTranslation {
    private static func has(_ flags: FSEventStreamEventFlags, _ flag: Int) -> Bool {
        flags & FSEventStreamEventFlags(flag) != 0
    }

    /// 1 つのイベントの見直す範囲。捨てるものは nil
    static func scope(for flags: FSEventStreamEventFlags) -> ChangeScope? {
        if has(flags, kFSEventStreamEventFlagMustScanSubDirs)
            || has(flags, kFSEventStreamEventFlagUserDropped)
            || has(flags, kFSEventStreamEventFlagKernelDropped)
            || has(flags, kFSEventStreamEventFlagRootChanged)
            || has(flags, kFSEventStreamEventFlagMount)
            || has(flags, kFSEventStreamEventFlagUnmount) {
            return .subtree
        }
        if has(flags, kFSEventStreamEventFlagEventIdsWrapped) || has(flags, kFSEventStreamEventFlagHistoryDone) {
            return nil
        }
        if has(flags, kFSEventStreamEventFlagItemIsDir),
           has(flags, kFSEventStreamEventFlagItemCreated)
            || has(flags, kFSEventStreamEventFlagItemRemoved)
            || has(flags, kFSEventStreamEventFlagItemRenamed) {
            return .subtree
        }
        return .item
    }

    /// FSEvents の 1 回の通知を、ワークスペースのイベントに変える。ルートの外のパスは捨てる
    /// （ただし、配下を見直す必要があるものはルートの見直しにする）
    static func events(
        paths: [String],
        flags: [FSEventStreamEventFlags],
        toWorkspacePath: (String) -> WorkspacePath?
    ) -> [FileSystemEvent] {
        zip(paths, flags).compactMap { path, flag in
            guard let scope = scope(for: flag) else { return nil }
            // RootChanged はルートのパスで届く。ルートが動いた後は相対パスにできないこともあるので、ルートとして扱う。
            // 通知の欠落（UserDropped、KernelDropped）はパスが "/" で届くことがあり、監視している全体を見直す必要がある（FSEvents.h）
            if has(flag, kFSEventStreamEventFlagRootChanged)
                || has(flag, kFSEventStreamEventFlagUserDropped)
                || has(flag, kFSEventStreamEventFlagKernelDropped) {
                return FileSystemEvent(path: .root, scope: .subtree)
            }
            guard let workspacePath = toWorkspacePath(path) else {
                // 配下の見直しがルートの外（ルートの祖先。階層でまとめられた）で届いたら、捨てずにルートを見直す
                return has(flag, kFSEventStreamEventFlagMustScanSubDirs) ? FileSystemEvent(path: .root, scope: .subtree) : nil
            }
            return FileSystemEvent(path: workspacePath, scope: scope)
        }
    }
}

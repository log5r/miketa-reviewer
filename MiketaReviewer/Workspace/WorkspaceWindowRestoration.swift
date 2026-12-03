import AppKit
import os

/// ワークスペースのウィンドウを AppKit の復元で作り直す（NFR-08、設計書 2.2）。
///
/// 記録にあるのはフォルダの正規化パスだけで、レイアウトは状態のファイルから読む。復元しないのは次のとき。
/// どの場合も完了ハンドラを 1 回だけ呼ぶ（呼ばないと AppKit の復元が終わらない）。
/// - ユニットテストのホスト（設計書 10.2）
/// - 記録にパスがない、識別子が違う
/// - フォルダが消えている、フォルダでなくなった（アラートは出さず、そのウィンドウだけを開かない）
final class WorkspaceWindowRestoration: NSObject, NSWindowRestoration {
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "App.restoration")

    static func restoreWindow(
        withIdentifier identifier: NSUserInterfaceItemIdentifier,
        state: NSCoder,
        completionHandler: @escaping (NSWindow?, (any Error)?) -> Void
    ) {
        let delegate = NSApplication.shared.delegate as? AppDelegate
        let manager = delegate?.configuration.isUnitTestHost == false ? delegate?.windowManager : nil
        restoreWindow(withIdentifier: identifier, state: state, manager: manager, completionHandler: completionHandler)
    }

    /// 復元の本体。`manager` が nil なら何も復元しない。
    static func restoreWindow(
        withIdentifier identifier: NSUserInterfaceItemIdentifier,
        state: NSCoder,
        manager: WorkspaceWindowManager?,
        completionHandler: @escaping (NSWindow?, (any Error)?) -> Void
    ) {
        guard let manager,
              identifier == WorkspaceWindowController.restorationIdentifier,
              let folder = folderURL(from: state)
        else {
            completionHandler(nil, nil)
            return
        }
        Task {
            do {
                let controller = try await manager.restoreWorkspace(at: folder)
                completionHandler(controller.window, nil)
            } catch {
                logger.notice("Did not restore a workspace window: \(String(describing: error), privacy: .private)")
                completionHandler(nil, error)
            }
        }
    }

    /// 記録にあるフォルダ。なければ nil
    static func folderURL(from state: NSCoder) -> URL? {
        guard let path = state.decodeObject(of: NSString.self, forKey: WorkspaceWindowController.folderPathRestorationKey) as String?,
              path.hasPrefix("/")
        else {
            return nil
        }
        return URL(filePath: path, directoryHint: .isDirectory)
    }
}

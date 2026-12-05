import AgentKit
import AppKit
import UserNotifications
import WorkspaceKit
import os

/// 通知センターに出す 1 件（T74。設計書 2.2 の「エージェントの通知」）
struct AgentNotification: Equatable, Sendable {
    /// ワークスペースの識別子（`WorkspaceID.hexDigest`）。押したときに前に出すウィンドウを探す
    var workspaceID: String
    var title: String
    var body: String
}

/// 知らせる出来事
enum AgentAttentionEvent: Equatable {
    case turnEnded(StopReason)
    /// 権限要求。値はツール呼び出しの題
    case permissionRequested(String)
}

/// 通知センターへの口（テストで差し替える）
@MainActor
protocol AgentNotificationPosting: AnyObject {
    /// 出す。初めてなら許可を求め、答えを待ってから出す。許可がなければ出さない
    func post(_ notification: AgentNotification) async
}

/// 通知の文言（純粋な関数。テストする）
enum AgentAttentionPresentation {
    /// 出来事の本文。知らせないもの（利用者が止めたターン）は nil
    static func body(for event: AgentAttentionEvent) -> String? {
        switch event {
        case .turnEnded(.cancelled):
            nil
        case .turnEnded(.endTurn):
            String(localized: "The agent finished its turn.", comment: "Notification shown when an agent turn ends while the app is in the background")
        case .turnEnded(.error):
            String(
                localized: "The agent’s turn ended with an error.",
                comment: "Notification shown when an agent turn ends with an error while the app is in the background"
            )
        case .turnEnded(.maxTokens), .turnEnded(.maxTurnRequests), .turnEnded(.refusal):
            String(
                localized: "The agent’s turn stopped.",
                comment: "Notification shown when an agent turn stops early (token limit, refusal) while the app is in the background"
            )
        case .permissionRequested(let title):
            String(
                localized: "The agent is waiting for permission: \(title)",
                comment: "Notification shown when the agent asks for permission while the app is in the background. The argument is a short description of the tool call"
            )
        }
    }

    /// Dock のバッジ。0 なら出さない
    static func badgeLabel(count: Int) -> String? {
        count > 0 ? count.formatted() : nil
    }
}

/// エージェントのターンの終わりと権限要求を、アプリが背面のときに通知センターと Dock のバッジで知らせる
/// （T74。仕様 AG-11。設計書 2.2 の「エージェントの通知」）。アプリ全体で 1 つ
@MainActor
final class AgentAttentionCenter {
    private let poster: any AgentNotificationPosting
    private let isAppActive: @MainActor () -> Bool
    /// 通知の設定（SET-06。T75）。偽なら通知もバッジも出さない
    private let isEnabled: @MainActor () -> Bool
    private let setBadge: @MainActor (String?) -> Void
    /// 背面にいる間に出した通知の数
    private(set) var pendingCount = 0
    /// 通知を押した。ワークスペースのウィンドウを前に出す（`AppDelegate` が設定する）
    var onActivateWorkspace: (@MainActor (String) -> Void)?
    /// 出している途中の通知（テストで待つ）
    private(set) var postingTask: Task<Void, Never>?

    init(
        poster: any AgentNotificationPosting,
        isAppActive: @escaping @MainActor () -> Bool = { NSApp.isActive },
        isEnabled: @escaping @MainActor () -> Bool = { true },
        setBadge: @escaping @MainActor (String?) -> Void = { NSApp.dockTile.badgeLabel = $0 }
    ) {
        self.poster = poster
        self.isAppActive = isAppActive
        self.isEnabled = isEnabled
        self.setBadge = setBadge
    }

    /// 出来事を知らせる。アプリが前面のとき、設定で切ってあるときは何もしない
    func notify(_ event: AgentAttentionEvent, workspaceID: String, folderName: String) {
        guard isEnabled(), !isAppActive(), let body = AgentAttentionPresentation.body(for: event) else { return }
        pendingCount += 1
        setBadge(AgentAttentionPresentation.badgeLabel(count: pendingCount))
        let notification = AgentNotification(workspaceID: workspaceID, title: folderName, body: body)
        let poster = poster
        let previous = postingTask
        postingTask = Task {
            await previous?.value
            await poster.post(notification)
        }
    }

    /// アプリが前面になった。バッジを消す
    func appDidBecomeActive() {
        guard pendingCount > 0 else { return }
        pendingCount = 0
        setBadge(nil)
    }

    /// 通知を押した
    func didOpenNotification(workspaceID: String) {
        onActivateWorkspace?(workspaceID)
    }
}

/// ウィンドウのターンの通知の受け手（設計書 6.4 の `TurnNotifying`。T74）。出来事をアプリの `AgentAttentionCenter` に渡す
final class AgentTurnNotifier: TurnNotifying {
    private weak var center: AgentAttentionCenter?
    private let workspaceID: String
    private let folderName: String

    init(center: AgentAttentionCenter?, workspaceID: String, folderName: String) {
        self.center = center
        self.workspaceID = workspaceID
        self.folderName = folderName
    }

    func turnDidEnd(_ summary: TurnSummary) {
        center?.notify(.turnEnded(summary.stopReason), workspaceID: workspaceID, folderName: folderName)
    }

    func permissionRequested(_ request: PermissionRequest) {
        center?.notify(.permissionRequested(request.toolCall.title), workspaceID: workspaceID, folderName: folderName)
    }
}

/// 通知センター（`UNUserNotificationCenter`）に出す口。押したときの応答も受ける
final class UserNotificationPoster: NSObject, AgentNotificationPosting, UNUserNotificationCenterDelegate {
    nonisolated static let workspaceKey = "workspace"
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "App.notifications")

    /// 通知を押した（ワークスペースの識別子）
    var onOpen: (@MainActor (String) -> Void)?

    /// 許可の状態に応じてすること
    enum AuthorizationStep: Equatable {
        /// まだ尋ねていない。尋ねて、許可されたら出す
        case request
        case post
        case skip
    }

    /// 許可の状態からすることを決める。状態はキャッシュせず、出すたびに読む（断った後にシステム設定で許可したときも出せる）
    nonisolated static func step(for status: UNAuthorizationStatus) -> AuthorizationStep {
        switch status {
        case .notDetermined: .request
        case .authorized, .provisional, .ephemeral: .post
        case .denied: .skip
        @unknown default: .skip
        }
    }

    /// delegate になる。起動のきっかけになった通知の応答も受けるため、`applicationWillFinishLaunching` で呼ぶ
    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    func post(_ notification: AgentNotification) async {
        let center = UNUserNotificationCenter.current()
        switch Self.step(for: await center.notificationSettings().authorizationStatus) {
        case .post:
            break
        case .skip:
            return
        case .request:
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound, .badge]) else { return }
            } catch {
                Self.logger.error("Could not request notification authorization: \(String(describing: error), privacy: .public)")
                return
            }
        }
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = .default
        content.threadIdentifier = notification.workspaceID
        content.userInfo = [Self.workspaceKey: notification.workspaceID]
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        do {
            try await center.add(request)
        } catch {
            Self.logger.error("Could not post a notification: \(String(describing: error), privacy: .public)")
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let workspaceID = response.notification.request.content.userInfo[Self.workspaceKey] as? String
        else { return }
        await MainActor.run {
            onOpen?(workspaceID)
        }
    }

    /// 前面のときは出さない（前面では知らせないので、ふつうは届かない）
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        []
    }
}

/// 通知センターを使わない口（ユニットテストのホスト、UI テスト）
final class DisabledNotificationPoster: AgentNotificationPosting {
    func post(_ notification: AgentNotification) async {}
}

import AppKit
import GitCLI
import GitKit
import ProcessKit
import WorkspaceKit

/// git の失敗の文言（T47。設計書 9 章。仕様 GIT-04、GIT-07、GIT-08）。
///
/// 説明には標準エラーの最後の数行を出し、git の出力の全体は「詳細を表示」で確かめられるようにする
extension ErrorPresenter {
    /// 説明に出す標準エラーの行の数（空行を除く）
    static let summaryLineLimit = 5

    /// コミットに失敗したとき（フックの失敗を含む）の文言。キャンセルなら nil
    static func content(forCommit error: any Error) -> Content? {
        if error is CancellationError { return nil }
        let message = String(localized: "The commit couldn’t be created.", comment: "Alert title when git commit failed, for example because a hook failed")
        if case CommitError.cannotPush(let destination) = error {
            return Content(
                message: String(localized: "The commit couldn’t be pushed.", comment: "Alert title when Commit and Push can't push, so nothing was committed"),
                informativeText: cannotPushReason(destination)
            )
        }
        if case CommitError.pushFailed(_, let underlying) = error {
            if underlying is CancellationError { return nil }
            return gitContent(
                message: String(localized: "The commit was created, but it couldn’t be pushed.", comment: "Alert title when Commit and Push committed but the push failed"),
                error: underlying
            )
        }
        return gitContent(message: message, error: error)
    }

    /// git の失敗を、題 `message` の文言にする。git の記録があれば説明に標準エラーの末尾を、詳細に出力の全体を入れる
    static func gitContent(message: String, error: any Error) -> Content {
        switch error {
        case GitError.commandFailed(let record):
            return Content(message: message, informativeText: summary(of: record), details: details(of: record))
        case GitError.processFailed(_, let record):
            return Content(
                message: message,
                informativeText: String(localized: "Git couldn’t be run, or it was stopped before it finished.", comment: "Alert detail when the git process couldn't start, timed out, or produced too much output"),
                details: details(of: record)
            )
        case GitError.remoteFailed(let failure, let record):
            return Content(message: message, informativeText: remoteFailureReason(failure), details: details(of: record))
        case GitError.gitNotFound:
            return Content(message: message, informativeText: String(
                localized: "Git isn’t installed. In Terminal, run “xcode-select --install” to install the Command Line Tools for Xcode.",
                comment: "Alert detail when Git isn't installed"
            ))
        case GitError.gitUnsupported(_, let version):
            return Content(message: message, informativeText: ChangesPresentation.gitTooOldMessage(found: version))
        case RepositoryError.notAvailable:
            return Content(message: message, informativeText: String(
                localized: "The repository isn’t available. Check that the folder is trusted and that Git can read the repository.",
                comment: "Alert detail when a Git operation was requested but the repository isn't open"
            ))
        default:
            return Content(message: message, informativeText: error.localizedDescription)
        }
    }

    /// コミットしてプッシュで、プッシュ先を決められなかった理由（コミットはしていない）
    static func cannotPushReason(_ destination: PushDestination) -> String {
        switch destination {
        case .detachedHead:
            String(
                localized: "You aren’t on a branch, so there’s nothing to push. Nothing was committed.",
                comment: "Alert detail when Commit and Push is used on a detached HEAD"
            )
        default:
            String(
                localized: "The repository has no remote. Add one with “git remote add”, then try again. Nothing was committed.",
                comment: "Alert detail when Commit and Push is used in a repository without remotes"
            )
        }
    }

    /// 分類できたリモートの失敗の原因と対処（GIT-07。T48 で対処を詳しくした）。
    /// このアプリは資格情報を尋ねず、git の credential helper と ssh-agent に任せる（NFR-12、GIT-33 は P1）
    static func remoteFailureReason(_ failure: RemoteFailure) -> String {
        switch failure {
        case .authentication(.httpsCredentials):
            String(
                localized: "Git couldn’t sign in to the remote over HTTPS. MiketaReviewer doesn’t ask for passwords. In Terminal, run “git fetch” in this folder once and sign in so that the credential helper saves your credentials in the keychain. If the host requires a token, use it as the password.",
                comment: "Alert detail when a fetch, pull, or push failed because HTTPS authentication failed"
            )
        case .authentication(.sshKey):
            String(
                localized: "The remote didn’t accept your SSH key. Add the key to ssh-agent in Terminal (for example, “ssh-add --apple-use-keychain ~/.ssh/id_ed25519”), and check that its public key is registered with the remote.",
                comment: "Alert detail when a fetch, pull, or push failed because the SSH key was rejected"
            )
        case .authentication(.hostKey):
            String(
                localized: "The SSH host key of the remote couldn’t be verified. Connect to the host once in Terminal (for example, “ssh -T git@example.com” with the remote’s host) and check the key before you accept it.",
                comment: "Alert detail when a fetch, pull, or push failed because the SSH host key is unknown or changed"
            )
        case .pushRejected(.nonFastForward):
            String(
                localized: "The remote branch has commits that aren’t in your branch. Pull, then push again.",
                comment: "Alert detail when a push was rejected as non-fast-forward"
            )
        case .pushRejected(.staleLease):
            String(
                localized: "The remote branch changed after it was last fetched, so it wasn’t replaced.",
                comment: "Alert detail when a force push with lease was rejected because the remote branch moved"
            )
        }
    }

    /// 説明に出す、標準エラー（空なら標準出力）の最後の行。どちらも空なら終了の状態
    static func summary(of record: CommandRecord) -> String {
        let stderr = String(decoding: record.standardErrorTail, as: UTF8.self)
        let stdout = String(decoding: record.standardOutputTail, as: UTF8.self)
        let source = stderr.contains(where: { !$0.isWhitespace }) ? stderr : stdout
        let lines = source.split(whereSeparator: \.isNewline).filter { $0.contains { !$0.isWhitespace } }
        if lines.isEmpty {
            return terminationDescription(of: record)
        }
        return lines.suffix(summaryLineLimit).joined(separator: "\n")
    }

    /// 「詳細を表示」の文字。実行したコマンド、終了の状態、作業ディレクトリ、標準エラー、標準出力の順
    static func details(of record: CommandRecord) -> String {
        let command = ([record.executable.path(percentEncoded: false)] + record.arguments).map(shellQuoted).joined(separator: " ")
        var parts = [
            "$ \(command)",
            terminationDescription(of: record),
            String(localized: "Folder: \(record.workingDirectory.path(percentEncoded: false))", comment: "Line in the details of a failed Git command. The argument is the working directory"),
        ]
        for (title, data, isTruncated) in [
            (String(localized: "Standard error:", comment: "Heading of the standard error output in the details of a failed Git command"),
             record.standardErrorTail, record.isStandardErrorTruncated),
            (String(localized: "Standard output:", comment: "Heading of the standard output in the details of a failed Git command"),
             record.standardOutputTail, record.isStandardOutputTruncated),
        ] where !data.isEmpty {
            var section = title + "\n"
            if isTruncated {
                section += String(localized: "(Only the end of the output is shown.)", comment: "Note in the details of a failed Git command when the output was cut") + "\n"
            }
            section += String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            parts.append("")
            parts.append(section)
        }
        return parts.joined(separator: "\n")
    }

    private static func terminationDescription(of record: CommandRecord) -> String {
        switch record.status {
        case .exited(let code)?:
            String(localized: "Git exited with code \(code).", comment: "Line in the details of a failed Git command. The argument is the exit code")
        case .signaled(let signal)?:
            String(localized: "Git was terminated by signal \(signal).", comment: "Line in the details of a failed Git command. The argument is the signal number")
        case nil:
            String(localized: "Git was stopped before it finished.", comment: "Line in the details of a failed Git command that timed out or was stopped")
        }
    }

    /// 端末に貼り付けられる形（空白や記号を含む引数は単一引用符で囲む）
    private static func shellQuoted(_ argument: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./=:@%+,"))
        guard argument.isEmpty || argument.unicodeScalars.contains(where: { !safe.contains($0) }) else { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// リモート操作とブランチの失敗の文言（T48。設計書 2.3 の「ブランチピッカーとリモート操作」、9 章。仕様 GIT-05〜GIT-08）
extension ErrorPresenter {
    /// fetch・pull・push の失敗の文言。キャンセルなら nil
    static func content(forRemote kind: RemoteOperationKind, error: any Error) -> Content? {
        if error is CancellationError { return nil }
        let message = switch kind {
        case .fetch: String(localized: "The fetch failed.", comment: "Alert title when git fetch failed")
        case .pull: String(localized: "The pull failed.", comment: "Alert title when git pull failed")
        case .push: String(localized: "The push failed.", comment: "Alert title when git push failed")
        }
        switch error {
        case RemoteOperationError.cannotPush(let destination):
            return Content(message: message, informativeText: pushDestinationReason(destination))
        case RemoteOperationError.busy:
            return Content(message: message, informativeText: SourceControlPresentation.reason(.busy))
        default:
            return gitContent(message: message, error: error)
        }
    }

    /// ブランチの切り替え・作成の失敗の文言。キャンセルなら nil
    static func content(forBranchSwitch error: any Error, creating: Bool) -> Content? {
        if error is CancellationError { return nil }
        let message = creating
            ? String(localized: "The branch couldn’t be created.", comment: "Alert title when creating a branch failed")
            : String(localized: "The branch couldn’t be switched.", comment: "Alert title when switching branches failed, for example because local changes would be overwritten")
        if case RemoteOperationError.busy = error {
            return Content(message: message, informativeText: SourceControlPresentation.reason(.busy))
        }
        return gitContent(message: message, error: error)
    }

    /// 進行中の操作の続行・中止・スキップの失敗の文言（T49。GIT-09）。キャンセルなら nil
    static func content(forOperation operation: InProgressOperation, action: OperationAction, error: any Error) -> Content? {
        if error is CancellationError { return nil }
        let message = OperationBannerPresentation.failureTitle(action, operation: operation)
        if case RemoteOperationError.busy = error {
            return Content(message: message, informativeText: SourceControlPresentation.reason(.busy))
        }
        return gitContent(message: message, error: error)
    }

    /// プッシュ先を決められなかった理由（何もしていない）
    static func pushDestinationReason(_ destination: PushDestination) -> String {
        switch destination {
        case .detachedHead:
            String(localized: "You aren’t on a branch, so there’s nothing to push.", comment: "Alert detail when Push is used on a detached HEAD")
        default:
            String(
                localized: "The repository has no remote. Add one with “git remote add”, then try again.",
                comment: "Alert detail when Push is used in a repository without remotes"
            )
        }
    }
}

/// アラートの付属のビュー。「詳細を表示」のボタンで、git の出力の欄を開閉する（設計書 9 章。GIT-08）
final class ErrorDetailsView: NSStackView {
    /// UI テストで探すための識別子
    static let toggleAccessibilityIdentifier = "error-details-toggle"
    static let textAccessibilityIdentifier = "error-details-text"

    let toggle = NSButton()
    let textView: NSTextView
    private let scrollView = NSTextView.scrollableTextView()
    private let onToggle: () -> Void

    /// - Parameter onToggle: 開閉した後に呼ぶ（アラートの配置し直し）
    init(details: String, onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
        textView = scrollView.documentView as! NSTextView
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        orientation = .vertical
        alignment = .leading
        spacing = 8
        // 閉じている間は、隠した欄の高さを取らない
        detachesHiddenViews = true

        toggle.setButtonType(.pushOnPushOff)
        toggle.bezelStyle = .pushDisclosure
        toggle.title = String(localized: "Show Details", comment: "Disclosure button that shows more details (Git's output in an error alert, a row in the agent conversation)")
        toggle.state = .off
        toggle.target = self
        toggle.action = #selector(toggleDetails(_:))
        toggle.setAccessibilityIdentifier(Self.toggleAccessibilityIdentifier)

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.string = details
        textView.setAccessibilityLabel(String(localized: "Git Output", comment: "Accessibility label of the Git output in an error alert"))
        textView.setAccessibilityIdentifier(Self.textAccessibilityIdentifier)
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.isHidden = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        addArrangedSubview(toggle)
        addArrangedSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.widthAnchor.constraint(equalToConstant: 420),
            scrollView.heightAnchor.constraint(equalToConstant: 160),
        ])
        frame.size = fittingSize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// 詳細を開いているか
    var isExpanded: Bool { !scrollView.isHidden }

    @objc private func toggleDetails(_ sender: NSButton) {
        setExpanded(sender.state == .on)
    }

    func setExpanded(_ expanded: Bool) {
        toggle.state = expanded ? .on : .off
        scrollView.isHidden = !expanded
        layoutSubtreeIfNeeded()
        frame.size = fittingSize
        onToggle()
    }
}

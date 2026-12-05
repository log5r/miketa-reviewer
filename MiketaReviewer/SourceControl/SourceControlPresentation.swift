import AppKit
import GitKit
import WorkspaceKit

/// ブランチピッカーとリモート操作の文言（T48。設計書 2.3 の「ブランチピッカーとリモート操作」。仕様 GIT-05〜GIT-08、NFR-09）
nonisolated enum SourceControlPresentation {
    // MARK: - コマンドの名前（メニューとツールバー）

    static var fetch: String {
        String(localized: "Fetch", comment: "Source Control menu item and toolbar item that fetches from all remotes")
    }

    static var pull: String {
        String(localized: "Pull", comment: "Source Control menu item and toolbar item that pulls from the upstream branch")
    }

    static var push: String {
        String(localized: "Push", comment: "Source Control menu item, toolbar item, and button of the sheet that asks which remote to push to. Pushes the current branch")
    }

    static var forcePush: String {
        String(localized: "Force Push…", comment: "Alternate Source Control menu item (Option key) that force pushes the current branch with lease")
    }

    static var newBranch: String {
        String(localized: "New Branch…", comment: "Source Control menu item and branch picker item that creates a branch from HEAD and switches to it")
    }

    static var branchPicker: String {
        String(localized: "Branch", comment: "Label of the branch picker toolbar item")
    }

    static var remoteBranchesHeader: String {
        String(localized: "Remote Branches", comment: "Section header in the branch picker for branches that exist only on a remote")
    }

    static var stop: String {
        String(localized: "Stop", comment: "Button and menu item that stops a running operation (a fetch, pull, or push in the toolbar; the agent's turn in the agent panel and the Agent menu)")
    }

    static var activityLabel: String {
        String(localized: "Git Activity", comment: "Label of the toolbar item that shows the progress of a fetch, pull, or push")
    }

    // MARK: - ブランチピッカー

    /// ピッカーのボタンの文字。ブランチ名、detached は短いハッシュ。読み込んでいなければ空
    static func pickerTitle(for state: RepositoryState) -> String {
        state.branchDisplayName ?? ""
    }

    /// ピッカーの読み上げの値（ブランチ名）。ラベルはツールバーの項目の名前（「ブランチ」）になる。読み込んでいなければ nil
    static func pickerAccessibilityValue(for state: RepositoryState) -> String? {
        guard let name = state.branchDisplayName else { return nil }
        if case .loaded(let snapshot) = state, snapshot.status.branch.head == .detached {
            return String(localized: "detached HEAD at \(name)", comment: "Accessibility value of the branch picker when HEAD is detached. Read after the label “Branch”. The argument is a short commit hash")
        }
        return name
    }

    /// detached HEAD の項目（無効の項目としてメニューの先頭に出す）
    static func detachedItemTitle(commit: ObjectID?) -> String {
        guard let commit else {
            return String(localized: "Detached HEAD", comment: "Disabled branch picker item when HEAD is detached before the first commit")
        }
        return String(localized: "Detached HEAD at \(String(commit.hex.prefix(7)))", comment: "Disabled branch picker item when HEAD is detached. The argument is a short commit hash")
    }

    // MARK: - ahead/behind（仕様 3.1）

    /// プルのボタンに添える数（behind）。0、上流がない、消えたときは nil
    static func behindCount(for state: RepositoryState) -> Int? {
        guard case .loaded(let snapshot) = state, let counts = snapshot.status.branch.aheadBehind, counts.behind > 0 else { return nil }
        return counts.behind
    }

    /// プッシュのボタンに添える数（ahead）。0、上流がない、消えたときは nil
    static func aheadCount(for state: RepositoryState) -> Int? {
        guard case .loaded(let snapshot) = state, let counts = snapshot.status.branch.aheadBehind, counts.ahead > 0 else { return nil }
        return counts.ahead
    }

    /// ボタンの文字（数）。数がなければ空
    static func countTitle(_ count: Int?) -> String {
        count.map { $0.formatted() } ?? ""
    }

    /// プルのボタンの読み上げの値（behind の数）。ラベルはツールバーの項目の名前（「プル」）になる。数がなければ nil
    static func pullAccessibilityValue(behind: Int?) -> String? {
        behind.map { String(localized: "\($0) commits to pull", comment: "Accessibility value of the Pull toolbar button, read after the label “Pull”. The argument is the number of commits the branch is behind its upstream") }
    }

    /// プッシュのボタンの読み上げの値（ahead の数）。ラベルはツールバーの項目の名前（「プッシュ」）になる。数がなければ nil
    static func pushAccessibilityValue(ahead: Int?) -> String? {
        ahead.map { String(localized: "\($0) commits to push", comment: "Accessibility value of the Push toolbar button, read after the label “Push”. The argument is the number of commits the branch is ahead of its upstream") }
    }

    // MARK: - ヘルプタグ

    /// コマンドのヘルプタグ。実行できなければ理由
    static func help(for command: SourceControlCommand, blocker: SourceControlBlocker?) -> String {
        if let blocker {
            return reason(blocker)
        }
        return switch command {
        case .fetch:
            String(localized: "Fetch from all remotes", comment: "Help tag of the Fetch toolbar button")
        case .pull:
            String(localized: "Pull from the upstream branch", comment: "Help tag of the Pull toolbar button")
        case .push:
            String(localized: "Push the current branch (hold Option in the Source Control menu to force push)", comment: "Help tag of the Push toolbar button")
        case .forcePush:
            String(localized: "Force push the current branch with lease", comment: "Help tag of the Force Push menu item")
        case .switchBranch:
            String(localized: "Switch branches or create a branch", comment: "Help tag of the branch picker toolbar item")
        case .createBranch:
            String(localized: "Create a branch from the current commit and switch to it", comment: "Help tag of the New Branch menu item")
        }
    }

    /// 実行できない理由
    static func reason(_ blocker: SourceControlBlocker) -> String {
        switch blocker {
        case .unavailable:
            String(localized: "The repository isn’t ready.", comment: "Help tag of a Git command while the repository isn't loaded")
        case .busy:
            String(localized: "Another Git operation is running.", comment: "Help tag of a Git command while a fetch, pull, or push is running")
        case .noRemote:
            String(localized: "The repository has no remote.", comment: "Help tag of Fetch or Push when the repository has no remote")
        case .noUpstream:
            String(localized: "The current branch has no upstream branch. Push it first to set one.", comment: "Help tag of Pull when the branch has no upstream")
        case .upstreamGone:
            String(localized: "The upstream branch no longer exists on the remote.", comment: "Help tag of Pull when the upstream branch was deleted")
        case .detachedHead:
            String(localized: "You aren’t on a branch.", comment: "Help tag of Pull or Push on a detached HEAD")
        case .noCommit:
            String(localized: "Make the first commit before creating a branch.", comment: "Help tag of New Branch before the first commit")
        }
    }

    // MARK: - 進捗

    /// 進捗の項目の文字。操作の最中でなければ nil
    static func status(for activity: RemoteOperations.Activity) -> String? {
        guard case .running(let kind, let progress) = activity else { return nil }
        let percent = progress?.fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) }
        switch (kind, progress?.phase, percent) {
        case (.fetch, let phase?, let percent?):
            return String(localized: "Fetching: \(phase) \(percent)", comment: "Toolbar progress of a fetch. The arguments are Git's progress phase and the percentage")
        case (.pull, let phase?, let percent?):
            return String(localized: "Pulling: \(phase) \(percent)", comment: "Toolbar progress of a pull. The arguments are Git's progress phase and the percentage")
        case (.push, let phase?, let percent?):
            return String(localized: "Pushing: \(phase) \(percent)", comment: "Shown under the commit message while pushing. The arguments are Git's progress phase and the percentage")
        default:
            break
        }
        switch (kind, progress?.line) {
        case (.fetch, let line?):
            return String(localized: "Fetching: \(line)", comment: "Toolbar progress of a fetch. The argument is Git's progress line")
        case (.pull, let line?):
            return String(localized: "Pulling: \(line)", comment: "Toolbar progress of a pull. The argument is Git's progress line")
        case (.push, let line?):
            return String(localized: "Pushing: \(line)", comment: "Shown under the commit message while pushing. The argument is Git's progress line")
        case (.fetch, nil):
            return String(localized: "Fetching…", comment: "Toolbar progress of a fetch before Git reports progress")
        case (.pull, nil):
            return String(localized: "Pulling…", comment: "Toolbar progress of a pull before Git reports progress")
        case (.push, nil):
            return String(localized: "Pushing…", comment: "Shown under the commit message while pushing")
        }
    }

    // MARK: - シート

    static var cancel: String {
        String(localized: "Cancel", comment: "Button that closes an alert without doing anything")
    }

    static var forcePushButton: String {
        String(localized: "Force Push", comment: "Destructive button of the sheet that confirms a force push")
    }

    /// 強制プッシュの確認の題
    static func forcePushConfirmationTitle(_ request: PushRequest) -> String {
        String(
            localized: "Force push “\(request.branch)” to “\(request.remote)/\(request.remoteBranch ?? request.branch)”?",
            comment: "Title of the sheet that confirms a force push. The arguments are the local branch and the remote branch"
        )
    }

    static var forcePushConfirmationText: String {
        String(
            localized: "Commits on the remote branch that aren’t in your branch will be lost. If someone pushed to the remote branch after you last fetched, the push is refused and nothing is replaced.",
            comment: "Explanation in the sheet that confirms a force push with lease"
        )
    }

    static var rejectedTitle: String {
        String(localized: "The push was rejected.", comment: "Title of the sheet shown when a push was rejected as non-fast-forward")
    }

    static var rejectedText: String {
        String(
            localized: "The remote branch has commits that aren’t in your branch. Pull, then push again. To replace the remote branch with yours, choose Force Push.",
            comment: "Explanation in the sheet shown when a push was rejected as non-fast-forward"
        )
    }

    static var ok: String {
        String(localized: "OK", comment: "Default button of an alert that only informs")
    }

    static var newBranchTitle: String {
        String(localized: "New Branch", comment: "Title of the sheet that creates a branch")
    }

    static var newBranchFieldLabel: String {
        String(localized: "Branch name", comment: "Placeholder and accessibility label of the field in the New Branch sheet")
    }

    /// 新しいブランチの説明（どこから作るか）
    static func newBranchHint(from state: RepositoryState) -> String {
        guard let name = state.branchDisplayName else {
            return String(localized: "The branch starts at the current commit, and you switch to it.", comment: "Explanation in the New Branch sheet")
        }
        return String(localized: "The branch starts at “\(name)”, and you switch to it.", comment: "Explanation in the New Branch sheet. The argument is the current branch or short commit hash")
    }

    static var create: String {
        String(localized: "Create", comment: "Default button of the New Branch sheet")
    }

    /// 新しいブランチの名前の問題
    static func problem(_ problem: BranchNameProblem, name: String) -> String {
        switch problem {
        case .empty:
            String(localized: "Enter a branch name.", comment: "Shown in the New Branch sheet when the name is empty")
        case .invalid:
            String(localized: "“\(name)” isn’t a valid branch name.", comment: "Shown in the New Branch sheet when Git doesn't accept the name. The argument is the name")
        case .exists:
            String(localized: "A branch named “\(name)” already exists.", comment: "Shown in the New Branch sheet when the branch exists. The argument is the name")
        }
    }

    static var chooseRemoteTitle: String {
        String(localized: "Choose a remote to push to.", comment: "Title of the sheet that asks which remote to push a branch without upstream to")
    }

    static var chooseRemoteText: String {
        String(
            localized: "The branch has no upstream. It’ll be pushed to a branch with the same name on the remote you choose, and that branch becomes its upstream.",
            comment: "Explanation in the sheet that asks which remote to push to"
        )
    }

    static var chooseRemoteLabel: String {
        String(localized: "Remote", comment: "Accessibility label of the remote pop-up in the sheet that asks which remote to push to")
    }

    /// リモートを選ぶシートの既定のボタン（「プッシュ」）
    static var chooseRemoteButton: String {
        push
    }

    /// pull が競合で止まったときの知らせ
    static func pullStopped(_ operation: InProgressOperation) -> (message: String, informativeText: String) {
        let message = String(localized: "The pull stopped because of conflicts.", comment: "Title of the alert shown when a pull stopped with conflicts")
        let text = switch operation {
        case .rebase:
            String(
                localized: "Git is rebasing your branch. Resolve the conflicts in the Changes navigator and stage the files, then click Continue in the banner at the top of the window.",
                comment: "Explanation when a pull stopped in a rebase with conflicts"
            )
        default:
            String(
                localized: "Git is merging the upstream branch. Resolve the conflicts in the Changes navigator, stage the files, and commit to finish the merge.",
                comment: "Explanation when a pull stopped in a merge with conflicts"
            )
        }
        return (message, text)
    }
}

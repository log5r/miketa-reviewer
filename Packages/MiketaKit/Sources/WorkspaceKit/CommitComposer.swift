import Foundation
import GitKit
import Observation

/// コミットのメッセージの組み立てと分け方（T47。設計 2.3 の「コミットの入力欄」。仕様 GIT-04）
public enum CommitMessage {
    /// 件名と本文から、git に渡すメッセージを作る。
    ///
    /// 件名は前後の空白と改行を、本文は前の空行と末尾の空白を除き、空行で区切ってつなぐ。末尾に改行を 1 つ付ける。
    /// 本文が空なら件名と改行だけにする
    public static func compose(subject: String, body: String) -> String {
        let subject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmingLeadingBlankLines(trimmingTrailingWhitespace(body))
        return body.isEmpty ? subject + "\n" : subject + "\n\n" + body + "\n"
    }

    /// メッセージを件名（最初の行）と本文（その後の空行を除いた残り）に分ける。末尾の空白は除く
    public static func split(_ message: String) -> (subject: String, body: String) {
        let text = trimmingLeadingBlankLines(trimmingTrailingWhitespace(message))
        guard let newline = text.firstIndex(where: \.isNewline) else {
            return (text.trimmingCharacters(in: .whitespaces), "")
        }
        let subject = text[..<newline].trimmingCharacters(in: .whitespaces)
        let body = trimmingLeadingBlankLines(String(text[text.index(after: newline)...]))
        return (subject, body)
    }

    private static func trimmingTrailingWhitespace(_ text: String) -> String {
        guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return "" }
        return String(text[...last])
    }

    /// 前の空行（空白だけの行を含む）を除く。最初の空でない行の行頭の空白は残す（字下げした本文のため）
    private static func trimmingLeadingBlankLines(_ text: String) -> String {
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isNewline {
                start = text.index(after: index)
            } else if !character.isWhitespace {
                break
            }
            index = text.index(after: index)
        }
        return index == text.endIndex ? "" : String(text[start...])
    }
}

/// コミットできない理由（設計 2.3 の「コミットの入力欄」）
public enum CommitBlocker: Sendable, Hashable {
    /// 信頼済みで読み込み済みでない、またはコミットかプッシュの最中
    case unavailable
    /// 件名が空（空白だけを含む）
    case emptySubject
    /// ステージしたものがない（amend とマージの続行を除く）
    case nothingStaged
    /// 競合が残っている
    case unresolvedConflicts
}

/// コミットしてプッシュのプッシュ先（設計 2.3。計画 2 の K11。仕様 GIT-06）
public enum PushDestination: Sendable, Hashable {
    /// 上流、または K11 の既定のリモート
    case request(PushRequest)
    /// 上流がなく、既定のリモートを決められない。利用者に選ばせる
    case chooseRemote([String])
    /// リモートがない
    case noRemote
    /// ブランチにいない
    case detachedHead

    /// ブランチの状態とリモートの名前からプッシュ先を決める。
    ///
    /// 上流があれば、上流の名前（`origin/main`）をリモートの名前と照らし、最も長く一致するリモートとその後のブランチ名に分ける
    /// （リモートの名前に `/` を含みうるため）。上流がない、または上流のリモートが一覧にないときは、
    /// リモートが 1 つならそれ、`origin` があれば `origin` に、上流を設定して同じ名前のブランチへプッシュする
    public static func resolve(branch: BranchStatus, remotes: [String]) -> PushDestination {
        guard case .branch(let name) = branch.head else { return .detachedHead }
        guard !remotes.isEmpty else { return .noRemote }
        if let upstream = branch.upstream,
           let remote = remotes.filter({ upstream.hasPrefix($0 + "/") && upstream.count > $0.count + 1 }).max(by: { $0.count < $1.count }) {
            let remoteBranch = String(upstream.dropFirst(remote.count + 1))
            return .request(PushRequest(remote: remote, branch: name, remoteBranch: remoteBranch == name ? nil : remoteBranch))
        }
        if let remote = GitRemotes.defaultPushRemote(among: remotes) {
            return .request(PushRequest(remote: remote, branch: name, setsUpstream: true))
        }
        return .chooseRemote(remotes)
    }
}

/// コミットの結果
public enum CommitOutcome: Sendable, Hashable {
    /// コミットした（プッシュしない）
    case committed(ObjectID)
    /// コミットしてプッシュした
    case pushed(ObjectID)
    /// コミットしたが、プッシュはキャンセルした
    case pushCancelled(ObjectID)
    /// リモートを選ぶところでキャンセルした。何もしていない
    case cancelled
}

/// コミットしてプッシュの失敗
public enum CommitError: Error, Sendable {
    /// プッシュ先を決められない（リモートがない、detached HEAD）。コミットしていない
    case cannotPush(PushDestination)
    /// コミットはできたが、プッシュに失敗した
    case pushFailed(commit: ObjectID, underlying: any Error)
}

/// 「変更」ナビゲータのコミットの入力欄のモデル（T47。設計 2.3 の「コミットの入力欄」。仕様 GIT-04、GIT-06、計画 2 の K11、K12）。
///
/// 書きかけのメッセージと選択肢を持ち、コミットの可否を決め、コミット（としてプッシュ）を行う。
/// ナビゲータが持ち、ウィンドウを閉じるまでメモリに持つだけで保存しない
@MainActor
@Observable
public final class CommitComposer {
    /// 実行中の操作
    public enum Activity: Sendable, Equatable {
        case idle
        case committing
        /// プッシュの最中。最後に届いた進捗
        case pushing(RemoteProgress?)
    }

    public var subject = ""
    public var body = ""
    public var signOff = false
    /// HEAD のコミットを置き換える
    public private(set) var amend = false
    public private(set) var activity: Activity = .idle

    @ObservationIgnored private let repository: RepositoryModel
    /// プッシュ先の決定とプッシュ（T48。ツールバーと同じ流れ。計画 2 の 8.4 の H5）
    @ObservationIgnored public let remote: RemoteOperations
    /// amend で欄に入れたメッセージ。外したときに、欄がこのままなら空に戻す
    @ObservationIgnored private var amendPrefill: (subject: String, body: String)?
    /// このマージでマージのメッセージを入れた（K12。1 回のマージで 1 回だけ入れる）
    @ObservationIgnored private var didPrefillMerge = false

    /// - Parameter remote: プッシュに使うモデル。nil なら専用のものを作る（テスト用）。アプリはセッションの `remote` を渡す
    public init(repository: RepositoryModel, remote: RemoteOperations? = nil) {
        self.repository = repository
        self.remote = remote ?? RemoteOperations(repository: repository)
    }

    private var status: RepositoryStatus? {
        if case .loaded(let snapshot) = repository.state { snapshot.status } else { nil }
    }

    /// コミットできない理由。nil ならコミットできる。リモート操作（ツールバーの fetch など）の最中もコミットできない
    public var blocker: CommitBlocker? {
        guard activity == .idle, remote.activity == .idle, let status else { return .unavailable }
        if subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .emptySubject }
        if status.entries.contains(where: { if case .conflict = $0 { true } else { false } }) { return .unresolvedConflicts }
        let hasStaged = status.entries.contains { entry in
            if case .tracked(let change) = entry { change.staged != nil } else { false }
        }
        if !hasStaged, !amend, status.inProgressOperation != .merge { return .nothingStaged }
        return nil
    }

    /// amend を選べるか（読み込み済みで HEAD にコミットがあり、操作の最中でない）
    public var canAmend: Bool {
        activity == .idle && remote.activity == .idle && status?.branch.commit != nil
    }

    /// amend を切り替える。入れたときに欄が両方とも空なら、HEAD のメッセージを入れる。
    /// 外したときに、欄が入れたメッセージのままなら空に戻す
    public func setAmend(_ amend: Bool) async throws {
        guard amend != self.amend else { return }
        guard amend else {
            self.amend = false
            if let prefill = amendPrefill, prefill.subject == subject, prefill.body == body {
                subject = ""
                body = ""
            }
            amendPrefill = nil
            return
        }
        guard canAmend else { throw RepositoryError.notAvailable }
        self.amend = true
        guard isEmpty else { return }
        guard let message = try await repository.headCommitMessage() else { return }
        // 読んでいる間に書き始めたか、外したなら入れない
        guard self.amend, isEmpty else { return }
        let parts = CommitMessage.split(message)
        subject = parts.subject
        body = parts.body
        amendPrefill = parts
    }

    /// リポジトリの状態が変わったときに呼ぶ。マージが進行中になり、欄が両方とも空なら、マージのメッセージを入れる（K12）
    public func repositoryDidChange() async {
        guard let status else { return }
        guard status.inProgressOperation == .merge else {
            didPrefillMerge = false
            return
        }
        guard !didPrefillMerge, isEmpty else { return }
        didPrefillMerge = true
        guard let message = try? await repository.mergeMessage(), isEmpty else { return }
        let parts = CommitMessage.split(message)
        subject = parts.subject
        body = parts.body
    }

    private var isEmpty: Bool {
        subject.isEmpty && body.isEmpty
    }

    /// コミットする。`push` なら、先にプッシュ先を決め、コミットが成功したときだけプッシュする（T48 から `RemoteOperations` を通す）。
    ///
    /// 成功したら欄を空にし、amend を外す。コミットに失敗したら欄を残す。
    /// 呼んだ Task をキャンセルするか、`remote.cancel()`（ツールバーの中止）でプッシュを止めると `.pushCancelled` を返す。
    /// 拒否の知らせで強制プッシュを選ばなかったときも `.pushCancelled` を返す（知らせは済んでいる）
    /// - Parameter prompts: プッシュ先のリモートを選ばせる、強制プッシュを確かめる、拒否を知らせる
    /// - Throws: コミットできない（`blocker` が nil でない）ときは `RepositoryError.notAvailable`。
    ///   プッシュ先を決められなければ `CommitError.cannotPush`、プッシュの失敗は `CommitError.pushFailed`
    public func commit(push: Bool, prompts: RemotePrompts = RemotePrompts()) async throws -> CommitOutcome {
        guard blocker == nil, status != nil else { throw RepositoryError.notAvailable }
        activity = .committing
        defer { activity = .idle }

        var pushRequest: PushRequest?
        if push {
            do {
                guard let request = try await remote.pushRequest(prompts: prompts) else { return .cancelled }
                pushRequest = request
            } catch RemoteOperationError.cannotPush(let destination) {
                throw CommitError.cannotPush(destination)
            }
        }

        let request = CommitRequest(message: CommitMessage.compose(subject: subject, body: body), amend: amend, signOff: signOff)
        let commit = try await repository.commit(request)
        subject = ""
        body = ""
        amend = false
        amendPrefill = nil

        guard let pushRequest else { return .committed(commit) }
        activity = .pushing(nil)
        do {
            let outcome = try await remote.push(pushRequest, prompts: prompts) { [weak self] progress in
                self?.activity = .pushing(progress)
            }
            return outcome == .cancelled || Task.isCancelled ? .pushCancelled(commit) : .pushed(commit)
        } catch {
            if Task.isCancelled || error is CancellationError { return .pushCancelled(commit) }
            throw CommitError.pushFailed(commit: commit, underlying: error)
        }
    }

    /// `commit(push:prompts:)` のうち、リモートを選ばせることだけを渡す形
    public func commit(push: Bool, chooseRemote: @escaping @MainActor @Sendable ([String]) async -> String?) async throws -> CommitOutcome {
        try await commit(push: push, prompts: RemotePrompts(chooseRemote: chooseRemote))
    }
}

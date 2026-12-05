import Foundation

// 外部変更の反映と自動保存（T13。設計 2.5。仕様 ED-04、ED-08、FT-04、NFR-05）

/// 開いている文書とディスクの関係
public enum DiskStatus: Sendable, Hashable {
    /// ディスク上にあり、衝突していない
    case present
    /// 未保存の変更がある間に、ディスクの内容が変わった（ED-04 の衝突）。保存はディスクを上書きしない
    case conflict
    /// ディスク上にない（削除、外部での移動・名前変更）。タブは閉じない（ED-04）
    case missing
}

/// 「ディスクの内容を読み込む」の結果
public enum DiskReloadResult: Sendable, Equatable {
    /// 読み込んだ（アンドゥで戻せる）
    case reloaded
    /// ファイルがなかった。文書はディスク上にない状態になる
    case missing
    /// テキストとして読めなかった（バイナリ、対応しないエンコーディング）。何も変えない
    case notText
    /// 読めなかった（権限など）。何も変えない
    case failed(WorkspaceError)
    /// テキストの文書でないか、待つ間にタブが閉じられた
    case cancelled
}

/// 自動保存の方針（ED-08、仕様 7.11）。設定の値はアプリが渡す（設計 7.1）
public struct AutosavePolicy: Sendable, Hashable {
    /// 非アクティブになったときに保存する
    public var savesWhenInactive: Bool
    /// エージェントへ送る前に保存する（計画 3 の M7。既定でオン）。切ったときの確認は `TurnCoordinator` が行う
    public var savesBeforeAgentMessage: Bool

    public init(savesWhenInactive: Bool, savesBeforeAgentMessage: Bool = true) {
        self.savesWhenInactive = savesWhenInactive
        self.savesBeforeAgentMessage = savesBeforeAgentMessage
    }

    /// 既定（仕様 7.11 の決定: 非アクティブになったときに保存する。エージェントへ送る前にも保存する）
    public static let `default` = AutosavePolicy(savesWhenInactive: true, savesBeforeAgentMessage: true)

    /// `trigger` で保存するか
    public func saves(on trigger: AutosaveTrigger) -> Bool {
        switch trigger {
        case .inactive: savesWhenInactive
        case .beforeAgentMessage: savesBeforeAgentMessage
        }
    }
}

/// 自動保存の契機
public enum AutosaveTrigger: Sendable, Hashable {
    /// アプリが非アクティブになった、ワークスペースのウィンドウがメインウィンドウでなくなった（計画 8 章 B10）
    case inactive
    /// エージェントへメッセージを送る直前（ED-08。設計 6.4）。衝突とディスク上にない文書も対象にする
    case beforeAgentMessage
}

/// 自動保存の失敗（表せない文字、書けなかった）。`serial` は失敗のたびに増え、同じ理由で続けて失敗しても UI が出し直せる
public struct AutosaveFailure: Sendable, Equatable {
    public let result: DocumentSaveResult
    public let serial: UInt64
}

/// 今の本文からディスクの本文への差。先頭と末尾の共通部分を除いた 1 つの範囲の置き換え（UTF-16）
struct TextReplacement: Sendable, Equatable {
    /// 今の本文での範囲
    var range: Range<Int>
    /// 置き換える文字列
    var string: String

    /// `old` を `new` にする置き換え。同じなら nil。範囲の端でサロゲートの対を分けない
    static func between(_ old: String, _ new: String) -> TextReplacement? {
        let oldUnits = Array(old.utf16)
        let newUnits = Array(new.utf16)
        let limit = min(oldUnits.count, newUnits.count)
        var prefix = 0
        while prefix < limit, oldUnits[prefix] == newUnits[prefix] {
            prefix += 1
        }
        if prefix == oldUnits.count, prefix == newUnits.count { return nil }
        if prefix > 0, UTF16.isLeadSurrogate(oldUnits[prefix - 1]) {
            prefix -= 1
        }
        var suffix = 0
        while suffix < limit - prefix, oldUnits[oldUnits.count - 1 - suffix] == newUnits[newUnits.count - 1 - suffix] {
            suffix += 1
        }
        if suffix > 0, UTF16.isTrailSurrogate(oldUnits[oldUnits.count - suffix]) {
            suffix -= 1
        }
        let replacement = String(decoding: newUnits[prefix..<(newUnits.count - suffix)], as: UTF16.self)
        return TextReplacement(range: prefix..<(oldUnits.count - suffix), string: replacement)
    }
}

// MARK: - 変化の受け取りと照合

extension OpenDocuments: WorkspaceChangeReceiving {
    /// 作業ツリーの変化のうち、開いている文書のパスにかかるものについて、ディスクとの照合を予約する（設計 2.5）。
    /// ディスクとの比較のタブ（T51）は計算し直す。`.repository` は受けない
    public func workspaceDidChange(_ change: WorkspaceChange) {
        guard case .workTree(let changes) = change else { return }
        for document in documents where changes.scope(affecting: document.path) != nil {
            switch document.kind {
            case .file: requestDiskCheck(document)
            case .diskComparison: refreshDiskComparison(at: document.path)
            case .proposal: refreshProposal(document)
            case .diff, .turnChange: break
            }
        }
    }

    /// 文書のディスクとの照合を予約する。まだ読んでいない文書は照合しない（選ばれたときに読む）。読み込み中の文書は
    /// 読み終えてから照合する。照合は文書ごとに同時に 1 つで、途中に求められたら、終わった後にもう 1 回だけ照合する。
    /// 名前変更・移動でパスを付け替えたとき（T14）も呼ぶ
    func requestDiskCheck(_ document: OpenDocument) {
        guard !document.isClosed, documents.contains(where: { $0 === document }) else { return }
        switch document.content {
        case .notLoaded:
            return
        case .loading:
            document.needsDiskCheckAfterLoad = true
            return
        case .text, .binary, .undecodable, .failed:
            break
        }
        let key = ObjectIdentifier(document)
        guard diskCheckTasks[key] == nil else {
            diskRecheckRequests.insert(key)
            return
        }
        diskCheckTasks[key] = Task { [weak self, weak document] in
            while let self, let document, !Task.isCancelled {
                self.diskRecheckRequests.remove(key)
                await self.checkDisk(document)
                guard self.diskRecheckRequests.contains(key) else { break }
            }
            // 止められた Task は、止めた側が外している（同じ文書の新しい Task を外さない）
            if !Task.isCancelled {
                self?.diskCheckTasks[key] = nil
            }
        }
    }

    /// 照合をすべて止める（セッションの終了）
    func cancelDiskChecks() {
        for task in diskCheckTasks.values {
            task.cancel()
        }
        diskCheckTasks.removeAll()
        diskRecheckRequests.removeAll()
    }

    /// 照合が落ち着くまで待つ（テスト用）
    public func waitForPendingDiskChecks() async {
        while let task = diskCheckTasks.values.first {
            await task.value
        }
    }

    /// 文書をディスクと照合し、結果を状態に写す（設計 2.5 の「照合の手順」）
    private func checkDisk(_ document: OpenDocument) async {
        while !document.isClosed, !Task.isCancelled {
            // 保存の途中に届いた変化は、保存が記録した書き込んだ直後の指紋で照合する
            await waitForPendingSaves(of: document)
            guard !document.isClosed, !Task.isCancelled else { return }
            let path = document.path
            let token = ContentToken(document.content)
            let text = document.textDocument
            let probe = await Self.probe(path, expectedStamp: text?.diskFingerprint.stamp, content: content, maximumFileSize: maximumFileSize)
            guard !document.isClosed, !Task.isCancelled else { return }
            // 待つ間に保存が始まった、パスが変わった、中身が替わったら、やり直す
            guard !document.isSaving, document.path == path, ContentToken(document.content) == token else { continue }
            if await apply(probe, to: document, text: text, path: path, token: token) {
                return
            }
        }
    }

    /// 照合の結果を写す。やり直すなら false
    private func apply(_ probe: DiskProbe, to document: OpenDocument, text: TextDocument?, path: WorkspacePath, token: ContentToken) async -> Bool {
        switch probe {
        case .cancelled:
            return true
        case .failed(let error):
            Self.logger.error("Could not check a document on disk: \(String(describing: error), privacy: .private)")
            return true
        case .missing:
            setDiskStatus(.missing, of: document)
            return true
        case .unchanged:
            setDiskStatus(.present, of: document)
            return true
        case .read(let contents, let fingerprint):
            guard let text else {
                return await reloadNonText(document, contents: contents, fingerprint: fingerprint, path: path, token: token)
            }
            switch text.diskFingerprint.compare(with: fingerprint) {
            case .identical:
                setDiskStatus(.present, of: document)
                return true
            case .metadataOnly:
                // 内容が同じなら何もしない。次の保存の前提がディスクと合うように、指紋だけをディスクのものにする
                text.diskFingerprint = fingerprint
                setDiskStatus(.present, of: document)
                return true
            case .contentChanged:
                guard !text.hasUnsavedChanges, document.diskStatus != .conflict else {
                    setDiskStatus(.conflict, of: document)
                    return true
                }
                let step = await reload(document, text: text, contents: contents, fingerprint: fingerprint, path: path, userInitiated: false)
                return step != .retry
            }
        }
    }

    /// 読み直しの 1 回の結果
    private enum ReloadStep {
        /// 終えた（読み直した、または読み直さないことにした）
        case done
        /// 待つ間に状態が変わった。照合からやり直す
        case retry
        /// テキストとして読めなかった（利用者の読み込みでは何も変えない）
        case notText
    }

    /// テキストの文書をディスクの内容に読み直す（アンドゥできる編集として。設計 2.5）。差の計算と復号はメインアクターの外で行う。
    /// 自動の読み直し（`userInitiated` が偽）では、待つ間に未保存になった・衝突になったらやり直し、テキストでなくなったら
    /// 中身をバイナリなどに替える
    private func reload(
        _ document: OpenDocument,
        text: TextDocument,
        contents: FileContents,
        fingerprint: DiskFingerprint,
        path: WorkspacePath,
        userInitiated: Bool
    ) async -> ReloadStep {
        let revision = text.contentRevision
        guard let prepared = await Self.prepareReload(contents, current: text.buffer.string) else { return .done }
        guard !document.isClosed, !Task.isCancelled || userInitiated else { return .done }
        // 待つ間に保存が始まった、パスが変わった、本文が変わった（未保存になった）ら、やり直す
        guard !document.isSaving, document.path == path, document.textDocument === text, text.contentRevision == revision,
              userInitiated || (!text.hasUnsavedChanges && document.diskStatus != .conflict)
        else { return .retry }
        switch prepared.decoded {
        case .text(let decoded):
            text.replaceWithDiskContents(prepared.replacement, decoded: decoded, diskFingerprint: fingerprint) { [weak self, weak document] in
                // 利用者のアンドゥ・リドゥは編集なので、プレビューを固定にする（ED-10）
                guard let self, let document, !document.isClosed else { return }
                self.documentWasEdited(document)
            }
        case .binary, .undecodable:
            guard !userInitiated else { return .notText }
            apply(.decoded(prepared.decoded, fingerprint), to: document)
        }
        setDiskStatus(.present, of: document)
        // 本文が変わったので、ディスクとの比較のタブ（T51）を計算し直す
        refreshDiskComparison(at: path)
        return .done
    }

    /// テキストでない文書（バイナリ、読めないテキスト、開けなかった）を読み直す。中身は `.loading` にせずに替える
    private func reloadNonText(
        _ document: OpenDocument,
        contents: FileContents,
        fingerprint: DiskFingerprint,
        path: WorkspacePath,
        token: ContentToken
    ) async -> Bool {
        guard let prepared = await Self.prepareReload(contents, current: nil) else { return true }
        guard !document.isClosed, !Task.isCancelled else { return true }
        guard !document.isSaving, document.path == path, ContentToken(document.content) == token else { return false }
        apply(.decoded(prepared.decoded, fingerprint), to: document)
        setDiskStatus(.present, of: document)
        refreshDiskComparison(at: path)
        return true
    }

    private func setDiskStatus(_ status: DiskStatus, of document: OpenDocument) {
        if document.diskStatus != status {
            document.diskStatus = status
        }
    }

    // MARK: - バナーの操作（ED-04）

    /// 「自分の変更を保持」。ディスクの今の内容を指紋にし（次の保存でディスクを上書きする）、衝突を解く。
    /// 本文はディスクと違うので、保存するまで未保存にする。ファイルがなければディスク上にない状態にする
    public func keepLocalChanges(_ document: OpenDocument) async {
        while true {
            await waitForPendingSaves(of: document)
            guard !document.isClosed, let text = document.textDocument else { return }
            let path = document.path
            let probe = await Self.probe(path, expectedStamp: nil, content: content, maximumFileSize: maximumFileSize)
            guard !document.isClosed, document.textDocument === text else { return }
            guard !document.isSaving, document.path == path else { continue }
            switch probe {
            case .read(_, let fingerprint):
                text.diskFingerprint = fingerprint
                text.discardSavedPoint()
                setDiskStatus(.present, of: document)
            case .missing:
                setDiskStatus(.missing, of: document)
            case .failed(let error):
                Self.logger.error("Could not read a document to keep local changes: \(String(describing: error), privacy: .private)")
            case .unchanged, .cancelled:
                break
            }
            return
        }
    }

    /// 「ディスクの内容を読み込む」。未保存の変更があっても、ディスクの内容に置き換える。置き換えはアンドゥできる編集で、
    /// ⌘Z で自分の変更に戻り、未保存になる（ED-04、計画 8 章 B8）
    public func reloadFromDisk(_ document: OpenDocument) async -> DiskReloadResult {
        while true {
            await waitForPendingSaves(of: document)
            guard !document.isClosed, let text = document.textDocument else { return .cancelled }
            let path = document.path
            let probe = await Self.probe(path, expectedStamp: nil, content: content, maximumFileSize: maximumFileSize)
            guard !document.isClosed, document.textDocument === text else { return .cancelled }
            guard !document.isSaving, document.path == path else { continue }
            switch probe {
            case .cancelled, .unchanged:
                return .cancelled
            case .failed(let error):
                return .failed(error)
            case .missing:
                setDiskStatus(.missing, of: document)
                return .missing
            case .read(let contents, let fingerprint):
                switch await reload(document, text: text, contents: contents, fingerprint: fingerprint, path: path, userInitiated: true) {
                case .retry:
                    continue
                case .notText:
                    return .notText
                case .done:
                    guard !document.isClosed, document.textDocument === text else { return .cancelled }
                    return .reloaded
                }
            }
        }
    }

    // MARK: - 自動保存（ED-08）

    /// 自動保存の入口（設計 2.5）。方針が `trigger` で保存しないなら何もしない。保存するなら、未保存の文書を確かめずに
    /// （表せない文字があれば書かずに）保存する。非アクティブになったときは、衝突の文書とディスク上にない文書を
    /// 対象にしない。エージェントへ送る前は対象にし、結果を呼び出し側（`TurnCoordinator`）が見て送るかを決める。
    /// 表せない文字と書けなかったときは、その文書の `autosaveFailure` に入れる（文書は未保存のまま）
    public func autosave(on trigger: AutosaveTrigger, policy: AutosavePolicy) async -> [DocumentSaveOutcome] {
        guard policy.saves(on: trigger) else { return [] }
        let outcomes = await saveAll(unrepresentableCharacters: .doNotSave, skippingDiskIssues: trigger == .inactive)
        for outcome in outcomes {
            switch outcome.result {
            case .unrepresentableCharacters, .failed:
                autosaveFailureSerial &+= 1
                outcome.document.autosaveFailure = AutosaveFailure(result: outcome.result, serial: autosaveFailureSerial)
            case .saved, .cancelled, .conflict, .missing:
                break
            }
        }
        return outcomes
    }

    // MARK: - メインアクターの外の処理

    /// ディスクの照合の結果
    enum DiskProbe: Sendable {
        /// ファイルがない（通常のファイルでなくなったときを含む）
        case missing
        /// スタンプが記録と同じ（読んでいない）
        case unchanged
        /// 読んだ内容とその指紋
        case read(FileContents, DiskFingerprint)
        case failed(WorkspaceError)
        case cancelled
    }

    /// スタンプを確かめ、`expectedStamp` と違えば読んで指紋を作る。`expectedStamp` が nil なら必ず読む
    @concurrent
    nonisolated static func probe(
        _ path: WorkspacePath,
        expectedStamp: FileStamp?,
        content: any FileContentAccessing,
        maximumFileSize: Int64
    ) async -> DiskProbe {
        do {
            guard let stamp = try await content.stamp(at: path) else { return .missing }
            if let expectedStamp, expectedStamp == stamp { return .unchanged }
            let contents = try await content.readFile(at: path, maxSize: maximumFileSize)
            try Task.checkCancellation()
            return .read(contents, DiskFingerprint(contents: contents.data, stamp: contents.stamp))
        } catch is CancellationError {
            return .cancelled
        } catch WorkspaceError.itemNotFound, WorkspaceError.notARegularFile {
            return .missing
        } catch let error as WorkspaceError {
            return .failed(error)
        } catch {
            return .failed(.fileSystemFailed(path, errno: EIO))
        }
    }

    /// 読み直しの準備（復号と、今の本文との差）
    struct PreparedReload: Sendable {
        var decoded: DecodedFile
        var replacement: TextReplacement?
    }

    /// 復号し、テキストなら今の本文 `current` との差を求める。キャンセルされたら nil
    @concurrent
    nonisolated static func prepareReload(_ contents: FileContents, current: String?) async -> PreparedReload? {
        do {
            let decoded = try await TextFileDecoder.decode(contents.data)
            var replacement: TextReplacement?
            if case .text(let text) = decoded, let current {
                replacement = TextReplacement.between(current, text.text)
            }
            try Task.checkCancellation()
            return PreparedReload(decoded: decoded, replacement: replacement)
        } catch {
            return nil
        }
    }
}

/// 文書の中身の同一性（照合を待つ間に中身が替わったかを見る）
private enum ContentToken: Equatable {
    case text(ObjectIdentifier)
    case binary
    case undecodable
    case failed
    case other

    @MainActor
    init(_ content: OpenDocumentContent) {
        switch content {
        case .text(let document): self = .text(ObjectIdentifier(document))
        case .binary: self = .binary
        case .undecodable: self = .undecodable
        case .failed: self = .failed
        case .notLoaded, .loading: self = .other
        }
    }
}

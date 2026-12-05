import AgentKit
import DiffCore
import Foundation

// 編集の提案のタブ（T68。設計 2.5 の「編集の提案のタブ」。仕様 AG-07、計画 3 の M10、N8）

/// 権限要求の編集の提案。CLI が書くファイルと、提案の中身
public struct EditProposal: Sendable, Hashable {
    public var requestID: PermissionRequestID
    /// CLI が書くファイル
    public var path: WorkspacePath
    public var edit: FileEdit

    public init(requestID: PermissionRequestID, path: WorkspacePath, edit: FileEdit) {
        self.requestID = requestID
        self.path = path
        self.edit = edit
    }

    /// 権限要求の編集の提案。提案がないか、ワークスペースの外を指すなら nil
    public init?(_ request: PermissionRequest, resolver: FileLocationResolver) {
        guard let edit = request.proposedEdit, let path = resolver.workspacePath(for: edit.path) else { return nil }
        self.init(requestID: request.id, path: path, edit: edit)
    }

    /// 利用者が直せる文字列（Write は全文、Edit は置換の後の文字列。M10）
    public var revisableText: String {
        switch edit {
        case .write(_, let content): content
        case .replace(_, _, let newString, _): newString
        }
    }

    /// 直せる文字列を `text` にした提案。元と同じなら nil（直していない）
    public func revised(_ text: String) -> FileEdit? {
        guard !text.utf8.elementsEqual(revisableText.utf8) else { return nil }
        switch edit {
        case .write(let path, _):
            return .write(path: path, content: text)
        case .replace(let path, let oldString, _, let replaceAll):
            return .replace(path: path, oldString: oldString, newString: text, replaceAll: replaceAll)
        }
    }
}

/// 権限要求の行に出す提案の要約（追加と削除の行数）
public struct EditProposalSummary: Sendable, Hashable {
    public var addedLines: Int
    public var removedLines: Int

    public init(addedLines: Int, removedLines: Int) {
        self.addedLines = addedLines
        self.removedLines = removedLines
    }

    /// 差分の中身から数える。テキストの差分か「変更なし」でなければ nil
    public init?(_ content: DiffTabContent) {
        switch content.body {
        case .text(let diff):
            self.init(
                addedLines: diff.diff.lines.changes.reduce(0) { $0 + $1.new.count },
                removedLines: diff.diff.lines.changes.reduce(0) { $0 + $1.old.count }
            )
        case .identical:
            self.init(addedLines: 0, removedLines: 0)
        case .binary, .tooLarge, .submodule:
            return nil
        }
    }
}

/// ディスクの内容（旧側）と、それに提案を当てた内容（新側）から、差分のタブの中身を作る。git は使わない
public enum EditProposalComputer {
    /// 比べる 2 つの本文
    public struct Texts: Sendable, Hashable {
        public var old: String
        public var new: String
        /// ファイル全体でなく、置換の前後の文字列同士を比べる（置換の前の文字列が見つからないか一意でない）
        public var isFragment: Bool

        public init(old: String, new: String, isFragment: Bool) {
            self.old = old
            self.new = new
            self.isFragment = isFragment
        }
    }

    /// 提案の前後の本文。Write は全文。Edit はディスクの本文に置換を当てる（全置換でなければ、置換の前の文字列が
    /// ちょうど 1 か所にあるときだけ）。当てられなければ置換の前後の文字列同士にする
    /// - Parameter disk: ディスクの本文。ファイルがないなら nil
    public static func texts(of edit: FileEdit, disk: String?) -> Texts {
        switch edit {
        case .write(_, let content):
            return Texts(old: disk ?? "", new: content, isFragment: false)
        case .replace(_, let oldString, let newString, let replaceAll):
            let fragment = Texts(old: oldString, new: newString, isFragment: true)
            guard let disk else {
                // 置換の前の文字列が空の Edit は、ファイルを作る
                return oldString.isEmpty ? Texts(old: "", new: newString, isFragment: false) : fragment
            }
            guard !oldString.isEmpty else {
                return disk.isEmpty ? Texts(old: "", new: newString, isFragment: false) : fragment
            }
            // Unicode の正規化で等しいものを同じとみなさず、文字の並びのまま探す（CLI と同じ）
            guard let first = disk.range(of: oldString, options: .literal) else { return fragment }
            if replaceAll {
                return Texts(old: disk, new: disk.replacingOccurrences(of: oldString, with: newString, options: .literal), isFragment: false)
            }
            if disk.range(of: oldString, options: .literal, range: first.upperBound..<disk.endIndex) != nil {
                return fragment
            }
            return Texts(old: disk, new: disk.replacingCharacters(in: first, with: newString), isFragment: false)
        }
    }

    public struct Input: Sendable {
        /// ディスクの内容。ないなら nil
        public var disk: Data?
        public var edit: FileEdit
        /// 閾値を超えても計算する（「差分を表示」）
        public var allowsLargeFile: Bool

        public init(disk: Data?, edit: FileEdit, allowsLargeFile: Bool = false) {
            self.disk = disk
            self.edit = edit
            self.allowsLargeFile = allowsLargeFile
        }
    }

    /// 比べる。メインアクターの外で動く
    /// - Throws: キャンセルされたら `CancellationError`
    @concurrent
    public static func compute(_ input: Input, options: LineDiffOptions = .init()) async throws -> DiffTabContent {
        var diskString: String?
        var diskFormat: TextFormat?
        if let disk = input.disk {
            if disk.isEmpty {
                diskString = ""
            } else {
                guard case .text(let decoded) = try await TextFileDecoder.decode(disk) else {
                    return DiffTabContent(body: .binary(oldSize: disk.count, newSize: nil))
                }
                diskString = decoded.text
                diskFormat = decoded.format
            }
        }
        try Task.checkCancellation()
        let texts = texts(of: input.edit, disk: diskString)
        let oldSize = texts.old.utf8.count
        let newSize = texts.new.utf8.count
        var notes: [DiffNote] = []
        if !input.allowsLargeFile, oldSize + newSize > DiffTabComputer.maximumByteCount {
            return DiffTabContent(body: .tooLarge(oldSize: oldSize, newSize: newSize))
        }
        // `String` の == は Unicode の正規化で等しいものを同じとみなすので、UTF-8 の並びで比べる
        if texts.old.utf8.elementsEqual(texts.new.utf8) {
            return DiffTabContent(body: .identical, notes: texts.isFragment ? [.proposalFragment] : [])
        }
        let oldText = DiffText(texts.old)
        let newText = DiffText(texts.new)
        if !input.allowsLargeFile, max(oldText.lineCount, newText.lineCount) > DiffTabComputer.maximumLineCount {
            return DiffTabContent(body: .tooLarge(oldSize: oldSize, newSize: newSize))
        }
        let format = texts.isFragment ? nil : diskFormat
        let old = try DiffTabComputer.side(text: oldText, string: texts.old, lineIndex: LineIndex(texts.old), format: format)
        let new = try DiffTabComputer.side(text: newText, string: texts.new, lineIndex: LineIndex(texts.new), format: format)
        if !texts.isFragment, let oldEnding = old.lineEnding, let newEnding = new.lineEnding, oldEnding != newEnding {
            notes.append(.lineEndingDiffers(old: oldEnding, new: newEnding))
        }
        let lines = try await LineDiffer.diff(from: old.text, to: new.text, options: options)
        if lines.approximation != nil {
            notes.append(.approximate)
        }
        if texts.isFragment {
            notes.append(.proposalFragment)
        }
        let diff = TextDiff(diff: FileDiff(old: old.text, new: new.text, lines: lines), oldLines: old.lines, newLines: new.lines)
        return DiffTabContent(body: .text(diff), notes: notes)
    }
}

extension OpenDocuments {
    /// 権限要求 `request` の提案のタブ
    public func proposalDocument(for request: PermissionRequestID) -> OpenDocument? {
        documents.first { $0.kind == .proposal && $0.proposal?.requestID == request }
    }

    /// 提案のタブを開いて選ぶ（権限要求の行の「差分を表示」）。開いていればそのタブを選ぶ。明示の操作なので固定で開く
    @discardableResult
    public func openProposal(_ proposal: EditProposal) -> OpenDocument {
        if let existing = proposalDocument(for: proposal.requestID) {
            if let diff = existing.diff, case .failed = diff.content {
                diff.content = .notLoaded
            }
            select(existing)
            return existing
        }
        let document = OpenDocument(proposal: proposal)
        insert(document, presentation: .pinned)
        select(document)
        return document
    }

    /// 応答を待っている権限要求（`pending`）にない提案のタブを閉じる（応えた、取り下げられた、セッションが終わった）
    public func closeProposals(keeping pending: Set<PermissionRequestID>) {
        let resolved = documents.filter { document in
            guard document.kind == .proposal, let proposal = document.proposal else { return false }
            return !pending.contains(proposal.requestID)
        }
        for document in resolved {
            close(document)
        }
    }

    /// 提案の差分の中身を、タブを開かずに計算する（権限要求の行の要約）
    public func editProposalContent(_ proposal: EditProposal) async throws -> DiffTabContent {
        let disk = try await Self.readDiskSide(proposal.path, from: content, maximumFileSize: maximumFileSize)
        return try await EditProposalComputer.compute(EditProposalComputer.Input(disk: disk, edit: proposal.edit))
    }

    /// 提案の差分を計算する（やり直す）。前の計算は止める。計算し直す間は前の内容のまま
    func loadProposal(_ document: OpenDocument) {
        guard document.kind == .proposal, let proposal = document.proposal, let diff = document.diff else { return }
        let key = ObjectIdentifier(document)
        diskComparisonTasks.removeValue(forKey: key)?.cancel()
        let generation = diff.beginLoading()
        let allowsLargeFile = diff.allowsLargeFile
        let content = content
        let maximumFileSize = maximumFileSize
        diskComparisonTasks[key] = Task { [weak self, weak document] in
            let result: Result<DiffTabContent, any Error>
            do {
                let disk = try await Self.readDiskSide(proposal.path, from: content, maximumFileSize: maximumFileSize)
                let input = EditProposalComputer.Input(disk: disk, edit: proposal.edit, allowsLargeFile: allowsLargeFile)
                result = .success(try await EditProposalComputer.compute(input))
            } catch is CancellationError {
                return
            } catch {
                result = .failure(error)
            }
            guard let self, let document, let diff = document.diff, diff.generation == generation,
                  !document.isClosed, !Task.isCancelled
            else { return }
            self.diskComparisonTasks[key] = nil
            switch result {
            case .success(let content):
                diff.deliver(.loaded(content), generation: generation)
            case .failure(let error):
                Self.logger.error("Could not compute the edit proposal: \(String(describing: error), privacy: .private)")
                diff.deliver(.failed(error), generation: generation)
            }
        }
    }

    /// 提案のタブを、選択中ならすぐに計算し直す。選ばれていなければ計算を止めるだけにする（選ばれたときに計算する）。
    /// 同じパスの作業ツリーの変化で呼ぶ
    func refreshProposal(_ document: OpenDocument) {
        if selected === document {
            loadProposal(document)
        } else {
            cancelDiskComparison(document)
        }
    }
}

import DiffCore
import Foundation

// ディスクとの比較のタブ（T51。設計 2.5 の「ディスクとの比較のタブ」。仕様 ED-04 の「比較する」、DF-19 の未保存のバッファ対ディスク）

/// ディスクとの比較を計算できなかった理由
public enum DiskComparisonError: Error, Sendable, Hashable {
    /// 同じパスのエディタのタブにテキストの文書がない（閉じた、読み込み中、テキストでなくなった）
    case editorUnavailable
}

/// ディスクの内容（旧側）とエディタのバッファ（新側）から、差分のタブの中身を作る。git は使わない。
///
/// ディスク側を復号し、両側を UTF-8 の文字列として比べる。保存で起きる符号化の違いは差分に出さず、
/// エンコーディングと BOM の違い（ディスクの形式とエディタの保存の形式）と、改行コードの違いを注記に出す
public enum DiskComparisonComputer {
    public struct Input: Sendable {
        /// ディスクの内容。ない（削除された）なら nil
        public var disk: Data?
        /// エディタのバッファの本文
        public var buffer: String
        /// エディタの保存に使う形式（`TextDocument.format`）
        public var bufferFormat: TextFormat
        /// 閾値を超えても計算する（「差分を表示」）
        public var allowsLargeFile: Bool

        public init(disk: Data?, buffer: String, bufferFormat: TextFormat, allowsLargeFile: Bool = false) {
            self.disk = disk
            self.buffer = buffer
            self.bufferFormat = bufferFormat
            self.allowsLargeFile = allowsLargeFile
        }
    }

    /// 比べる。メインアクターの外で動く
    /// - Throws: キャンセルされたら `CancellationError`
    @concurrent
    public static func compute(_ input: Input, options: LineDiffOptions = .init()) async throws -> DiffTabContent {
        let diskSize = input.disk?.count
        let bufferSize = input.buffer.utf8.count
        if !input.allowsLargeFile, (diskSize ?? 0) + bufferSize > DiffTabComputer.maximumByteCount {
            return DiffTabContent(body: .tooLarge(oldSize: diskSize, newSize: bufferSize))
        }
        // ディスク側を復号する。ないか空なら空のテキスト
        var diskString = ""
        var diskFormat: TextFormat?
        var diskLineIndex = LineIndex()
        if let disk = input.disk, !disk.isEmpty {
            guard case .text(let decoded) = try await TextFileDecoder.decode(disk) else {
                return DiffTabContent(body: .binary(oldSize: diskSize, newSize: bufferSize))
            }
            diskString = decoded.text
            diskFormat = decoded.format
            diskLineIndex = decoded.lineIndex
        }
        try Task.checkCancellation()
        var notes: [DiffNote] = []
        if let diskFormat, diskFormat != input.bufferFormat {
            notes.append(.encodingDiffers(old: diskFormat, new: input.bufferFormat))
        }
        // `String` の == は Unicode の正規化で等しいものを同じとみなすので、保存の内容（UTF-8 の並び）で比べる
        if diskString.utf8.elementsEqual(input.buffer.utf8) {
            return DiffTabContent(body: .identical, notes: notes)
        }
        let oldText = DiffText(diskString)
        let newText = DiffText(input.buffer)
        if !input.allowsLargeFile, max(oldText.lineCount, newText.lineCount) > DiffTabComputer.maximumLineCount {
            return DiffTabContent(body: .tooLarge(oldSize: diskSize, newSize: bufferSize), notes: notes)
        }
        let old = try DiffTabComputer.side(text: oldText, string: diskString, lineIndex: diskLineIndex, format: diskFormat)
        let new = try DiffTabComputer.side(text: newText, string: input.buffer, lineIndex: LineIndex(input.buffer), format: input.bufferFormat)
        if let oldEnding = old.lineEnding, let newEnding = new.lineEnding, oldEnding != newEnding {
            notes.append(.lineEndingDiffers(old: oldEnding, new: newEnding))
        }
        let lines = try await LineDiffer.diff(from: old.text, to: new.text, options: options)
        if lines.approximation != nil {
            notes.append(.approximate)
        }
        let diff = TextDiff(diff: FileDiff(old: old.text, new: new.text, lines: lines), oldLines: old.lines, newLines: new.lines)
        return DiffTabContent(body: .text(diff), notes: notes)
    }
}

extension OpenDocuments {
    /// `path` のディスクとの比較のタブ
    public func diskComparisonDocument(at path: WorkspacePath) -> OpenDocument? {
        documents.first { $0.kind == .diskComparison && $0.path == path }
    }

    /// エディタのタブ `editor` の、ディスクとの比較のタブを開いて選ぶ（衝突のバナーと、差分のタブの未保存の変更の
    /// バナーの「比較する」）。開いていればそのタブを選ぶ。プレビューにせず固定で開く（バナーのボタンは閲覧でなく
    /// 明示の操作のため）。`editor` が一覧にあるエディタのタブでなければ何もせず nil
    @discardableResult
    public func openDiskComparison(for editor: OpenDocument) -> OpenDocument? {
        guard editor.kind == .file, documents.contains(where: { $0 === editor }) else { return nil }
        if let existing = diskComparisonDocument(at: editor.path) {
            if let diff = existing.diff, case .failed = diff.content {
                diff.content = .notLoaded
            }
            select(existing)
            return existing
        }
        let document = OpenDocument(path: editor.path, isPreview: false, kind: .diskComparison)
        insert(document, presentation: .pinned)
        select(document)
        return document
    }

    /// ディスクとの比較を計算する（やり直す）。前の計算は止める。計算し直す間は前の内容のまま。
    /// 同じパスのエディタのタブにテキストの文書がなければ失敗にする
    func loadDiskComparison(_ document: OpenDocument) {
        guard document.kind == .diskComparison, let diff = document.diff else { return }
        let key = ObjectIdentifier(document)
        diskComparisonTasks.removeValue(forKey: key)?.cancel()
        let generation = diff.beginLoading()
        guard let text = self.document(at: document.path)?.textDocument else {
            diff.deliver(.failed(DiskComparisonError.editorUnavailable), generation: generation)
            return
        }
        let buffer = text.buffer.string
        let format = text.format
        let allowsLargeFile = diff.allowsLargeFile
        let path = document.path
        let content = content
        let maximumFileSize = maximumFileSize
        diskComparisonTasks[key] = Task { [weak self, weak document] in
            let result: Result<DiffTabContent, any Error>
            do {
                let disk = try await Self.readDiskSide(path, from: content, maximumFileSize: maximumFileSize)
                let input = DiskComparisonComputer.Input(disk: disk, buffer: buffer, bufferFormat: format, allowsLargeFile: allowsLargeFile)
                result = .success(try await DiskComparisonComputer.compute(input))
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
                Self.logger.error("Could not compare with the disk: \(String(describing: error), privacy: .private)")
                diff.deliver(.failed(error), generation: generation)
            }
        }
    }

    /// ディスクとの比較の計算を止める。遅れて届く結果は捨てる
    func cancelDiskComparison(_ document: OpenDocument) {
        diskComparisonTasks.removeValue(forKey: ObjectIdentifier(document))?.cancel()
        document.diff?.cancelLoading()
    }

    /// `path` のディスクとの比較のタブを、選択中ならすぐに計算し直す。選ばれていなければ計算を止めるだけにする
    /// （選ばれたときに計算する）。エディタの編集、作業ツリーの変化、ディスクの内容での読み直しで呼ぶ
    func refreshDiskComparison(at path: WorkspacePath) {
        guard let document = diskComparisonDocument(at: path) else { return }
        if selected === document {
            loadDiskComparison(document)
        } else {
            cancelDiskComparison(document)
        }
    }

    /// ディスクとの比較の計算が落ち着くまで待つ（テスト用）
    public func waitForPendingDiskComparisons() async {
        while let (key, task) = diskComparisonTasks.first {
            await task.value
            if diskComparisonTasks[key] == task {
                diskComparisonTasks[key] = nil
            }
        }
    }

    /// ディスクの内容を読む。ない、通常のファイルでないなら nil
    @concurrent
    nonisolated static func readDiskSide(
        _ path: WorkspacePath,
        from content: any FileContentAccessing,
        maximumFileSize: Int64
    ) async throws -> Data? {
        do {
            return try await content.readFile(at: path, maxSize: maximumFileSize).data
        } catch WorkspaceError.itemNotFound, WorkspaceError.notARegularFile {
            return nil
        }
    }
}

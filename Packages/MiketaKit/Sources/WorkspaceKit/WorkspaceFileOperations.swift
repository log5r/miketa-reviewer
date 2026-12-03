import Foundation

// ファイル操作の入口（T14。設計 2.5 の「ファイル操作」、3.4、3.5。仕様 FT-02、NFR-06）。
//
// ホストの `FileManaging` を呼ぶ。ツリーへの反映は監視の経路に任せ、ここでは木の形を変えない（設計 3.4）。
// 例外は名前変更・移動の結果（`PathMove`）による付け替えで、展開状態と開いている文書のパスをここで付け替える。

extension WorkspaceSession {
    /// 検証の後に同じ名前が作られた（`itemExists`）ときに、名前を決め直す回数の上限
    static let maximumNamingAttempts = 8

    /// 空のファイルを `directory` に作り、そのパスを返す。名前は `preferredName` か、兄弟と重なれば「preferredName 2」…
    public func createFile(preferredName: String, in directory: WorkspacePath) async throws -> WorkspacePath {
        try await createItem(preferredName: preferredName, in: directory, isDirectory: false)
    }

    /// 空のフォルダを `directory` に作り、そのパスを返す。名前の付け方は `createFile(preferredName:in:)` と同じ
    public func createDirectory(preferredName: String, in directory: WorkspacePath) async throws -> WorkspacePath {
        try await createItem(preferredName: preferredName, in: directory, isDirectory: true)
    }

    /// 名前を変える。名前を検証し（不正なら `WorkspaceError.invalidName`）、同じ名前なら何もせず nil を返す。
    /// 大文字小文字を区別しないボリュームでも、大文字小文字だけの変更はできる
    @discardableResult
    public func renameItem(at path: WorkspacePath, to newName: String) async throws -> PathMove? {
        guard let parent = path.parent else { throw WorkspaceError.permissionDenied(path) }
        guard newName != path.name else { return nil }
        if let problem = FileNameRules.problem(with: newName) {
            throw WorkspaceError.invalidName(problem)
        }
        let (siblings, caseSensitive) = try await siblingNames(in: parent)
        if let problem = FileNameRules.problem(with: newName, original: path.name, siblings: siblings, caseSensitive: caseSensitive) {
            throw WorkspaceError.invalidName(problem)
        }
        return try await moveItem(at: path, to: parent.appending(newName))
    }

    /// 名前変更と移動の共通の入口（T14、T15）。
    ///
    /// 1. 元のパス（自身か配下）を開いている文書の進行中の保存を待つ（保存が元のパスに書き終えてから動かす）
    /// 2. 移動先（自身か配下）を開いている別の文書に未保存の変更があれば、ディスクに触れずに `itemExists` を投げる
    /// 3. ホストで動かし、結果の `PathMove` で展開状態と開いている文書のパスを付け替える。ツリーの項目は監視から届く
    @discardableResult
    public func moveItem(at source: WorkspacePath, to destination: WorkspacePath) async throws -> PathMove {
        for document in documents.documents(affectedBy: [source]) {
            await documents.waitForPendingSaves(of: document)
        }
        let blocking = documents.documents(affectedBy: [destination]).filter {
            !$0.path.isSelfOrDescendant(of: source) && $0.hasUnsavedChanges
        }
        guard blocking.isEmpty else { throw WorkspaceError.itemExists(destination) }
        let move = try await host.moveItem(at: source, to: destination)
        fileTree.relocateExpandedPaths(for: move)
        documents.relocate(for: move)
        return move
    }

    /// 同じフォルダに複製し、複製のパスを返す。名前は `FileNameRules.duplicateName`（「a copy.txt」など）。
    ///
    /// - Parameter copyWord: 名前に足す語。ユーザーに見える文字列なので、アプリが渡す（設計 9 章）
    public func duplicateItem(at path: WorkspacePath, copyWord: String) async throws -> WorkspacePath {
        guard let parent = path.parent else { throw WorkspaceError.permissionDenied(path) }
        // 同じフォルダでは元の名前と必ず重なるので、複製の名前になる
        return try await copyItem(at: path, into: parent, copyWord: copyWord)
    }

    /// `directory` の直下へ移す（T15）。名前は変えない。同じ名前があれば `itemExists`（上書きしない）。
    /// すでに `directory` の直下なら何もせず nil を返す。手順は `moveItem(at:to:)` と同じ（保存を待ち、パスを付け替える）。
    /// `directory` が `source` 自身か配下なら、ディスクに触れずに `fileSystemFailed(directory, errno: EINVAL)` を投げる
    @discardableResult
    public func moveItem(at source: WorkspacePath, into directory: WorkspacePath) async throws -> PathMove? {
        guard !source.isRoot else { throw WorkspaceError.permissionDenied(source) }
        guard !directory.isSelfOrDescendant(of: source) else { throw WorkspaceError.fileSystemFailed(directory, errno: EINVAL) }
        guard source.parent != directory else { return nil }
        return try await moveItem(at: source, to: directory.appending(source.name))
    }

    /// `directory` の直下へコピーし、コピーのパスを返す（T15、複製）。同じ名前がなければ同じ名前、
    /// あれば `FileNameRules.duplicateName`（「a copy.txt」。同じフォルダなら複製と同じ名前）。上書きしない。
    /// `directory` が `source` 自身か配下なら、ディスクに触れずに `fileSystemFailed(directory, errno: EINVAL)` を投げる
    ///
    /// - Parameter copyWord: 名前に足す語。ユーザーに見える文字列なので、アプリが渡す（設計 9 章）
    public func copyItem(at source: WorkspacePath, into directory: WorkspacePath, copyWord: String) async throws -> WorkspacePath {
        guard !source.isRoot else { throw WorkspaceError.permissionDenied(source) }
        guard !directory.isSelfOrDescendant(of: source) else { throw WorkspaceError.fileSystemFailed(directory, errno: EINVAL) }
        guard let entry = try await host.entry(at: source) else { throw WorkspaceError.itemNotFound(source) }
        let isDirectory = entry.kind == .directory
        var attempt = 0
        while true {
            attempt += 1
            let (siblings, caseSensitive) = try await siblingNames(in: directory)
            let taken = siblings.contains { FileNameRules.namesCollide(source.name, $0, caseSensitive: caseSensitive) }
            let name = taken
                ? FileNameRules.duplicateName(
                    of: source.name, isDirectory: isDirectory, copyWord: copyWord, siblings: siblings, caseSensitive: caseSensitive
                )
                : source.name
            let destination = directory.appending(name)
            do {
                try await host.copyItem(at: source, to: destination)
                return destination
            } catch WorkspaceError.itemExists where attempt < Self.maximumNamingAttempts {
                continue
            }
        }
    }

    /// ゴミ箱に移す。確かめない（確かめるかはアプリが `unsavedDocuments(affectedBy:)` で決める。NFR-06）。
    /// 開いている文書は、監視の経路で「ディスク上にない」状態になる（T13）
    public func trashItem(at path: WorkspacePath) async throws {
        for document in documents.documents(affectedBy: [path]) {
            await documents.waitForPendingSaves(of: document)
        }
        try await host.trashItem(at: path)
    }

    /// `paths`（自身か配下）にかかる、未保存の変更がある開いている文書（タブの並び順）。
    /// 進行中の保存を待ってから数える（保存の直後の操作で確認を出さない）。削除の確認の条件（NFR-06）
    public func unsavedDocuments(affectedBy paths: [WorkspacePath]) async -> [OpenDocument] {
        for document in documents.documents(affectedBy: paths) {
            await documents.waitForPendingSaves(of: document)
        }
        return documents.documents(affectedBy: paths).filter(\.hasUnsavedChanges)
    }

    // MARK: - 内部

    private func createItem(preferredName: String, in directory: WorkspacePath, isDirectory: Bool) async throws -> WorkspacePath {
        if let problem = FileNameRules.problem(with: preferredName) {
            throw WorkspaceError.invalidName(problem)
        }
        var attempt = 0
        while true {
            attempt += 1
            let (siblings, caseSensitive) = try await siblingNames(in: directory)
            let name = FileNameRules.availableName(preferredName, isDirectory: isDirectory, siblings: siblings, caseSensitive: caseSensitive)
            let path = directory.appending(name)
            do {
                if isDirectory {
                    try await host.createDirectory(at: path)
                } else {
                    _ = try await host.writeFile(Data(), to: path, precondition: .absent)
                }
                return path
            } catch WorkspaceError.itemExists where attempt < Self.maximumNamingAttempts {
                continue
            }
        }
    }

    /// 兄弟の名前（ホストの一覧。表示しない項目も含む）と、大文字小文字を区別するか
    private func siblingNames(in directory: WorkspacePath) async throws -> (names: [String], caseSensitive: Bool) {
        let names = try await host.contents(ofDirectory: directory).map(\.name)
        let caseSensitive = try await host.namesAreCaseSensitive(in: directory)
        return (names, caseSensitive)
    }
}

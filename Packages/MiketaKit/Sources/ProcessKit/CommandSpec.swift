import Foundation

/// 子プロセスを 1 回実行するための指定（設計書 4.1）。
public struct CommandSpec: Sendable {
    /// 実行ファイルの絶対パス。PATH からは探さない（探索は設計書 4.3 の `ExecutableLocator`）
    public var executable: URL
    /// 引数（実行ファイル自身の名前は含めない）
    public var arguments: [String]
    /// 子プロセスの環境の全体。アプリの環境は継承しない
    public var environment: ProcessEnvironment
    /// 作業ディレクトリ
    public var workingDirectory: URL
    /// 標準入力の内容。nil なら `/dev/null`
    public var standardInput: Data?

    public init(
        executable: URL,
        arguments: [String] = [],
        environment: ProcessEnvironment,
        workingDirectory: URL,
        standardInput: Data? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.standardInput = standardInput
    }
}

/// 子プロセスに渡す環境の全体（設計書 4.1）。
///
/// 解決済みのシェル環境（設計書 4.2）から作り、git の共通の環境変数（設計書 4.4）などは
/// 添字と `removeValues(where:)` で足し引きする。アプリの環境（`ProcessInfo`）から作るのは、
/// シェル環境の取得とその退避に限る。
///
/// 値には秘密（トークンなど）が含まれうるので、`description` と `debugDescription`、`dump` は
/// 値も名前も出さない（設計書 4.5、9 章）。値を読むのは `variables` と添字だけにする。
public struct ProcessEnvironment: Sendable, Hashable {
    /// 名前から値への対応。名前の大文字と小文字は区別する
    public private(set) var variables: [String: String]

    public init(_ variables: [String: String] = [:]) {
        self.variables = variables
    }

    /// 変数の値。nil を代入すると、その変数を除く
    public subscript(name: String) -> String? {
        get { variables[name] }
        set { variables[name] = newValue }
    }

    /// 名前が条件を満たす変数をすべて除く。例: `GIT_CONFIG_` で始まる変数を除く（設計書 4.4）
    public mutating func removeValues(where shouldRemove: (String) throws -> Bool) rethrows {
        for name in variables.keys where try shouldRemove(name) {
            variables[name] = nil
        }
    }
}

extension ProcessEnvironment: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// 変数の数だけを返す。値をログやエラーの文字列に出さないため
    public var description: String {
        "ProcessEnvironment(\(variables.count) variables)"
    }

    public var debugDescription: String {
        description
    }

    /// `dump` などのリフレクションにも値を出さない
    public var customMirror: Mirror {
        Mirror(self, children: ["count": variables.count])
    }
}
